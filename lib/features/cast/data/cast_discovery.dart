import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dream_cast/features/cast/domain/cast_target.dart';

/// Finds Chromecast-like devices with an SSDP `M-SEARCH` probe.
///
/// The responses are unicast, so the app does not need a multicast wake lock:
/// it only has to send one datagram to the SSDP multicast group and read the
/// replies on the socket it already owns.
final class CastDiscovery {
  const CastDiscovery();

  static const _ssdpAddress = '239.255.255.250';
  static const _ssdpPort = 1900;
  static const _searchTarget = 'urn:dial-multiscreen-org:service:dial:1';

  Future<List<CastTarget>> discover({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final found = <String, CastTarget>{};
    final pending = <Future<void>>[];
    final locations = <String>{};
    RawDatagramSocket? socket;
    Timer? probeTimer;
    try {
      socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        0,
        reuseAddress: true,
      );
      socket.broadcastEnabled = true;

      final probe = utf8.encode(
        'M-SEARCH * HTTP/1.1\r\n'
        'HOST: $_ssdpAddress:$_ssdpPort\r\n'
        'MAN: "ssdp:discover"\r\n'
        'MX: 2\r\n'
        'ST: $_searchTarget\r\n'
        '\r\n',
      );

      void sendProbe() {
        try {
          socket?.send(probe, InternetAddress(_ssdpAddress), _ssdpPort);
        } on Object {
          // A single lost probe is fine, the timer sends another one.
        }
      }

      sendProbe();
      probeTimer = Timer.periodic(const Duration(milliseconds: 900), (timer) {
        if (timer.tick >= 3) {
          timer.cancel();
          return;
        }
        sendProbe();
      });

      final done = Completer<void>();
      final subscription = socket.listen(
        (event) {
          if (event != RawSocketEvent.read) return;
          final datagram = socket?.receive();
          if (datagram == null) return;
          final headers = _parseHeaders(
            utf8.decode(datagram.data, allowMalformed: true),
          );
          final location = headers['location'];
          if (location == null || !locations.add(location)) return;
          pending.add(
            _describe(location).then((target) {
              if (target != null) found[target.id] = target;
            }),
          );
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        onError: (Object _) {
          if (!done.isCompleted) done.complete();
        },
      );

      await done.future.timeout(timeout, onTimeout: () {});
      await subscription.cancel();
      probeTimer.cancel();

      // Give the description requests a moment to finish; they are short.
      await Future.wait(pending).timeout(
        const Duration(seconds: 3),
        onTimeout: () => const [],
      );
    } finally {
      probeTimer?.cancel();
      socket?.close();
    }

    final targets = found.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return targets;
  }

  Future<CastTarget?> _describe(String location) async {
    final uri = Uri.tryParse(location);
    if (uri == null || !uri.hasScheme) return null;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final request = await client.getUrl(uri);
      request.headers.set(HttpHeaders.acceptHeader, 'text/xml, */*');
      final response = await request.close().timeout(
        const Duration(seconds: 3),
      );
      if (response.statusCode != HttpStatus.ok) return null;
      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 3));
      final deviceType = _tag(body, 'deviceType') ?? '';
      if (!deviceType.contains('dial-multiscreen-org:device:dial')) {
        return null;
      }
      final udn = _tag(body, 'UDN');
      final name = _tag(body, 'friendlyName');
      final model = _tag(body, 'modelName');
      final host = uri.host;
      if (host.isEmpty) return null;
      return CastTarget(
        id: udn ?? 'cast:$host',
        name: (name?.trim().isNotEmpty ?? false)
            ? name!.trim()
            : (model?.trim().isNotEmpty ?? false)
            ? model!.trim()
            : 'Chromecast',
        host: host,
        model: model?.trim(),
      );
    } on Object {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Map<String, String> _parseHeaders(String message) {
    final headers = <String, String>{};
    for (final line in message.split('\r\n')) {
      final separator = line.indexOf(':');
      if (separator <= 0) continue;
      headers[line.substring(0, separator).trim().toLowerCase()] = line
          .substring(separator + 1)
          .trim();
    }
    return headers;
  }

  static String? _tag(String xml, String tag) {
    final match = RegExp(
      '<$tag(?:\\s[^>]*)?>(.*?)</$tag>',
      dotAll: true,
      caseSensitive: false,
    ).firstMatch(xml);
    return match?.group(1)?.trim();
  }
}
