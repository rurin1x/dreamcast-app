import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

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

  /// Bumped whenever the layout of a glued file changes: a cached file of an
  /// older layout lacks the seek index and must be rebuilt.
  static const _bundleVersion = 2;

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

    var bytes = 0;
    var downloaded = 0;
    var partIndex = 0;
    File? initFile;

    try {
      if (media.initUri != null) {
        initFile = File(
          p.join(partsDir.path, 'init${p.extension(media.initUri!)}'),
        );
        await _downloadToFile(
          baseUri.resolve(media.initUri!),
          initFile,
          headers,
          cancelToken,
        );
        bytes += await initFile.length();
      }

      // The whole rendition is downloaded first: a seekable file needs an
      // index of every fragment, and the fragment sizes are only known once
      // every one of them is on disk.
      final fragments = <File>[];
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
          fragments.add(file);
          bytes += await file.length();
          downloaded++;
          onProgress?.call(
            HlsBundleProgress(
              segment: downloaded,
              segmentCount: media.segmentCount,
              bytes: bytes,
            ),
          );
        }
      }

      final index = initFile == null
          ? null
          : await _buildBundleIndex(
              init: await initFile.readAsBytes(),
              fragments: fragments,
              segmentDurations: media.durations,
            );

      final sink = part.openWrite();
      try {
        if (initFile != null) {
          await sink.addStream(initFile.openRead());
        }
        if (index != null) {
          sink.add(index.sidx);
        }
        for (var i = 0; i < fragments.length; i++) {
          final skip = index?.layouts[i].skip ?? 0;
          await sink.addStream(fragments[i].openRead(skip));
        }
      } finally {
        try {
          await sink.close();
        } catch (_) {
          // A failed write is reported by the outer catch.
        }
      }

      if (await target.exists()) {
        await target.delete();
      }
      await part.rename(target.path);
      logDreamCastDiagnostic(
        'Bundle: ready "${target.path}", bytes=${await target.length()}, '
        'indexed=${index != null}',
      );
      return target;
    } catch (error) {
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

  /// Builds the segment index of a fragmented MP4 bundle.
  ///
  /// A HLS rendition has no index at all: the playlist knows the duration of
  /// every part. Gluing the parts produces a valid MP4, but players such as
  /// ExoPlayer then treat it as unseekable. A single `sidx` box listing every
  /// fragment — the same layout ffmpeg writes with `+global_sidx` — makes the
  /// seek bar work without touching a single frame.
  ///
  /// Returns `null` when the rendition is not fragmented MP4 (for example
  /// MPEG-TS segments): such a bundle is glued exactly as before.
  Future<_BundleIndex?> _buildBundleIndex({
    required Uint8List init,
    required List<File> fragments,
    required List<double> segmentDurations,
  }) async {
    try {
      final track = _parseVideoTrack(init);
      if (track == null) return null;

      final layouts = <_FragmentLayout>[];
      for (final fragment in fragments) {
        final layout = await _inspectFragment(fragment, track.trackId);
        if (layout == null) return null;
        layouts.add(layout);
      }
      if (layouts.isEmpty) return null;

      final durations = <int>[];
      for (var index = 0; index < layouts.length; index++) {
        final start = layouts[index].startTime;
        final next = index + 1 < layouts.length
            ? layouts[index + 1].startTime
            : null;
        if (start != null && next != null && next > start) {
          durations.add(next - start);
        } else if (index < segmentDurations.length &&
            segmentDurations[index] > 0) {
          durations.add((segmentDurations[index] * track.timescale).round());
        } else {
          durations.add(durations.isEmpty ? track.timescale : durations.last);
        }
      }

      return _BundleIndex(
        layouts: layouts,
        sidx: _buildSidx(
          trackId: track.trackId,
          timescale: track.timescale,
          sizes: [for (final layout in layouts) layout.length],
          durations: durations,
        ),
      );
    } on Object catch (error) {
      logDreamCastDiagnostic('Bundle: fragmented index skipped, error=$error');
      return null;
    }
  }

  /// Locates the `moof` box of one part and reads the decode time of the video
  /// track from it. Everything before `moof` (`styp`, a per-part `sidx`) is
  /// dropped: the bundle gets one global index instead.
  Future<_FragmentLayout?> _inspectFragment(File file, int videoTrackId) async {
    final length = await file.length();
    final raf = await file.open();
    try {
      var offset = 0;
      while (offset + 8 <= length) {
        await raf.setPosition(offset);
        final header = await raf.read(16);
        if (header.length < 8) return null;
        final view = ByteData.sublistView(header);
        var size = view.getUint32(0);
        final type = String.fromCharCodes(header, 4, 8);
        var headerSize = 8;
        if (size == 1) {
          if (header.length < 16) return null;
          size = (view.getUint32(8) << 32) | view.getUint32(12);
          headerSize = 16;
        } else if (size == 0) {
          size = length - offset;
        }
        if (size < headerSize || offset + size > length) return null;

        if (type == 'moof') {
          await raf.setPosition(offset);
          final moof = await raf.read(size);
          return _FragmentLayout(
            skip: offset,
            length: length - offset,
            startTime: _videoDecodeTime(moof, videoTrackId),
          );
        }
        offset += size;
      }
      return null;
    } finally {
      await raf.close();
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
    final durations = <double>[];
    String? initUri;
    var encrypted = false;
    var pendingDuration = 0.0;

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
        } else if (line.startsWith('#EXTINF:')) {
          final value = line.substring(8).split(',').first.trim();
          pendingDuration = double.tryParse(value) ?? 0;
        }
        continue;
      }
      segments.add(line);
      durations.add(pendingDuration);
      pendingDuration = 0;
    }

    return _HlsMediaPlaylist(
      initUri: initUri,
      segments: segments,
      durations: durations,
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
    return 'r${stream.releaseId}_e${episode}_${stream.quality}_v$_bundleVersion';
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
    required this.durations,
    required this.encrypted,
  });

  final String? initUri;
  final List<String> segments;

  /// `#EXTINF` of every segment, in seconds. Used as a fallback when the
  /// fragment itself does not expose its decode time.
  final List<double> durations;
  final bool encrypted;

  bool get isEmpty => segments.isEmpty;
  int get segmentCount => segments.length;
}

