import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dream_cast/features/releases/data/dream_cast_diagnostics.dart';
import 'package:dream_cast/features/releases/domain/release.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Progress of a single-file bundle build.
///
/// The unit is a media segment, not bytes: HLS segments of one rendition are
/// roughly the same size, and the counter is what the playlist gives us up
/// front, so the ring can be determinate from the first frame.
final class HlsBundleProgress {
  const HlsBundleProgress({
    required this.segment,
    required this.segmentCount,
    required this.bytes,
  });

  final int segment;
  final int segmentCount;
  final int bytes;

  double? get fraction =>
      segmentCount <= 0 ? null : (segment / segmentCount).clamp(0.0, 1.0);
}

/// A user-facing failure of the single-file build.
final class HlsBundleException implements Exception {
  const HlsBundleException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Where the bundle cache lives. Injected in tests so no platform channel is
/// needed.
typedef BundleCacheRoot = Future<Directory> Function();

/// Downloads a whole HLS rendition and glues it into a single playable file.
///
/// A rendition served as fragmented MP4 is a playlist plus an init segment
/// (`#EXT-X-MAP`) and many `.m4s` parts. Writing the init segment and the parts
/// one after another in playlist order produces a valid standalone MP4 that the
/// local player opens with a seek bar, without any remuxing step.
final class HlsBundleService {
  HlsBundleService(this._dio, {BundleCacheRoot? cacheRoot})
    : _cacheRoot = cacheRoot ?? getApplicationCacheDirectory;

  // HLS renditions consist of many small files. A few parallel requests keep
  // the download fast without hammering the server.
  static const _concurrency = 4;
  static const _folderName = 'hls_bundles';

  final Dio _dio;
  final BundleCacheRoot _cacheRoot;

  /// Returns the single file for [stream], building it on first use.
  ///
  /// The result is cached in the application cache directory, so picking the
  /// same episode again opens the file instantly. [onProgress] is called after
  /// every appended segment.
  Future<File> build({
    required DreamStream stream,
    required CancelToken cancelToken,
    void Function(HlsBundleProgress progress)? onProgress,
  }) async {
    if (stream.url.isScheme('file')) {
      return File(stream.url.toFilePath());
    }
    if (stream.type != DreamStreamType.hls) {
      throw const HlsBundleException(
        'Одним файлом можно скачать только HLS-поток.',
      );
    }

    final cacheDir = await _cacheDirectory();
    final cacheKey = _cacheKey(stream);
    // A finished bundle is reused without a single network request, so the same
    // episode opens instantly even if the connection dropped meanwhile.
    final cached = await _findCached(cacheDir, cacheKey);
    if (cached != null) {
      logDreamCastDiagnostic(
        'Bundle: reusing "${cached.path}", bytes=${await cached.length()}',
      );
      return cached;
    }

    final prepared = await _prepare(stream, cancelToken);
    final target = File(
      p.join(cacheDir.path, '$cacheKey${prepared.extension}'),
    );
    if (await target.exists() && await target.length() > 0) {
      logDreamCastDiagnostic(
        'Bundle: reusing "${target.path}", bytes=${await target.length()}',
      );
      return target;
    }

    logDreamCastDiagnostic(
      'Bundle: variant="${prepared.baseUri}", '
      'segments=${prepared.media.segmentCount}, '
      'init=${prepared.media.initUri != null}, '
      'container=${prepared.extension}, '
      'audioGroup=${prepared.audioGroup}',
    );

    return _downloadAndMerge(
      target: target,
      media: prepared.media,
      baseUri: prepared.baseUri,
      headers: stream.headers,
      cancelToken: cancelToken,
      onProgress: onProgress,
    );
  }

