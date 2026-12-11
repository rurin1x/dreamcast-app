import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dream_cast/core/database/app_database.dart';
import 'package:dream_cast/features/downloads/data/download_service.dart';
import 'package:dream_cast/features/releases/domain/release.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// Serves one fMP4 rendition: an init segment plus two `.m4s` parts.
final class _RenditionServer {
  _RenditionServer(this._server) {
    _server.listen((request) async {
      final response = request.response;
      switch (request.uri.path) {
        case '/v1080/index.m3u8':
          response.headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
          );
          response.write('''
#EXTM3U
#EXT-X-TARGETDURATION:4
#EXT-X-MAP:URI="init.mp4"
#EXTINF:3.0,
seg0.m4s
#EXTINF:3.0,
seg1.m4s
#EXT-X-ENDLIST
''');
        case '/v1080/init.mp4':
          response.add('INIT-'.codeUnits);
        case '/v1080/seg0.m4s':
          response.add('S0-'.codeUnits);
        case '/v1080/seg1.m4s':
          response.add('S1-'.codeUnits);
        default:
          response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
  }

  static Future<_RenditionServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _RenditionServer(server);
  }

  final HttpServer _server;

  String get origin => 'http://127.0.0.1:${_server.port}';

  Future<void> close() => _server.close(force: true);
}

void main() {
  late AppDatabase db;
  late Directory documents;
  late _RenditionServer origin;
  late DownloadService service;

  final release = const DreamRelease(
    id: 623,
    title: 'Detective',
    originalTitle: 'Detective',
    url: 'https://example.com/release',
  );

  DreamEpisode episode(String id, int ordinal) => DreamEpisode(
    id: id,
    releaseId: release.id,
    ordinal: ordinal,
    title: 'Episode $ordinal',
    file: 'ep$ordinal.m3u8',
  );

  DreamStream stream() => DreamStream(
    id: 'stream-1',
    releaseId: release.id,
    episodeId: 'ep1',
    url: Uri.parse('${origin.origin}/v1080/index.m3u8'),
    type: DreamStreamType.hls,
    quality: 1080,
  );

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    documents = await Directory.systemTemp.createTemp('download_bundle_test_');
    origin = await _RenditionServer.start();
    service = DownloadService(
      db,
      Dio(),
      useForegroundTask: false,
      documentsDirectory: () async => documents,
    );
  });

  tearDown(() async {
    await origin.close();
    await db.close();
    if (await documents.exists()) await documents.delete(recursive: true);
  });

  test('keeps a bundle download as one glued mp4', () async {
    final target = episode('ep1', 1);
    await service.startDownload(
      release: release,
      episode: target,
      stream: stream(),
      bundle: true,
    );
    await service.runDownload(
      release: release,
      episode: target,
      stream: stream(),
      cancelToken: CancelToken(),
      bundle: true,
    );

    final record = await db.downloadedEpisode(release.id, target.id);
    expect(record, isNotNull);
    expect(record!.status, 'completed');
    expect(record.localFilePath, contains('downloads'));
    expect(record.localFilePath, endsWith('.mp4'));

    final file = File(record.localFilePath);
    expect(await file.readAsString(), 'INIT-S0-S1-');
    expect(record.fileSize, await file.length());
    expect(record.downloadedBytes, record.fileSize);

    await service.deleteDownload(release.id, target.id);
    expect(await file.exists(), isFalse);
    expect(await db.downloadedEpisode(release.id, target.id), isNull);
  });

  test('batch download keeps every episode as one file', () async {
    final first = episode('ep1', 1);
    final second = episode('ep2', 2);
    await service.startBatchDownload(
      release: release,
      requests: [
        DreamEpisodeDownloadRequest(
          episode: first,
          stream: stream(),
          bundle: true,
        ),
        DreamEpisodeDownloadRequest(
          episode: second,
          stream: stream(),
          bundle: true,
        ),
      ],
    );
    await service.runBatchDownload(
      release: release,
      requests: [
        DreamEpisodeDownloadRequest(
          episode: first,
          stream: stream(),
          bundle: true,
        ),
        DreamEpisodeDownloadRequest(
          episode: second,
          stream: stream(),
          bundle: true,
        ),
      ],
      batch: null,
      stopOnCancel: true,
    );

    for (final target in [first, second]) {
      final record = await db.downloadedEpisode(release.id, target.id);
      expect(record?.status, 'completed');
      expect(record?.localFilePath, endsWith('.mp4'));
      expect(await File(record!.localFilePath).readAsString(), 'INIT-S0-S1-');
    }
  });
}
