import 'dart:async';
import 'dart:io';

import 'package:dream_cast/features/cast/data/cast_client.dart';
import 'package:dream_cast/features/cast/data/cast_transcoder.dart';
import 'package:dream_cast/features/cast/data/local_media_server.dart';
import 'package:dream_cast/features/cast/domain/cast_target.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

enum CastPhase { idle, connecting, preparing, casting, failed }

/// Owns one casting session: receiver connection, optional transcode and the
/// local HTTP server that feeds the TV.
final class CastSessionController extends ChangeNotifier {
  CastTarget? _target;
  CastVideoMode _mode = CastVideoMode.hevc;
  CastPhase _phase = CastPhase.idle;
  CastPlayerState _playerState = CastPlayerState.unknown;
  String? _error;
  String? _effectiveCodec;

  CastClient? _client;
  LocalMediaServer? _server;
  CastTranscoder? _transcoder;
  Directory? _workDir;
  StreamSubscription<CastStatus>? _statusSubscription;
  int _generation = 0;
  bool _disposed = false;

  CastTarget? get target => _target;
  CastVideoMode get mode => _mode;
  CastPhase get phase => _phase;
  CastPlayerState get playerState => _playerState;
  String? get error => _error;

  /// `HEVC` or `H.264` once the transcode is running, `AV1` for passthrough.
  String? get effectiveCodec => _effectiveCodec;

  bool get isBusy =>
      _phase == CastPhase.connecting || _phase == CastPhase.preparing;

  bool get isCasting => _phase == CastPhase.casting || _phase == CastPhase.preparing;

  Future<void> start({
    required CastTarget target,
    required Uri source,
    required Map<String, String> headers,
    required CastVideoMode mode,
    required String title,
  }) async {
    await stop();
    final generation = ++_generation;
    _target = target;
    _mode = mode;
    _error = null;
    _playerState = CastPlayerState.unknown;
    _effectiveCodec = null;
    _phase = CastPhase.connecting;
    _notify();

    final client = CastClient(host: target.host);
    _client = client;
    _statusSubscription = client.status.listen((status) {
      if (generation != _generation) return;
      _playerState = status.state;
      if (status.error != null) {
        _error = status.error;
        _phase = CastPhase.failed;
      }
      _notify();
    });

    try {
      await client.connect();
      if (generation != _generation) return;

      if (mode == CastVideoMode.passthroughAv1) {
        _effectiveCodec = 'AV1';
        await client.load(
          url: source,
          contentType: _contentType(source),
          live: false,
          title: title,
        );
      } else {
        _phase = CastPhase.preparing;
        _notify();
        await _startTranscode(
          generation: generation,
          source: source,
          headers: headers,
          title: title,
          mode: mode,
        );
      }
      if (generation != _generation) return;
      _phase = CastPhase.casting;
      _notify();
    } on Object catch (error) {
      if (generation != _generation) return;
      _error = _describe(error);
      _phase = CastPhase.failed;
      await _teardown();
      _notify();
    }
  }

  Future<void> _startTranscode({
    required int generation,
    required Uri source,
    required Map<String, String> headers,
    required String title,
    required CastVideoMode mode,
  }) async {
    final temporary = await getTemporaryDirectory();
    final workDir = Directory('${temporary.path}/dreamcast_cast');
    if (workDir.existsSync()) {
      await workDir.delete(recursive: true);
    }
    await workDir.create(recursive: true);
    _workDir = workDir;

    final server = LocalMediaServer();
    final base = await server.start(workDir);
    _server = server;

    final transcoder = CastTranscoder(
      output: workDir,
      onLog: (message) {
        if (kDebugMode) debugPrint('[cast] $message');
      },
    );
    _transcoder = transcoder;

    final prefersHevc = mode != CastVideoMode.h264;
    await transcoder.start(
      source: source,
      headers: headers,
      videoCodec: prefersHevc ? 'hevc_mediacodec' : 'h264_mediacodec',
    );
    var ready = await _waitForPlaylist(
      workDir,
      transcoder,
      generation: generation,
    );
    if (ready) {
      _effectiveCodec = prefersHevc ? 'HEVC' : 'H.264';
    } else if (prefersHevc) {
      if (generation != _generation) return;
      // Some phones refuse the HEVC encoder; H.264 is bigger but everywhere.
      if (kDebugMode) {
        debugPrint('[cast] HEVC failed: ${transcoder.failure}');
      }
      await transcoder.stop();
      await _clearDirectory(workDir);
      await transcoder.start(
        source: source,
        headers: headers,
        videoCodec: 'h264_mediacodec',
      );
      ready = await _waitForPlaylist(
        workDir,
        transcoder,
        generation: generation,
      );
      if (ready) {
        _effectiveCodec = 'H.264';
      }
    }
    if (!ready) {
      throw const CastException(
        'Не удалось перекодировать поток. Попробуйте режим «Как есть» или '
        'запустить видео на телефоне.',
      );
    }
    if (generation != _generation) return;

    await _client!.load(
      url: base.resolve('index.m3u8'),
      contentType: 'application/vnd.apple.mpegurl',
      live: true,
      title: title,
    );
  }

