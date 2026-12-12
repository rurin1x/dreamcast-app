import 'dart:async';
import 'dart:io';

import 'package:dream_cast/features/cast/data/cast_client.dart';
import 'package:dream_cast/features/cast/data/cast_keep_alive_service.dart';
import 'package:dream_cast/features/cast/data/local_media_server.dart';
import 'package:dream_cast/features/cast/domain/cast_target.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

enum CastPhase { idle, connecting, casting, failed }

/// Owns one casting session: it tells the receiver which stream to play.
///
/// The stream is handed to the TV as is — the codec (AV1), the bitrate and the
/// container stay untouched, so the phone does not decode or re-encode
/// anything and only keeps the control connection alive.
final class CastSessionController extends ChangeNotifier {
  CastTarget? _target;
  CastPhase _phase = CastPhase.idle;
  CastPlayerState _playerState = CastPlayerState.unknown;
  String? _error;

  CastClient? _client;
  LocalMediaServer? _localServer;
  StreamSubscription<CastStatus>? _statusSubscription;
  Timer? _watchdog;
  int _generation = 0;
  bool _disposed = false;
  bool _hasPlayed = false;

  CastTarget? get target => _target;
  CastPhase get phase => _phase;
  CastPlayerState get playerState => _playerState;
  String? get error => _error;

  bool get isBusy => _phase == CastPhase.connecting;

  bool get isCasting => _phase == CastPhase.casting;

  Future<void> start({
    required CastTarget target,
    required Uri source,
    required String title,
    bool keepAlive = false,
  }) async {
    await stop();
    final generation = ++_generation;
    _target = target;
    _error = null;
    _playerState = CastPlayerState.unknown;
    _hasPlayed = false;
    _phase = CastPhase.connecting;
    _notify();

    final client = CastClient(host: target.host);
    _client = client;
    _statusSubscription = client.status.listen((status) {
      if (generation != _generation) return;
      _playerState = status.state;
      if (status.state == CastPlayerState.playing) _hasPlayed = true;
      final error = status.error;
      if (error != null) {
        _error = error;
        _phase = CastPhase.failed;
      }
      _notify();
    });

    try {
      await client.connect();
      if (generation != _generation) return;
      await client.load(
        url: source,
        contentType: _contentType(source),
        live: false,
        title: title,
      );
      if (generation != _generation) return;
      _phase = CastPhase.casting;
      _notify();
      if (keepAlive) {
        // Locking the phone must not stop the stream: the local HTTP server is
        // part of this process, so it has to stay alive in the background.
        unawaited(CastKeepAliveService.start(title: title));
      }
      _startWatchdog(generation);
    } on Object catch (error) {
      if (generation != _generation) return;
      _error = _describe(error);
      _phase = CastPhase.failed;
      await _teardown();
      _notify();
    }
  }

  /// Casts a file that lives on the phone: the glued single-file episode or an
  /// offline download.
  ///
  /// The file is exposed over a tiny HTTP server bound to the phone's LAN
  /// address, because the receiver cannot open a `file://` URL. The server
  /// lives exactly as long as the casting session and is never exposed after
  /// the playback stops.
  Future<void> startLocal({
    required CastTarget target,
    required File file,
    required String title,
  }) async {
    final LocalMediaServer server;
    try {
      server = await LocalMediaServer.start(
        root: file.parent,
        entryName: p.basename(file.path),
      );
    } on Object catch (error) {
      await stop();
      _target = target;
      _error = error is LocalMediaServerException
          ? error.message
          : 'Не удалось открыть файл на телефоне для трансляции.';
      _phase = CastPhase.failed;
      _notify();
      return;
    }
    await start(
      target: target,
      source: server.uri,
      title: title,
      keepAlive: true,
    );
    if (_phase == CastPhase.casting) {
      _localServer = server;
    } else {
      await server.stop();
    }
  }

  /// The receiver answered, but never started playing: on TVs without an AV1
  /// decoder this is the usual outcome, so say it plainly instead of waiting.
  void _startWatchdog(int generation) {
    _watchdog?.cancel();
    final startedAt = DateTime.now();
    _watchdog = Timer.periodic(const Duration(seconds: 2), (timer) {
      if (generation != _generation || _phase != CastPhase.casting) {
        timer.cancel();
        return;
      }
      if (_hasPlayed) {
        timer.cancel();
        return;
      }
      if (DateTime.now().difference(startedAt) > const Duration(seconds: 30)) {
        timer.cancel();
        unawaited(
          _failWith(
            'Телевизор не начал воспроизведение. Похоже, он не поддерживает '
            'AV1 — этот формат передаётся без перекодирования.',
          ),
        );
      }
    });
  }

  Future<void> _failWith(String message) async {
    _error = message;
    _phase = CastPhase.failed;
    await _teardown();
    _notify();
  }

  Future<void> stop() async {
    _generation++;
    final hadSession = _client != null;
    await _teardown();
    _target = null;
    _error = null;
    _playerState = CastPlayerState.unknown;
    _hasPlayed = false;
    _phase = CastPhase.idle;
    if (hadSession) _notify();
  }

  Future<void> _teardown() async {
    _watchdog?.cancel();
    _watchdog = null;

    await CastKeepAliveService.stop();

    final server = _localServer;
    _localServer = null;
    if (server != null) {
      await server.stop();
    }

    final subscription = _statusSubscription;
    _statusSubscription = null;
    await subscription?.cancel();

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
  }

  static String _describe(Object error) {
    if (error is CastException) return error.message;
    if (error is LocalMediaServerException) return error.message;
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
