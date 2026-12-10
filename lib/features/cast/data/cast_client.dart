import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// State reported by the receiver while it plays our stream.
enum CastPlayerState { idle, buffering, playing, paused, unknown }

final class CastStatus {
  const CastStatus({
    required this.state,
    this.position,
    this.duration,
    this.error,
  });

  final CastPlayerState state;
  final Duration? position;
  final Duration? duration;

  /// Set when the receiver refused the stream or playback failed.
  final String? error;

  CastStatus copyWith({CastPlayerState? state, String? error}) => CastStatus(
    state: state ?? this.state,
    position: position,
    duration: duration,
    error: error ?? this.error,
  );
}

/// Minimal Google Cast (v2) sender: one TLS connection to the device, one
/// launched Default Media Receiver session and LOAD/STOP commands.
///
/// The protocol is a sequence of length-prefixed protobuf messages; only the
/// few fields the receiver needs are encoded here, which keeps the sender free
/// of Play Services and works on any Android device.
final class CastClient {
  CastClient({required this.host, this.port = 8009});

  final String host;
  final int port;

  static const _defaultReceiverApp = 'CC1AD845';
  static const _connectionNs = 'urn:x-cast:com.google.cast.tp.connection';
  static const _heartbeatNs = 'urn:x-cast:com.google.cast.tp.heartbeat';
  static const _receiverNs = 'urn:x-cast:com.google.cast.receiver';
  static const _mediaNs = 'urn:x-cast:com.google.cast.media';

  static const _senderId = 'sender-0';
  static const _receiverId = 'receiver-0';

  final _statusController = StreamController<CastStatus>.broadcast();
  Stream<CastStatus> get status => _statusController.stream;

  SecureSocket? _socket;
  final _buffer = <int>[];
  Timer? _heartbeatTimer;
  String? _transportId;
  int? _mediaSessionId;
  int _requestId = 0;
  bool _disposed = false;
  Completer<String>? _launchCompleter;
  Completer<void>? _loadCompleter;

  bool get isConnected => _socket != null && _transportId != null;