  /// Builds the same file straight into the offline library.
  ///
  /// Unlike [build] the result is never cached under the bundle folder: an
  /// offline episode must survive the player closing. The file name is derived
  /// from [basePath] plus the real container extension.
  Future<File> downloadTo({
    required DreamStream stream,
    required String basePath,
    required CancelToken cancelToken,
    void Function(HlsBundleProgress progress)? onProgress,
  }) async {
    if (stream.type != DreamStreamType.hls || stream.url.isScheme('file')) {
      throw const HlsBundleException(
        'Одним файлом можно скачать только HLS-поток.',
      );
    }

    final prepared = await _prepare(stream, cancelToken);
    final target = File('$basePath${prepared.extension}');
    if (await target.exists()) await target.delete();
    await target.parent.create(recursive: true);

    logDreamCastDiagnostic(
      'Bundle: downloading to "${target.path}", '
      'segments=${prepared.media.segmentCount}, '
      'init=${prepared.media.initUri != null}, '
      'container=${prepared.extension}',
    );

    return _downloadAndMerge(
      target: target,
      media: prepared.media,
      baseUri: prepared.baseUri,
      headers: stream.headers,
      cancelToken: cancelToken,
      onProgress: onProgress,
    );
  }

  /// Resolves the rendition and reads its media playlist.
  Future<_PreparedBundle> _prepare(
    DreamStream stream,
    CancelToken cancelToken,
  ) async {
    final headers = stream.headers;
    final masterUrl = stream.url.toString();
    final master = await _fetchText(masterUrl, headers, cancelToken);
    final variant = _resolveVariant(masterUrl, master, stream.quality);
    final variantUri = Uri.parse(variant.url);
    final mediaContent = variant.url == masterUrl
        ? master
        : await _fetchText(variant.url, headers, cancelToken);
    final media = _parseMediaPlaylist(mediaContent);

    if (media.isEmpty) {
      throw const HlsBundleException(
        'В HLS-плейлисте нет сегментов для скачивания.',
      );
    }
    if (media.encrypted) {
      throw const HlsBundleException(
        'Поток защищён шифрованием HLS — склеить его в один файл нельзя.',
      );
    }

    return _PreparedBundle(
      media: media,
      baseUri: variantUri,
      audioGroup: variant.audioGroup,
      extension: media.initUri != null ? '.mp4' : _extensionOf(media),
    );
  }