/// One box of an ISO base media file.
final class _Box {
  const _Box({
    required this.type,
    required this.start,
    required this.headerSize,
    required this.size,
  });

  final String type;
  final int start;
  final int headerSize;
  final int size;

  int get payloadStart => start + headerSize;
  int get end => start + size;
}

/// Video track of a fragmented MP4 init segment.
final class _Fmp4VideoTrack {
  const _Fmp4VideoTrack({required this.trackId, required this.timescale});

  final int trackId;
  final int timescale;
}

/// Byte span of one media part inside the glued file.
final class _FragmentLayout {
  const _FragmentLayout({
    required this.skip,
    required this.length,
    this.startTime,
  });

  /// Bytes before `moof` that are not part of the bundle.
  final int skip;

  /// Bytes from `moof` to the end of the part.
  final int length;

  /// `tfdt` of the video track, in the track timescale.
  final int? startTime;
}

/// Segment index waiting to be written between `moov` and the fragments.
final class _BundleIndex {
  const _BundleIndex({required this.layouts, required this.sidx});

  final List<_FragmentLayout> layouts;
  final Uint8List sidx;
}

List<_Box> _readBoxes(Uint8List data, [int start = 0, int? end]) {
  final limit = end ?? data.length;
  final boxes = <_Box>[];
  var offset = start;
  while (offset + 8 <= limit) {
    final view = ByteData.sublistView(data, offset, limit);
    var size = view.getUint32(0);
    final type = String.fromCharCodes(data, offset + 4, offset + 8);
    var headerSize = 8;
    if (size == 1) {
      if (offset + 16 > limit) break;
      size = (view.getUint32(8) << 32) | view.getUint32(12);
      headerSize = 16;
    } else if (size == 0) {
      size = limit - offset;
    }
    if (size < headerSize || offset + size > limit) break;
    boxes.add(
      _Box(type: type, start: offset, headerSize: headerSize, size: size),
    );
    offset += size;
  }
  return boxes;
}

_Box? _firstBox(Uint8List data, String type, [int start = 0, int? end]) {
  for (final box in _readBoxes(data, start, end)) {
    if (box.type == type) return box;
  }
  return null;
}

