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
  Uri? _source;
  Map<String, String> _headers = const {};
  String _title = '';
  String? _decoder;
  StreamSubscription<CastStatus>? _statusSubscription;
  Timer? _watchdog;
  int _generation = 0;
  bool _disposed = false;
  bool _hasPlayed = false;

  CastTarget? get target => _target;
  CastVideoMode get mode => _mode;
  CastPhase get phase => _phase;
  CastPlayerState get playerState => _playerState;
  String? get error => _error;

  /// Number of files the receiver fetched from the phone, for diagnostics.
  int get receiverRequests => _server?.requestCount ?? 0;

  /// Seconds of video produced by the transcoder so far.
  int get transcodedSeconds => _transcoder?.transcodedSeconds ?? 0;

  /// Transcoder throughput; values below 1.0 cannot sustain live playback.
  double get transcodeSpeed => _transcoder?.speed ?? 0;

  /// The last line ffmpeg printed, shown when something goes wrong.
  String? get lastLog {
    final logs = _transcoder?.recentLogs;
    if (logs == null || logs.isEmpty) return null;
    return logs.last;
  }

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
    _source = source;
    _headers = headers;
    _title = title;
    _error = null;
    _playerState = CastPlayerState.unknown;
    _effectiveCodec = null;
    _hasPlayed = false;
    _phase = CastPhase.connecting;
    _notify();

    final client = CastClient(host: target.host);
    _client = client;
    _statusSubscription = client.status.listen((status) {
      if (generation != _generation) return;
      _playerState = status.state;
      if (status.state == CastPlayerState.playing) _hasPlayed = true;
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
      _startWatchdog(generation);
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

    final attempts = <_TranscodeAttempt>[
      if (mode == CastVideoMode.hevc) ...[
        // Hardware AV1 decode is the only way to keep 1080p real time on a
        // phone; dav1d is the software safety net.
        const _TranscodeAttempt(
          'av1_mediacodec',
          'hevc_mediacodec',
          null,
          'HEVC',
        ),
        const _TranscodeAttempt('libdav1d', 'hevc_mediacodec', null, 'HEVC'),
        const _TranscodeAttempt(
          'libdav1d',
          'h264_mediacodec',
          720,
          'H.264 720p',
        ),
      ] else ...[
        const _TranscodeAttempt(
          'av1_mediacodec',
          'h264_mediacodec',
          null,
          'H.264',
        ),
        const _TranscodeAttempt('libdav1d', 'h264_mediacodec', null, 'H.264'),
        const _TranscodeAttempt(
          'libdav1d',
          'h264_mediacodec',
          720,
          'H.264 720p',
        ),
      ],
    ];

    var ready = false;
    for (final attempt in attempts) {
      if (generation != _generation) return;
      if (kDebugMode) {
        debugPrint('[cast] trying ${attempt.label} via ${attempt.decoder}');
      }
      await transcoder.start(
        source: source,
        headers: headers,
        videoCodec: attempt.encoder,
        decoder: attempt.decoder,
        scaleHeight: attempt.scaleHeight,
      );
      ready = await _waitForPlaylist(
        workDir,
        transcoder,
        generation: generation,
        timeout: attempt.decoder == 'av1_mediacodec'
            ? const Duration(seconds: 20)
            : const Duration(seconds: 35),
      );
      if (ready) {
        _effectiveCodec = attempt.label;
        _decoder = attempt.decoder;
        break;
      }
      if (generation != _generation) return;
      if (kDebugMode) {
        debugPrint(
          '[cast] ${attempt.label} failed: ${transcoder.failure} '
          '${transcoder.recentLogs.isEmpty ? '' : transcoder.recentLogs.last}',
        );
      }
      await transcoder.stop();
      await _clearDirectory(workDir);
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

  /// Watches a running cast: a dead encoder is retried as H.264, and a phone the
  /// TV cannot reach is reported instead of spinning forever.
  void _startWatchdog(int generation) {
    _watchdog?.cancel();
    final startedAt = DateTime.now();
    _watchdog = Timer.periodic(const Duration(seconds: 2), (timer) {
      if (generation != _generation || _phase != CastPhase.casting) {
        timer.cancel();
        return;
      }
      final server = _server;
      final transcoder = _transcoder;
      if (server == null || transcoder == null) {
        timer.cancel();
        return;
      }
      if (transcoder.failure != null || transcoder.hasStalled()) {
        timer.cancel();
        unawaited(_recover(generation));
        return;
      }
      final waited = DateTime.now().difference(startedAt);
      if (server.requestCount == 0 && waited > const Duration(seconds: 15)) {
        timer.cancel();
        unawaited(
          _failWith(
            'Телевизор не смог загрузить поток с телефона. Проверьте, что оба '
            'устройства в одной сети Wi-Fi и на телефоне выключен VPN.',
          ),
        );
        return;
      }
      if (!_hasPlayed && waited > const Duration(seconds: 25)) {
        timer.cancel();
        unawaited(_recover(generation));
      }
    });
  }

  /// The HEVC encoder died mid-stream; retry as H.264 and reload the receiver.
  Future<void> _recover(int generation) async {
    if (generation != _generation) return;
    final transcoder = _transcoder;
    final workDir = _workDir;
    final server = _server;
    final client = _client;
    final source = _source;
    if (transcoder == null ||
        workDir == null ||
        server == null ||
        client == null ||
        source == null) {
      return;
    }
    final next = switch (_effectiveCodec) {
      'HEVC' => _TranscodeAttempt(
        _decoder ?? 'libdav1d',
        'hevc_mediacodec',
        720,
        'HEVC 720p',
      ),
      'HEVC 720p' => const _TranscodeAttempt(
        'libdav1d',
        'h264_mediacodec',
        720,
        'H.264 720p',
      ),
      'H.264' => const _TranscodeAttempt(
        'libdav1d',
        'h264_mediacodec',
        720,
        'H.264 720p',
      ),
      _ => null,
    };
    if (next == null) {
      await _failWith(
        'Перекодирование остановилось. Попробуйте режим «AV1 — как есть» '
        'или запустите видео на телефоне.',
      );
      return;
    }
    if (kDebugMode) {
      debugPrint('[cast] retrying as ${next.label} via ${next.decoder}');
    }
    try {
      await transcoder.stop();
      await _clearDirectory(workDir);
      await transcoder.start(
        source: source,
        headers: _headers,
        videoCodec: next.encoder,
        decoder: next.decoder,
        scaleHeight: next.scaleHeight,
      );
      _effectiveCodec = next.label;
      _decoder = next.decoder;
      _notify();
      final ready = await _waitForPlaylist(
        workDir,
        transcoder,
        generation: generation,
      );
      if (generation != _generation) return;
      if (!ready) {
        await _failWith(
          'Не удалось перекодировать поток. Попробуйте режим «AV1 — как есть» '
          'или запустите видео на телефоне.',
        );
        return;
      }
      try {
        await client.stopPlayback();
      } on Object {
        // The old session may already be gone.
      }
      await client.load(
        url: server.baseUri.resolve('index.m3u8'),
        contentType: 'application/vnd.apple.mpegurl',
        live: true,
        title: _title,
      );
      _startWatchdog(generation);
    } on Object catch (error) {
      if (generation != _generation) return;
      await _failWith(_describe(error));
    }
  }

  Future<void> _failWith(String message) async {
    _error = message;
    _phase = CastPhase.failed;
    await _teardown();
    _notify();
  }

  Future<bool> _waitForPlaylist(
    Directory dir,
    CastTranscoder transcoder, {
    required int generation,
    int minSegments = 3,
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
      // The first segment needs probe + encoder startup, so be generous here;
      // a running cast is checked much tighter by the watchdog.
      if (transcoder.hasStalled(timeout: const Duration(seconds: 30))) {
        return false;
      }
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
    _source = null;
    _headers = const {};
    _title = '';
    _error = null;
    _playerState = CastPlayerState.unknown;
    _effectiveCodec = null;
    _hasPlayed = false;
    _phase = CastPhase.idle;
    if (hadSession) _notify();
  }

  Future<void> _teardown() async {
    _watchdog?.cancel();
    _watchdog = null;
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

/// One way to turn the source into HLS: decoder, encoder and optional downscale.
final class _TranscodeAttempt {
  const _TranscodeAttempt(
    this.decoder,
    this.encoder,
    this.scaleHeight,
    this.label,
  );

  final String decoder;
  final String encoder;
  final int? scaleHeight;
  final String label;
}
