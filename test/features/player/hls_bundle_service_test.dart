import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dream_cast/features/player/data/hls_bundle_service.dart';
import 'package:dream_cast/features/releases/domain/release.dart';
import 'package:flutter_test/flutter_test.dart';

/// A tiny origin server: the service talks to it exactly like it talks to the
/// real provider, so playlist resolution, parallel segment fetches and the
/// merge are all exercised for real.
final class _OriginServer {
  _OriginServer(this._server) {
    _server.listen(_handle);
  }

  static Future<_OriginServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _OriginServer(server);
  }

  final HttpServer _server;
  final requests = <String>[];

  String get origin => 'http://127.0.0.1:${_server.port}';

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    requests.add(path);
    final response = request.response;

    switch (path) {
      case '/master.m3u8':
        response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        response.write('''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=854x480
v480/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080
v1080/index.m3u8
''');
      case '/v1080/index.m3u8':
        response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        response.write('''
#EXTM3U
#EXT-X-VERSION:7
#EXT-X-TARGETDURATION:4
#EXT-X-MAP:URI="init.mp4"
#EXTINF:3.0,
seg0.m4s
#EXTINF:3.0,
seg1.m4s
#EXTINF:3.0,
seg2.m4s
#EXT-X-ENDLIST
''');
      case '/v480/index.m3u8':
        response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        response.write('''
#EXTM3U
#EXT-X-TARGETDURATION:4
#EXTINF:3.0,
low0.ts
#EXT-X-ENDLIST
''');
      case '/v1080/init.mp4':
        response.add('INIT-'.codeUnits);
      case '/v1080/seg0.m4s':
        response.add('S0-'.codeUnits);
      case '/v1080/seg1.m4s':
        response.add('S1-'.codeUnits);
      case '/v1080/seg2.m4s':
        response.add('S2-'.codeUnits);
      default:
        response.statusCode = HttpStatus.notFound;
    }

    await response.close();
  }
}