/// Reads the video track id and timescale from an init segment.
///
/// Returns `null` for anything that is not a fragmented MP4: MPEG-TS or a
/// plain MP4 cannot be indexed this way.
_Fmp4VideoTrack? _parseVideoTrack(Uint8List data) {
  final moov = _firstBox(data, 'moov');
  if (moov == null) return null;

  final moovBoxes = _readBoxes(data, moov.payloadStart, moov.end);
  if (!moovBoxes.any((box) => box.type == 'mvex')) return null;

  for (final trak in moovBoxes) {
    if (trak.type != 'trak') continue;
    final tkhd = _firstBox(data, 'tkhd', trak.payloadStart, trak.end);
    final mdia = _firstBox(data, 'mdia', trak.payloadStart, trak.end);
    if (tkhd == null || mdia == null) continue;
    final hdlr = _firstBox(data, 'hdlr', mdia.payloadStart, mdia.end);
    final mdhd = _firstBox(data, 'mdhd', mdia.payloadStart, mdia.end);
    if (hdlr == null || mdhd == null) continue;

    final hdlrView = ByteData.sublistView(data, hdlr.payloadStart, hdlr.end);
    if (hdlrView.lengthInBytes < 12) continue;
    final handler = String.fromCharCodes(
      data,
      hdlr.payloadStart + 8,
      hdlr.payloadStart + 12,
    );
    if (handler != 'vide') continue;

    final tkhdView = ByteData.sublistView(data, tkhd.payloadStart, tkhd.end);
    final int trackId;
    if (tkhdView.getUint8(0) == 1) {
      if (tkhdView.lengthInBytes < 24) continue;
      trackId = tkhdView.getUint32(20);
    } else {
      if (tkhdView.lengthInBytes < 16) continue;
      trackId = tkhdView.getUint32(12);
    }

    final mdhdView = ByteData.sublistView(data, mdhd.payloadStart, mdhd.end);
    final int timescale;
    if (mdhdView.getUint8(0) == 1) {
      if (mdhdView.lengthInBytes < 24) continue;
      timescale = mdhdView.getUint32(20);
    } else {
      if (mdhdView.lengthInBytes < 16) continue;
      timescale = mdhdView.getUint32(12);
    }
    if (timescale <= 0) continue;
    return _Fmp4VideoTrack(trackId: trackId, timescale: timescale);
  }
  return null;
}

int? _videoDecodeTime(Uint8List moof, int trackId) {
  final moofBox = _firstBox(moof, 'moof');
  if (moofBox == null) return null;
  for (final traf in _readBoxes(moof, moofBox.payloadStart, moofBox.end)) {
    if (traf.type != 'traf') continue;
    int? currentTrackId;
    int? decodeTime;
    for (final child in _readBoxes(moof, traf.payloadStart, traf.end)) {
      final view = ByteData.sublistView(moof, child.payloadStart, child.end);
      if (child.type == 'tfhd') {
        if (view.lengthInBytes >= 8) currentTrackId = view.getUint32(4);
      } else if (child.type == 'tfdt') {
        if (view.lengthInBytes < 8) continue;
        if (view.getUint8(0) == 1 && view.lengthInBytes >= 12) {
          decodeTime = (view.getUint32(4) << 32) | view.getUint32(8);
        } else {
          decodeTime = view.getUint32(4);
        }
      }
    }
    if (currentTrackId == trackId && decodeTime != null) return decodeTime;
  }
  return null;
}

/// Serialises a version 0 `sidx` box with one reference per fragment.
Uint8List _buildSidx({
  required int trackId,
  required int timescale,
  required List<int> sizes,
  required List<int> durations,
}) {
  final count = sizes.length;
  final bytes = ByteData(32 + 12 * count);
  var offset = 0;

  void uint32(int value) {
    bytes.setUint32(offset, value);
    offset += 4;
  }

  uint32(bytes.lengthInBytes);
  for (final codeUnit in 'sidx'.codeUnits) {
    bytes.setUint8(offset, codeUnit);
    offset += 1;
  }
  uint32(0); // version + flags
  uint32(trackId);
  uint32(timescale);
  uint32(0); // earliest presentation time
  uint32(0); // first offset
  bytes.setUint16(offset, 0);
  offset += 2;
  bytes.setUint16(offset, count);
  offset += 2;

  for (var index = 0; index < count; index++) {
    // reference_type = 0 (media), 31-bit size.
    uint32(sizes[index] & 0x7fffffff);
    uint32(durations[index]);
    // start_with_SAP = 1, SAP type 1, delta 0.
    uint32(0x90000000);
  }
  return bytes.buffer.asUint8List();
}
