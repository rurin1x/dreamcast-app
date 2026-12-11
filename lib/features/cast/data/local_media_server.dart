import 'dart:async';
import 'dart:io';

/// A tiny read-only HTTP server for the HLS files produced on the phone.
///
/// The receiver fetches the playlist and the segments directly, so the server
/// must survive Range requests (used by MP4 players) and must not cache HLS
/// playlists, which change while the transcode runs.
final class LocalMediaServer {
  HttpServer? _server;
  Directory? _root;
  String? _address;
  int _requestCount = 0;
  String? _lastPath;

  bool get isRunning => _server != null;

  /// How many files the receiver has fetched so far. Zero after a while means
  /// the TV is not reaching this phone at all.
  int get requestCount => _requestCount;

  /// The last file requested by the receiver, for diagnostics.
  String? get lastRequestPath => _lastPath;

  Uri get baseUri {
    final server = _server;
    final address = _address;
    if (server == null || address == null) {
      throw StateError('The media server is not running.');
    }
    return Uri.parse('http://$address:${server.port}/');
  }

  Future<Uri> start(Directory root, {String? address}) async {
    await stop();
    final host = address ?? await findLanAddress();
    if (host == null) {
      throw const LocalNetworkException(
        'Телефон не подключён к Wi-Fi. Трансляция работает только по локальной сети.',
      );
    }
    _root = root;
    _address = host;
    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    server.autoCompress = false;
    _server = server;
    unawaited(_serve(server));
    return baseUri;
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    _root = null;
    _address = null;
    _requestCount = 0;
    _lastPath = null;
    await server?.close(force: true);
  }

  Future<void> _serve(HttpServer server) async {
    await for (final request in server) {
      unawaited(_handle(request));
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    _requestCount++;
    _lastPath = request.uri.path;
    response.headers.set('Access-Control-Allow-Origin', '*');
    response.headers.set('Access-Control-Allow-Headers', '*');
    response.headers.set('Accept-Ranges', 'bytes');
    response.headers.set('Cache-Control', 'no-store');
    try {
      if (request.method == 'OPTIONS') {
        response.statusCode = HttpStatus.noContent;
        await response.close();
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }
      final file = _resolve(request.uri.path);
      if (file == null || !file.existsSync()) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      final length = file.lengthSync();
      var start = 0;
      var end = length - 1;
      var partial = false;
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) {
        final match = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(range);
        if (match != null) {
          final rawStart = match.group(1);
          final rawEnd = match.group(2);
          if (rawStart != null && rawStart.isNotEmpty) {
            start = int.tryParse(rawStart) ?? 0;
          }
          if (rawEnd != null && rawEnd.isNotEmpty) {
            end = int.tryParse(rawEnd) ?? (length - 1);
          }
          partial = true;
        }
      }
      if (start < 0 || start >= length) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
        await response.close();
        return;
      }
      end = end.clamp(start, length - 1);
      response.statusCode = partial
          ? HttpStatus.partialContent
          : HttpStatus.ok;
      response.headers.contentType = ContentType.parse(
        _contentType(file.path),
      );
      response.headers.contentLength = end - start + 1;
      if (partial) {
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$length',
        );
      }
      if (request.method == 'HEAD') {
        await response.close();
        return;
      }
      await response.addStream(file.openRead(start, end + 1));
      await response.close();
    } on Object {
      try {
        await response.close();
      } on Object {
        // The receiver already dropped the connection.
      }
    }
  }

  File? _resolve(String rawPath) {
    final root = _root;
    if (root == null) return null;
    final decoded = Uri.decodeComponent(rawPath);
    final relative = decoded.startsWith('/')
        ? decoded.substring(1)
        : decoded;
    if (relative.isEmpty) return null;
    final segments = relative.split('/');
    if (segments.any((part) => part.isEmpty || part == '..')) return null;
    final file = File('${root.path}${Platform.pathSeparator}${segments.join(Platform.pathSeparator)}');
    final rootPath = root.absolute.path;
    if (!file.absolute.path.startsWith(rootPath)) return null;
    return file;
  }

  static String _contentType(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.m3u8')) return 'application/vnd.apple.mpegurl';
    if (lower.endsWith('.ts')) return 'video/mp2t';
    if (lower.endsWith('.m4s')) return 'video/iso.segment';
    if (lower.endsWith('.mp4') || lower.endsWith('.m4v')) return 'video/mp4';
    if (lower.endsWith('.mpd')) return 'application/dash+xml';
    return 'application/octet-stream';
  }
}

final class LocalNetworkException implements Exception {
  const LocalNetworkException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Best-effort Wi-Fi/Ethernet IPv4 address of this device.
Future<String?> findLanAddress() async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
    includeLoopback: false,
  );
  String? best;
  var bestScore = -100;
  for (final interface in interfaces) {
    final name = interface.name.toLowerCase();
    for (final address in interface.addresses) {
      final value = address.address;
      if (value.startsWith('169.254.')) continue;
      var score = 0;
      if (name.startsWith('wlan') || name.contains('wifi')) {
        score += 40;
      } else if (name.startsWith('ap') || name.contains('softap')) {
        score += 30;
      } else if (name.startsWith('eth') || name.contains('rndis')) {
        score += 20;
      } else if (name.startsWith('rmnet') ||
          name.startsWith('ccmni') ||
          name.startsWith('pdp')) {
        score -= 60;
      }
      if (value.startsWith('192.168.')) {
        score += 12;
      } else if (value.startsWith('10.')) {
        score += 10;
      } else if (RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(value)) {
        score += 8;
      } else {
        score -= 30;
      }
      if (score > bestScore) {
        bestScore = score;
        best = value;
      }
    }
  }
  return bestScore > 0 ? best : null;
}