  Future<void> connect() async {
    if (_socket != null) return;
    final socket = await SecureSocket.connect(
      host,
      port,
      onBadCertificate: (_) => true,
      timeout: const Duration(seconds: 8),
    );
    socket.setOption(SocketOption.tcpNoDelay, true);
    _socket = socket;
    socket.listen(
      _onData,
      onError: (Object error) => _fail('Соединение с телевизором прервано'),
      onDone: () => _fail('Соединение с телевизором закрыто'),
    );

    _send(_receiverId, _connectionNs, {'type': 'CONNECT'});
    _launchCompleter = Completer<String>();
    _send(_receiverId, _receiverNs, {
      'type': 'LAUNCH',
      'appId': _defaultReceiverApp,
      'requestId': ++_requestId,
    });
    final transportId = await _launchCompleter!.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () => throw const CastException(
        'Телевизор не ответил. Проверьте, что он включён и в той же сети.',
      ),
    );
    _transportId = transportId;
    _send(transportId, _connectionNs, {'type': 'CONNECT'});
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _send(_receiverId, _heartbeatNs, {'type': 'PING'});
      _send(transportId, _heartbeatNs, {'type': 'PING'});
    });
  }

  /// Hands [url] to the receiver and waits until it starts playing (or fails).
  Future<void> load({
    required Uri url,
    required String contentType,
    required bool live,
    String? title,
  }) async {
    final transportId = _transportId;
    if (transportId == null) {
      throw const CastException('Телевизор не готов принимать видео.');
    }
    _loadCompleter = Completer<void>();
    _send(transportId, _mediaNs, {
      'type': 'LOAD',
      'requestId': ++_requestId,
      'media': {
        'contentId': url.toString(),
        'streamType': live ? 'LIVE' : 'BUFFERED',
        'contentType': contentType,
        if (title != null && title.trim().isNotEmpty)
          'metadata': {'type': 0, 'metadataType': 0, 'title': title},
      },
      'autoplay': true,
      'currentTime': 0,
    });
    await _loadCompleter!.future.timeout(
      const Duration(seconds: 30),
      onTimeout: () => throw const CastException(
        'Телевизор не смог воспроизвести поток. Попробуйте другой режим.',
      ),
    );
  }

  Future<void> stopPlayback() async {
    final transportId = _transportId;
    final sessionId = _mediaSessionId;
    if (transportId == null || sessionId == null) return;
    _send(transportId, _mediaNs, {
      'type': 'STOP',
      'requestId': ++_requestId,
      'mediaSessionId': sessionId,
    });
  }

  Future<void> disconnect() async {
    _disposed = true;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    final socket = _socket;
    _socket = null;
    try {
      if (_transportId != null) {
        _send(_transportId!, _connectionNs, {'type': 'CLOSE'});
      }
      await socket?.close();
    } on Object {
      // The socket is going away anyway.
    }
    if (!_statusController.isClosed) {
      await _statusController.close();
    }
  }

  void _onData(List<int> data) {
    _buffer.addAll(data);
    while (_buffer.length >= 4) {
      final length =
          (_buffer[0] << 24) |
          (_buffer[1] << 16) |
          (_buffer[2] << 8) |
          _buffer[3];
      if (length < 0 || _buffer.length < 4 + length) return;
      final frame = Uint8List.fromList(_buffer.sublist(4, 4 + length));
      _buffer.removeRange(0, 4 + length);
      _onFrame(frame);
    }
  }

  void _onFrame(List<int> frame) {
    final CastMessage message;
    try {
      message = CastMessage.decode(frame);
    } on Object {
      return;
    }
    final payload = message.payload;
    if (payload.isEmpty) return;

    switch (message.namespace) {
      case _heartbeatNs:
        if (payload.contains('"PING"')) {
          _send(message.sourceId, _heartbeatNs, {'type': 'PONG'});
        }
        return;
      case _receiverNs:
        _onReceiverMessage(payload);
        return;
      case _mediaNs:
        _onMediaMessage(payload);
        return;
    }
  }

  void _onReceiverMessage(String payload) {
    final json = _decode(payload);
    if (json == null) return;
    final type = json['type'];
    if (type == 'RECEIVER_STATUS') {
      final status = json['status'];
      if (status is! Map) return;
      final applications = status['applications'];
      if (applications is! List) return;
      for (final app in applications) {
        if (app is! Map || app['appId'] != _defaultReceiverApp) continue;
        final transportId = app['transportId'];
        if (transportId is String &&
            _launchCompleter != null &&
            !_launchCompleter!.isCompleted) {
          _launchCompleter!.complete(transportId);
        }
      }
      return;
    }
    if (type == 'LAUNCH_ERROR') {
      final launch = _launchCompleter;
      if (launch != null && !launch.isCompleted) {
        launch.completeError(
          const CastException('Не удалось запустить приёмник на телевизоре.'),
        );
      }
    }
  }

  void _onMediaMessage(String payload) {
    final json = _decode(payload);
    if (json == null) return;
    final type = json['type'];
    if (type == 'LOAD_FAILED' || type == 'INVALID_REQUEST') {
      _loadCompleter?.completeError(
        const CastException('Телевизор не принял поток. Попробуйте другой режим.'),
      );
      _emit(const CastStatus(state: CastPlayerState.idle, error: 'load'));
      return;
    }
    if (type != 'MEDIA_STATUS') return;
    final statusList = json['status'];
    if (statusList is! List || statusList.isEmpty) return;
    final media = statusList.first;
    if (media is! Map) return;
    final rawState = media['playerState'] as String?;
    final sessionId = media['mediaSessionId'];
    if (sessionId is int) _mediaSessionId = sessionId;

    final state = switch (rawState) {
      'PLAYING' => CastPlayerState.playing,
      'BUFFERING' => CastPlayerState.buffering,
      'PAUSED' => CastPlayerState.paused,
      'IDLE' => CastPlayerState.idle,
      _ => CastPlayerState.unknown,
    };
    final idleReason = media['idleReason'] as String?;
    if (state == CastPlayerState.idle && idleReason == 'ERROR') {
      _loadCompleter?.completeError(
        const CastException('Телевизор не смог декодировать поток.'),
      );
      _emit(
        const CastStatus(
          state: CastPlayerState.idle,
          error: 'Телевизор не смог декодировать поток.',
        ),
      );
      return;
    }
    if (state == CastPlayerState.playing ||
        state == CastPlayerState.buffering ||
        state == CastPlayerState.paused) {
      if (_loadCompleter != null && !_loadCompleter!.isCompleted) {
        _loadCompleter!.complete();
      }
    }
    _emit(CastStatus(state: state));
  }

  void _emit(CastStatus status) {
    if (_disposed || _statusController.isClosed) return;
    _statusController.add(status);
  }

  void _fail(String reason) {
    final launch = _launchCompleter;
    if (launch != null && !launch.isCompleted) {
      launch.completeError(CastException(reason));
    }
    final load = _loadCompleter;
    if (load != null && !load.isCompleted) {
      load.completeError(CastException(reason));
    }
    _socket = null;
    _emit(CastStatus(state: CastPlayerState.unknown, error: reason));
  }

  void _send(String destination, String namespace, Map<String, Object?> payload) {
    final socket = _socket;
    if (socket == null) return;
    final message = CastMessage(
      sourceId: _senderId,
      destinationId: destination,
      namespace: namespace,
      payload: jsonEncode(payload),
    );
    try {
      socket.add(message.encodeFrame());
    } on Object {
      _fail('Не удалось отправить команду на телевизор.');
    }
  }

  static Map<String, Object?>? _decode(String payload) {
    try {
      final decoded = jsonDecode(payload);
      return decoded is Map<String, Object?> ? decoded : null;
    } on Object {
      return null;
    }
  }
}