void main() {
  late Directory cache;
  late _OriginServer server;
  late HlsBundleService service;

  DreamStream stream({required String path, int quality = 1080}) {
    return DreamStream(
      id: 'stream-1',
      releaseId: 42,
      episodeId: 'ep-1',
      url: Uri.parse('${server.origin}$path'),
      type: DreamStreamType.hls,
      quality: quality,
    );
  }

  setUp(() async {
    cache = await Directory.systemTemp.createTemp('hls_bundle_test_');
    server = await _OriginServer.start();
    service = HlsBundleService(Dio(), cacheRoot: () async => cache);
  });

  tearDown(() async {
    await server.close();
    if (await cache.exists()) await cache.delete(recursive: true);
  });

  test(
    'glues the 1080p rendition into a single mp4 in playlist order',
    () async {
      final progress = <HlsBundleProgress>[];
      final file = await service.build(
        stream: stream(path: '/master.m3u8'),
        cancelToken: CancelToken(),
        onProgress: progress.add,
      );

      expect(file.path, endsWith('.mp4'));
      expect(await file.readAsString(), 'INIT-S0-S1-S2-');
      expect(progress.map((event) => event.segment), [1, 2, 3]);
      expect(progress.last.fraction, 1.0);
      // The 480p rendition must not be touched, and the parts are cleaned up.
      expect(server.requests.where((path) => path.contains('v480')), isEmpty);
      final bundleDir = Directory('${cache.path}/hls_bundles');
      final cached = bundleDir.listSync().map(
        (entry) => entry.uri.pathSegments.last,
      );
      expect(cached, hasLength(1));
      expect(cached.single, startsWith('r42_eep-1_1080'));
      expect(cached.single, endsWith('.mp4'));
    },
  );

  test('reuses the built file instead of downloading again', () async {
    final first = await service.build(
      stream: stream(path: '/master.m3u8'),
      cancelToken: CancelToken(),
    );
    server.requests.clear();
    final second = await service.build(
      stream: stream(path: '/master.m3u8'),
      cancelToken: CancelToken(),
    );

    expect(second.path, first.path);
    expect(server.requests, isEmpty);
  });

  test('downloadTo writes the glued file outside the cache', () async {
    final destination = await Directory.systemTemp.createTemp(
      'hls_bundle_destination_',
    );
    try {
      final progress = <HlsBundleProgress>[];
      final file = await service.downloadTo(
        stream: stream(path: '/master.m3u8'),
        basePath: '${destination.path}/episode',
        cancelToken: CancelToken(),
        onProgress: progress.add,
      );

      expect(file.path, endsWith('episode.mp4'));
      expect(await file.readAsString(), 'INIT-S0-S1-S2-');
      expect(progress.last.fraction, 1.0);
      expect(Directory('${cache.path}/hls_bundles').existsSync(), isFalse);
    } finally {
      await destination.delete(recursive: true);
    }
  });

  test('rejects a stream with separate audio', () async {
    final master = await _MasterWithAudio.start();

    try {
      final audioStream = DreamStream(
        id: 'stream-1',
        releaseId: 42,
        episodeId: 'ep-1',
        url: Uri.parse('${master.origin}/master.m3u8'),
        type: DreamStreamType.hls,
        quality: 1080,
      );

      await expectLater(
        service.build(stream: audioStream, cancelToken: CancelToken()),
        throwsA(
          isA<HlsBundleException>().having(
            (error) => error.message,
            'message',
            contains('отдельной дорожкой'),
          ),
        ),
      );
    } finally {
      await master.close();
    }
  });

  test('rejects an encrypted playlist', () async {
    final encrypted = await _EncryptedServer.start();

    try {
      final encryptedStream = DreamStream(
        id: 'stream-1',
        releaseId: 42,
        episodeId: 'ep-1',
        url: Uri.parse('${encrypted.origin}/index.m3u8'),
        type: DreamStreamType.hls,
        quality: 1080,
      );

      await expectLater(
        service.build(stream: encryptedStream, cancelToken: CancelToken()),
        throwsA(
          isA<HlsBundleException>().having(
            (error) => error.message,
            'message',
            contains('шифрованием'),
          ),
        ),
      );
    } finally {
      await encrypted.close();
    }
  });

  test('rejects a non-HLS stream', () async {
    final mp4 = DreamStream(
      id: 'stream-1',
      releaseId: 42,
      episodeId: 'ep-1',
      url: Uri.parse('${server.origin}/movie.mp4'),
      type: DreamStreamType.mp4,
      quality: 1080,
    );

    await expectLater(
      service.build(stream: mp4, cancelToken: CancelToken()),
      throwsA(isA<HlsBundleException>()),
    );
  });

  test('clear() removes every cached bundle', () async {
    await service.build(
      stream: stream(path: '/master.m3u8'),
      cancelToken: CancelToken(),
    );
    final bundleDir = Directory('${cache.path}/hls_bundles');
    expect(bundleDir.existsSync(), isTrue);

    await service.clear();

    expect(bundleDir.existsSync(), isFalse);
  });

  test('adds a global sidx index so a fragmented MP4 can be seeked', () async {
    final init = _fragmentedInit();
    final segments = [
      _fragment(decodeTime: 0, fill: 64),
      _fragment(decodeTime: 900000, fill: 48, withStyp: true),
      _fragment(decodeTime: 1800000, fill: 32),
    ];
    final fragmented = await _FragmentedServer.start(
      init: init,
      segments: segments,
    );

    try {
      final fragmentedStream = DreamStream(
        id: 'stream-1',
        releaseId: 42,
        episodeId: 'ep-1',
        url: Uri.parse('${fragmented.origin}/index.m3u8'),
        type: DreamStreamType.hls,
        quality: 1080,
      );

      final file = await service.build(
        stream: fragmentedStream,
        cancelToken: CancelToken(),
      );
      final glued = await file.readAsBytes();

      expect(glued.sublist(0, init.length), init);
      var offset = init.length;
      final header = ByteData.sublistView(glued, offset);
      final sidxSize = header.getUint32(0);
      expect(String.fromCharCodes(glued, offset + 4, offset + 8), 'sidx');
      expect(sidxSize, 32 + 12 * segments.length);

      final sidx = ByteData.sublistView(glued, offset + 8, offset + sidxSize);
      expect(sidx.getUint32(0), 0); // version 0
      expect(sidx.getUint32(4), 1); // track id
      expect(sidx.getUint32(8), 90000); // timescale
      expect(sidx.getUint16(22), segments.length); // reference count

      int reference(int index, int field) =>
          sidx.getUint32(24 + 12 * index + 4 * field);
      // The `styp` box before the second `moof` is not part of the index.
      expect(reference(0, 0), segments[0].length);
      expect(reference(1, 0), segments[1].length - 16);
      expect(reference(2, 0), segments[2].length);
      expect(
        [for (var i = 0; i < segments.length; i++) reference(i, 1)],
        [900000, 900000, 900000],
      );

      offset += sidxSize;
      expect(String.fromCharCodes(glued, offset + 4, offset + 8), 'moof');
      expect(
        glued.length,
        init.length +
            sidxSize +
            segments[0].length +
            (segments[1].length - 16) +
            segments[2].length,
      );
    } finally {
      await fragmented.close();
    }
  });
}

