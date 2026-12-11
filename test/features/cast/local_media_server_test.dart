import 'dart:io';

import 'package:dream_cast/features/cast/data/local_media_server.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory wrapper;
  late Directory root;
  late LocalMediaServer server;
  late HttpClient http;

  setUp(() async {
    wrapper = await Directory.systemTemp.createTemp('local_media_server_test_');
    root = Directory('${wrapper.path}/served')..createSync();
    await File(
      '${root.path}/media.mp4',
    ).writeAsBytes(List<int>.generate(10, (index) => index));
    server = await LocalMediaServer.start(
      root: root,
      entryName: 'media.mp4',
      bindAddress: InternetAddress.loopbackIPv4,
      advertisedHost: '127.0.0.1',
    );
    http = HttpClient();
  });

  tearDown(() async {
    http.close(force: true);
    await server.stop();
    if (await wrapper.exists()) await wrapper.delete(recursive: true);
  });

  Future<(HttpClientResponse, List<int>)> request(
    Uri uri, {
    String method = 'GET',
    String? range,
  }) async {
    final request = await http.openUrl(method, uri);
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    final response = await request.close();
    final body = <int>[];
    await for (final chunk in response) {
      body.addAll(chunk);
    }
    return (response, body);
  }

  test('advertises the LAN URL of the requested entry', () {
    expect(server.uri.scheme, 'http');
    expect(server.uri.host, '127.0.0.1');
    expect(server.uri.path, '/media.mp4');
    expect(server.port, greaterThan(0));
  });

  test('serves the whole file with range support', () async {
    final (response, body) = await request(server.uri);

    expect(response.statusCode, HttpStatus.ok);
    expect(body, List<int>.generate(10, (index) => index));
    expect(response.headers.contentType?.mimeType, 'video/mp4');
    expect(response.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
  });

  test('answers byte ranges for seeking', () async {
    final (response, body) = await request(server.uri, range: 'bytes=2-5');

    expect(response.statusCode, HttpStatus.partialContent);
    expect(body, [2, 3, 4, 5]);
    expect(
      response.headers.value(HttpHeaders.contentRangeHeader),
      'bytes 2-5/10',
    );
  });

  test('answers suffix ranges', () async {
    final (response, body) = await request(server.uri, range: 'bytes=-3');

    expect(response.statusCode, HttpStatus.partialContent);
    expect(body, [7, 8, 9]);
  });

  test('rejects an invalid range', () async {
    final (response, _) = await request(server.uri, range: 'bytes=99-120');

    expect(response.statusCode, HttpStatus.requestedRangeNotSatisfiable);
  });

  test('answers HEAD without a body', () async {
    final (response, body) = await request(server.uri, method: 'HEAD');

    expect(response.statusCode, HttpStatus.ok);
    expect(body, isEmpty);
    expect(response.headers.contentLength, 10);
  });

  test('does not escape the served folder', () async {
    await File('${wrapper.path}/secret.txt').writeAsString('secret');
    final (response, _) = await request(
      Uri.parse('${server.uri.origin}/..%2Fsecret.txt'),
    );

    expect(response.statusCode, HttpStatus.notFound);
  });

  test('refuses to start when the file is missing', () async {
    await expectLater(
      LocalMediaServer.start(
        root: root,
        entryName: 'missing.mp4',
        bindAddress: InternetAddress.loopbackIPv4,
        advertisedHost: '127.0.0.1',
      ),
      throwsA(isA<LocalMediaServerException>()),
    );
  });
}