final class CastException implements Exception {
  const CastException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The subset of the Cast v2 `CastMessage` protobuf used by senders.
final class CastMessage {
  CastMessage({
    required this.sourceId,
    required this.destinationId,
    required this.namespace,
    required this.payload,
    this.protocolVersion = 0,
    this.payloadType = 0,
  });

  final int protocolVersion;
  final String sourceId;
  final String destinationId;
  final String namespace;
  final int payloadType;
  final String payload;

  List<int> encodeFrame() {
    final body = _encode();
    final frame = List<int>.filled(4 + body.length, 0);
    final length = body.length;
    frame[0] = (length >> 24) & 0xff;
    frame[1] = (length >> 16) & 0xff;
    frame[2] = (length >> 8) & 0xff;
    frame[3] = length & 0xff;
    frame.setRange(4, frame.length, body);
    return frame;
  }

  List<int> _encode() {
    final builder = BytesBuilder();
    _tag(builder, 1, 0);
    _varint(builder, protocolVersion);
    _string(builder, 2, sourceId);
    _string(builder, 3, destinationId);
    _string(builder, 4, namespace);
    _tag(builder, 5, 0);
    _varint(builder, payloadType);
    _string(builder, 6, payload);
    return builder.toBytes();
  }

  static CastMessage decode(List<int> data) {
    var protocolVersion = 0;
    var sourceId = '';
    var destinationId = '';
    var namespace = '';
    var payloadType = 0;
    var payload = '';
    var index = 0;

    int readVarint() {
      var result = 0;
      var shift = 0;
      while (true) {
        final byte = data[index++];
        result |= (byte & 0x7f) << shift;
        if (byte < 0x80) return result;
        shift += 7;
        if (shift > 63) throw const FormatException('Bad varint');
      }
    }

    while (index < data.length) {
      final key = readVarint();
      final field = key >> 3;
      final wire = key & 7;
      switch (wire) {
        case 0:
          final value = readVarint();
          if (field == 1) protocolVersion = value;
          if (field == 5) payloadType = value;
        case 2:
          final length = readVarint();
          if (index + length > data.length) {
            throw const FormatException('Truncated field');
          }
          final bytes = data.sublist(index, index + length);
          index += length;
          final text = utf8.decode(bytes, allowMalformed: true);
          if (field == 2) sourceId = text;
          if (field == 3) destinationId = text;
          if (field == 4) namespace = text;
          if (field == 6) payload = text;
        case 1:
          index += 8;
        case 5:
          index += 4;
        default:
          throw const FormatException('Unsupported wire type');
      }
    }
    return CastMessage(
      protocolVersion: protocolVersion,
      sourceId: sourceId,
      destinationId: destinationId,
      namespace: namespace,
      payloadType: payloadType,
      payload: payload,
    );
  }
}

void _tag(BytesBuilder builder, int field, int wire) =>
    builder.addByte((field << 3) | wire);

void _varint(BytesBuilder builder, int value) {
  var remaining = value;
  while (remaining >= 0x80) {
    builder.addByte((remaining & 0x7f) | 0x80);
    remaining >>= 7;
  }
  builder.addByte(remaining);
}

void _string(BytesBuilder builder, int field, String value) {
  final bytes = utf8.encode(value);
  _tag(builder, field, 2);
  _varint(builder, bytes.length);
  builder.add(bytes);
}