  /// Removes every cached bundle. Called when the viewer moves to the next
  /// episode or leaves the player: a full episode is too big to pile up.
  Future<void> clear() async {
    try {
      final dir = await _cacheDirectory(create: false);
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (error) {
      logDreamCastDiagnostic('Bundle: clear failed, error=$error');
    }
  }

  Future<File> _downloadAndMerge({
    required File target,
    required _HlsMediaPlaylist media,
    required Uri baseUri,
    required Map<String, String> headers,
    required CancelToken cancelToken,
    void Function(HlsBundleProgress progress)? onProgress,
  }) async {
    final partsDir = Directory('${target.path}.parts');
    if (await partsDir.exists()) {
      await partsDir.delete(recursive: true);
    }
    await partsDir.create(recursive: true);

    final part = File('${target.path}.part');
    if (await part.exists()) {
      await part.delete();
    }

    final sink = part.openWrite();
    var bytes = 0;
    var appended = 0;
    var partIndex = 0;

    Future<void> appendFile(File file) async {
      await sink.addStream(file.openRead());
      bytes += await file.length();
    }

    try {
      if (media.initUri != null) {
        final initFile = File(
          p.join(partsDir.path, 'init${p.extension(media.initUri!)}'),
        );
        await _downloadToFile(
          baseUri.resolve(media.initUri!),
          initFile,
          headers,
          cancelToken,
        );
        await appendFile(initFile);
        await initFile.delete();
      }

      for (
        var start = 0;
        start < media.segments.length;
        start += _concurrency
      ) {
        if (cancelToken.isCancelled) {
          throw const HlsBundleException('Скачивание отменено.');
        }
        final end = (start + _concurrency).clamp(0, media.segments.length);
        final urls = [
          for (var index = start; index < end; index++)
            baseUri.resolve(media.segments[index]),
        ];
        final files = <File>[];
        for (final url in urls) {
          final file = File(
            p.join(
              partsDir.path,
              'part_${partIndex.toString().padLeft(5, '0')}'
              '${_safeExtension(url.path)}',
            ),
          );
          partIndex++;
          files.add(file);
        }

        await Future.wait([
          for (var i = 0; i < urls.length; i++)
            _downloadToFile(urls[i], files[i], headers, cancelToken),
        ]);

        for (final file in files) {
          await appendFile(file);
          await file.delete();
          appended++;
          onProgress?.call(
            HlsBundleProgress(
              segment: appended,
              segmentCount: media.segmentCount,
              bytes: bytes,
            ),
          );
        }
        await sink.flush();
      }

      await sink.close();
      if (await target.exists()) {
        await target.delete();
      }
      await part.rename(target.path);
      logDreamCastDiagnostic(
        'Bundle: ready "${target.path}", bytes=${await target.length()}',
      );
      return target;
    } catch (error) {
      await sink.close().catchError((_) {});
      if (await part.exists()) {
        try {
          await part.delete();
        } catch (_) {}
      }
      rethrow;
    } finally {
      if (await partsDir.exists()) {
        try {
          await partsDir.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  Future<void> _downloadToFile(
    Uri url,
    File file,
    Map<String, String> headers,
    CancelToken cancelToken,
  ) async {
    final response = await _dio.get<List<int>>(
      url.toString(),
      options: Options(headers: headers, responseType: ResponseType.bytes),
      cancelToken: cancelToken,
    );
    final data = response.data;
    if (data == null || data.isEmpty) {
      throw HlsBundleException('Сервер вернул пустой сегмент: $url');
    }
    await file.writeAsBytes(data, flush: false);
  }

  Future<String> _fetchText(
    String url,
    Map<String, String> headers,
    CancelToken cancelToken,
  ) async {
    final response = await _dio.get<String>(
      url,
      options: Options(headers: headers),
      cancelToken: cancelToken,
    );
    final content = response.data;
    if (content == null || content.trim().isEmpty) {
      throw const HlsBundleException('Не удалось прочитать HLS-плейлист.');
    }
    return content;
  }

  Future<Directory> _cacheDirectory({bool create = true}) async {
    final base = await _cacheRoot();
    final dir = Directory(p.join(base.path, _folderName));
    if (create && !await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Finds a previously built file for [key], whatever container it ended in.
  Future<File?> _findCached(Directory dir, String key) async {
    if (!await dir.exists()) return null;
    await for (final entity in dir.list()) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (!name.startsWith('$key.')) continue;
      if (name.endsWith('.part')) continue;
      if (await entity.length() > 0) return entity;
    }
    return null;
  }

  _HlsVariant _resolveVariant(String masterUrl, String content, int quality) {
    if (!content.contains('#EXT-X-STREAM-INF')) {
      return _HlsVariant(url: masterUrl, height: quality, audioGroup: null);
    }

    final lines = content.split('\n');
    _HlsVariant? best;
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index].trim();
      if (!line.startsWith('#EXT-X-STREAM-INF:')) continue;
      String? uri;
      for (var next = index + 1; next < lines.length; next++) {
        final candidate = lines[next].trim();
        if (candidate.isEmpty) continue;
        if (candidate.startsWith('#')) break;
        uri = candidate;
        break;
      }
      if (uri == null) continue;

      final attributes = _parseAttributes(line);
      final resolution = attributes['RESOLUTION'];
      final height = resolution == null
          ? null
          : int.tryParse(resolution.split('x').last);
      final audioGroup = attributes['AUDIO'];
      final variant = _HlsVariant(
        url: Uri.parse(masterUrl).resolve(uri).toString(),
        height: height,
        audioGroup: audioGroup,
      );

      if (best == null || _isCloser(variant, best, quality)) {
        best = variant;
      }
    }

    final chosen = best;
    if (chosen == null) {
      return _HlsVariant(url: masterUrl, height: quality, audioGroup: null);
    }
    if (chosen.audioGroup != null &&
        _hasSeparateAudio(content, chosen.audioGroup!)) {
      throw const HlsBundleException(
        'Провайдер отдаёт звук отдельной дорожкой — склеить видео и звук '
        'в один файл без перекодирования нельзя.',
      );
    }
    return chosen;
  }

  bool _isCloser(_HlsVariant candidate, _HlsVariant current, int quality) {
    final candidateDistance = ((candidate.height ?? quality) - quality).abs();
    final currentDistance = ((current.height ?? quality) - quality).abs();
    if (candidateDistance == currentDistance) {
      return (candidate.height ?? 0) > (current.height ?? 0);
    }
    return candidateDistance < currentDistance;
  }

  bool _hasSeparateAudio(String master, String groupId) {
    for (final rawLine in master.split('\n')) {
      final line = rawLine.trim();
      if (!line.startsWith('#EXT-X-MEDIA:')) continue;
      final attributes = _parseAttributes(line);
      if (attributes['TYPE'] != 'AUDIO') continue;
      if (attributes['GROUP-ID'] != groupId) continue;
      final uri = attributes['URI'];
      if (uri != null && uri.isNotEmpty) return true;
    }
    return false;
  }

  /// Splits an HLS attribute list, keeping quoted commas inside values.
  Map<String, String> _parseAttributes(String line) {
    final colon = line.indexOf(':');
    final body = colon < 0 ? line : line.substring(colon + 1);
    final attributes = <String, String>{};
    final pattern = RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)');
    for (final match in pattern.allMatches(body)) {
      final key = match.group(1)!;
      var value = match.group(2)!.trim();
      if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
        value = value.substring(1, value.length - 1);
      }
      attributes[key] = value;
    }
    return attributes;
  }

  _HlsMediaPlaylist _parseMediaPlaylist(String content) {
    final segments = <String>[];
    String? initUri;
    var encrypted = false;

    for (final rawLine in content.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#')) {
        if (line.startsWith('#EXT-X-MAP:')) {
          final uri = _parseAttributes(line)['URI'];
          if (uri != null && uri.isNotEmpty) initUri = uri;
        } else if (line.startsWith('#EXT-X-KEY:')) {
          final method = _parseAttributes(line)['METHOD'];
          if (method != null && method != 'NONE') encrypted = true;
        }
        continue;
      }
      segments.add(line);
    }

    return _HlsMediaPlaylist(
      initUri: initUri,
      segments: segments,
      encrypted: encrypted,
    );
  }

  String _extensionOf(_HlsMediaPlaylist media) {
    if (media.segments.isEmpty) return '.mp4';
    final extension = p
        .extension(Uri.parse(media.segments.first).path)
        .toLowerCase();
    return extension == '.ts' ? '.ts' : '.mp4';
  }

  String _safeExtension(String path) {
    final extension = p.extension(path);
    if (extension.isEmpty || extension.length > 5) return '.bin';
    return extension;
  }

  String _cacheKey(DreamStream stream) {
    final episode = stream.episodeId.replaceAll(
      RegExp(r'[^a-zA-Z0-9._-]'),
      '_',
    );
    return 'r${stream.releaseId}_e${episode}_${stream.quality}';
  }
}

/// The rendition the single-file bundle is built from: the HLS stream closest
/// to 1080p.
///
/// Both the player's quality sheet and the cast sheet use it, so they always
/// offer the same file.
DreamStream? pickBundleStream(Iterable<DreamStream> streams) {
  DreamStream? best;
  for (final stream in streams) {
    if (stream.type != DreamStreamType.hls) continue;
    if (stream.url.isScheme('file')) continue;
    if (best == null) {
      best = stream;
      continue;
    }
    final distance = (stream.quality - 1080).abs();
    final bestDistance = (best.quality - 1080).abs();
    if (distance < bestDistance ||
        (distance == bestDistance && stream.quality > best.quality)) {
      best = stream;
    }
  }
  return best;
}

final class _PreparedBundle {
  const _PreparedBundle({
    required this.media,
    required this.baseUri,
    required this.extension,
    required this.audioGroup,
  });

  final _HlsMediaPlaylist media;
  final Uri baseUri;
  final String extension;
  final String? audioGroup;
}

final class _HlsVariant {
  const _HlsVariant({
    required this.url,
    required this.height,
    required this.audioGroup,
  });

  final String url;
  final int? height;
  final String? audioGroup;
}

final class _HlsMediaPlaylist {
  const _HlsMediaPlaylist({
    required this.initUri,
    required this.segments,
    required this.encrypted,
  });

  final String? initUri;
  final List<String> segments;
  final bool encrypted;

  bool get isEmpty => segments.isEmpty;
  int get segmentCount => segments.length;
}
