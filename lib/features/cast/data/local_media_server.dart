import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

/// A user-facing failure while exposing a local file to the receiver.
final class LocalMediaServerException implements Exception {
  const LocalMediaServerException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Serves a local media file (or a whole HLS folder) over HTTP.
///
/// A Chromecast cannot read the phone's file system: it always fetches the
/// media by URL. Handing it a small HTTP server on the phone keeps the file
/// untouched (no re-encode) while the receiver streams it over Wi-Fi. Range
/// requests are answered, so seeking on the TV works as well.
final class LocalMediaServer {
  LocalMediaServer._(this._root, this._server, this._uri);

  final Directory _root;
  final HttpServer _server;
  final Uri _uri;

  /// The URL the receiver should load.
  Uri get uri => _uri;

  int get port => _server.port;

  /// Starts serving [entryName] from [root]. Relative URLs inside an HLS
  /// playlist are resolved against [root], so a downloaded episode folder works
  /// as is.
  ///
  /// [bindAddress] and [advertisedHost] exist for tests: in production the
  /// server listens on every interface and advertises the phone's LAN address.
  static Future<LocalMediaServer> start({
    required Directory root,
    required String entryName,
    InternetAddress? bindAddress,
    String? advertisedHost,
  }) async {
    final entry = File(p.join(root.path, entryName));
    if (!await entry.exists()) {
      throw const LocalMediaServerException(
        'Скачанный файл не найден на устройстве.',
      );
    }

    final host = advertisedHost ?? await _lanHost();
    final server = await HttpServer.bind(
      bindAddress ?? InternetAddress.anyIPv4,
      0,
    );
    final uri = Uri(
      scheme: 'http',
      host: host,
      port: server.port,
      pathSegments: [entryName],
    );
    final instance = LocalMediaServer._(root, server, uri);
    server.listen(instance._handle, onError: (Object _) {});
    return instance;
  }

  Future<void> stop() async {
    try {
      await _server.close(force: true);
    } catch (_) {
      // The socket may already be closed.
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    response.headers
      ..set(HttpHeaders.accessControlAllowOriginHeader, '*')
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.cacheControlHeader, 'no-store');

    try {
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }

      final file = await _resolve(request.uri.path);
      if (file == null) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }

      final total = await file.length();
      response.headers.contentType = _contentType(file.path);

      final range = request.headers.value(HttpHeaders.rangeHeader);
      final parsed = range == null ? null : _parseRange(range, total);
      if (range != null && parsed == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
        await response.close();
        return;
      }

      if (parsed != null) {
        final (start, end) = parsed;
        response.statusCode = HttpStatus.partialContent;
        response.headers
          ..set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$total')
          ..contentLength = end - start + 1;
        if (request.method == 'GET') {
          await response.addStream(file.openRead(start, end + 1));
        }
      } else {
        response.statusCode = HttpStatus.ok;
        response.headers.contentLength = total;
        if (request.method == 'GET') {
          await response.addStream(file.openRead());
        }
      }
      await response.close();
    } catch (_) {
      try {
        response.statusCode = HttpStatus.internalServerError;
        await response.close();
      } catch (_) {}
    }
  }

  Future<File?> _resolve(String rawPath) async {
    String decoded;
    try {
      decoded = Uri.decodeComponent(rawPath);
    } catch (_) {
      return null;
    }
    final relative = decoded.startsWith('/') ? decoded.substring(1) : decoded;
    if (relative.isEmpty) return null;

    final segments = relative.split('/');
    if (segments.any((segment) {
      return segment.isEmpty || segment == '.' || segment == '..';
    })) {
      return null;
    }

    final file = File(p.joinAll([_root.path, ...segments]));
    if (!p.isWithin(_root.path, file.path)) return null;
    return await file.exists() ? file : null;
  }

  /// Parses `bytes=start-end`, `bytes=start-` and `bytes=-suffix`.
  (int, int)? _parseRange(String header, int total) {
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
    if (match == null || total <= 0) return null;
    final rawStart = match.group(1)!;
    final rawEnd = match.group(2)!;
    if (rawStart.isEmpty && rawEnd.isEmpty) return null;

    if (rawStart.isEmpty) {
      final suffix = int.tryParse(rawEnd);
      if (suffix == null || suffix <= 0) return null;
      final start = (total - suffix).clamp(0, total);
      if (start >= total) return null;
      return (start, total - 1);
    }

    final start = int.tryParse(rawStart);
    if (start == null || start < 0 || start >= total) return null;
    final end = rawEnd.isEmpty
        ? total - 1
        : (int.tryParse(rawEnd) ?? total - 1).clamp(start, total - 1);
    return (start, end);
  }

  static ContentType _contentType(String path) {
    switch (p.extension(path).toLowerCase()) {
      case '.m3u8':
        return ContentType('application', 'vnd.apple.mpegurl');
      case '.mp4':
      case '.m4v':
        return ContentType('video', 'mp4');
      case '.webm':
        return ContentType('video', 'webm');
      case '.ts':
        return ContentType('video', 'mp2t');
      case '.aac':
        return ContentType('audio', 'aac');
      case '.m4a':
        return ContentType('audio', 'mp4');
      case '.vtt':
        return ContentType('text', 'vtt');
      default:
        return ContentType('application', 'octet-stream');
    }
  }

  static Future<String> _lanHost() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    InternetAddress? fallback;
    for (final interface in interfaces) {
      for (final address in interface.addresses) {
        if (address.isLoopback || address.isLinkLocal) continue;
        if (_isPrivateIpv4(address.address)) return address.address;
        fallback ??= address;
      }
    }
    final chosen = fallback;
    if (chosen == null) {
      throw const LocalMediaServerException(
        'Не удалось определить адрес телефона в сети Wi-Fi.',
      );
    }
    return chosen.address;
  }

  static bool _isPrivateIpv4(String address) {
    final parts = address.split('.').map(int.tryParse).toList();
    if (parts.length != 4 || parts.any((part) => part == null)) return false;
    final first = parts[0]!;
    final second = parts[1]!;
    if (first == 10) return true;
    if (first == 192 && second == 168) return true;
    if (first == 172 && second >= 16 && second <= 31) return true;
    return false;
  }
}