  Future<bool> _waitForPlaylist(
    Directory dir,
    CastTranscoder transcoder, {
    required int generation,
    int minSegments = 2,
    Duration timeout = const Duration(seconds: 35),
  }) async {
    final playlist = File('${dir.path}/index.m3u8');
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (generation != _generation) return false;
      if (playlist.existsSync()) {
        try {
          final content = await playlist.readAsString();
          final segments = RegExp(
            r'^seg\d+\.ts$',
            multiLine: true,
          ).allMatches(content).length;
          if (segments >= minSegments) return true;
        } on Object {
          // The file is being rewritten right now; try again shortly.
        }
      }
      if (transcoder.failure != null) return false;
      if (transcoder.hasStalled()) return false;
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    return false;
  }

  Future<void> stop() async {
    _generation++;
    final hadSession =
        _client != null || _transcoder != null || _server != null;
    await _teardown();
    _target = null;
    _error = null;
    _playerState = CastPlayerState.unknown;
    _effectiveCodec = null;
    _phase = CastPhase.idle;
    if (hadSession) _notify();
  }

  Future<void> _teardown() async {
    final subscription = _statusSubscription;
    _statusSubscription = null;
    await subscription?.cancel();

    final transcoder = _transcoder;
    _transcoder = null;
    try {
      await transcoder?.stop();
    } on Object {
      // Nothing to clean up.
    }

    final server = _server;
    _server = null;
    try {
      await server?.stop();
    } on Object {
      // Nothing to clean up.
    }

    final client = _client;
    _client = null;
    if (client != null) {
      try {
        await client.stopPlayback();
      } on Object {
        // The receiver may already be gone.
      }
      try {
        await client.disconnect();
      } on Object {
        // The socket may already be closed.
      }
    }

    final workDir = _workDir;
    _workDir = null;
    try {
      if (workDir != null && workDir.existsSync()) {
        await workDir.delete(recursive: true);
      }
    } on Object {
      // The system clears the temp folder eventually.
    }
  }

  static Future<void> _clearDirectory(Directory dir) async {
    if (!dir.existsSync()) return;
    await for (final entity in dir.list()) {
      try {
        await entity.delete(recursive: true);
      } on Object {
        // A half-written segment may be locked for a moment.
      }
    }
  }

  static String _describe(Object error) {
    if (error is CastException) return error.message;
    if (error is LocalNetworkException) return error.message;
    if (error is TimeoutException) {
      return 'Телевизор не ответил вовремя. Проверьте, что он включён.';
    }
    if (error is SocketException) {
      return 'Не удалось связаться с телевизором по сети.';
    }
    return 'Не удалось начать трансляцию. $error';
  }

  static String _contentType(Uri source) {
    final path = source.path.toLowerCase();
    if (path.endsWith('.mpd')) return 'application/dash+xml';
    if (path.endsWith('.m3u8')) return 'application/vnd.apple.mpegurl';
    if (path.endsWith('.mp4')) return 'video/mp4';
    if (path.endsWith('.webm')) return 'video/webm';
    return 'video/mp4';
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    unawaited(_teardown());
    super.dispose();
  }
}