/// Builds a minimal fragmented MP4 init segment: a video track with a 90 kHz
/// timescale, exactly like a real HLS rendition.
Uint8List _fragmentedInit() {
  final tkhd = _box('tkhd', [
    0, 0, 0, 0, // version + flags
    ..._uint32(0), // creation time
    ..._uint32(0), // modification time
    ..._uint32(1), // track id
  ]);
  final mdhd = _box('mdhd', [
    0, 0, 0, 0, // version + flags
    ..._uint32(0), // creation time
    ..._uint32(0), // modification time
    ..._uint32(90000), // timescale
  ]);
  final hdlr = _box('hdlr', [
    0, 0, 0, 0, // version + flags
    ..._uint32(0), // pre_defined
    ...'vide'.codeUnits, // handler type
  ]);
  final trak = _box('trak', [
    ...tkhd,
    ..._box('mdia', [...mdhd, ...hdlr]),
  ]);
  return _concat([
    ..._box('ftyp', [...'isom'.codeUnits, ..._uint32(0)]),
    ..._box('moov', [..._box('mvex', const []), ...trak]),
  ]);
}

/// One media part of the fragmented MP4 above.
Uint8List _fragment({
  required int decodeTime,
  required int fill,
  bool withStyp = false,
}) {
  final tfhd = _box('tfhd', [
    0, 0, 0x02, 0, // default-base-is-moof
    ..._uint32(1), // track id
  ]);
  final tfdt = _box('tfdt', [
    1, 0, 0, 0, // version 1 + flags
    ..._uint64(decodeTime),
  ]);
  final moof = _box('moof', [
    ..._box('mfhd', [0, 0, 0, 0, ..._uint32(1)]),
    ..._box('traf', [...tfhd, ...tfdt]),
  ]);
  return _concat([
    if (withStyp) ..._box('styp', [0, 0, 0, 0, ...'msdh'.codeUnits]),
    ...moof,
    ..._box('mdat', List<int>.filled(fill, 0x21)),
  ]);
}

Uint8List _box(String type, List<int> payload) {
  final size = 8 + payload.length;
  return _concat([
    (size >> 24) & 0xff,
    (size >> 16) & 0xff,
    (size >> 8) & 0xff,
    size & 0xff,
    ...type.codeUnits,
    ...payload,
  ]);
}

List<int> _uint32(int value) => [
  (value >> 24) & 0xff,
  (value >> 16) & 0xff,
  (value >> 8) & 0xff,
  value & 0xff,
];

List<int> _uint64(int value) => [
  ..._uint32((value >> 32) & 0xffffffff),
  ..._uint32(value & 0xffffffff),
];

Uint8List _concat(List<int> parts) => Uint8List.fromList(parts);

/// Serves a fragmented MP4 rendition with a media playlist.
final class _FragmentedServer {
  _FragmentedServer(this._server, this._files) {
    _server.listen(_handle);
  }

  static Future<_FragmentedServer> start({
    required Uint8List init,
    required List<Uint8List> segments,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final files = <String, Uint8List>{'/init.mp4': init};
    final playlist = StringBuffer()
      ..writeln('#EXTM3U')
      ..writeln('#EXT-X-VERSION:6')
      ..writeln('#EXT-X-TARGETDURATION:10')
      ..writeln('#EXT-X-MAP:URI="init.mp4"');
    for (var index = 0; index < segments.length; index++) {
      final name = 'seg$index.m4s';
      files['/$name'] = segments[index];
      playlist
        ..writeln('#EXTINF:10.0,')
        ..writeln(name);
    }
    playlist.writeln('#EXT-X-ENDLIST');
    files['/index.m3u8'] = Uint8List.fromList(playlist.toString().codeUnits);
    return _FragmentedServer(server, files);
  }

  final HttpServer _server;
  final Map<String, Uint8List> _files;

  String get origin => 'http://127.0.0.1:${_server.port}';

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final body = _files[request.uri.path];
    if (body == null) {
      request.response.statusCode = HttpStatus.notFound;
    } else {
      request.response.add(body);
    }
    await request.response.close();
  }
}

/// Serves a master playlist whose 1080p variant has a separate audio rendition.
final class _MasterWithAudio {
  _MasterWithAudio(this._server) {
    _server.listen((request) async {
      request.response.write('''
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="ru",URI="audio.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080,AUDIO="aud"
v1080/index.m3u8
''');
      await request.response.close();
    });
  }

  static Future<_MasterWithAudio> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _MasterWithAudio(server);
  }

  final HttpServer _server;

  String get origin => 'http://127.0.0.1:${_server.port}';

  Future<void> close() => _server.close(force: true);
}

final class _EncryptedServer {
  _EncryptedServer(this._server) {
    _server.listen((request) async {
      request.response.write('''
#EXTM3U
#EXT-X-KEY:METHOD=AES-128,URI="key.bin"
#EXTINF:3.0,
seg0.m4s
#EXT-X-ENDLIST
''');
      await request.response.close();
    });
  }

  static Future<_EncryptedServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _EncryptedServer(server);
  }

  final HttpServer _server;

  String get origin => 'http://127.0.0.1:${_server.port}';

  Future<void> close() => _server.close(force: true);
}
