import 'package:dream_cast/app/bootstrap/dream_cast_app.dart';
import 'package:dream_cast/core/ui/tv_support.dart';
import 'package:dream_cast/features/player/presentation/stream_selection_sheet.dart';
import 'package:dream_cast/features/releases/domain/release.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _release = DreamRelease(
  id: 42,
  title: 'Детектив уже мёртв',
  originalTitle: 'Detective is Already Dead',
  url: 'https://dreamerscast.com/releases/42',
  posterUrl: 'https://cache.dreamerscast.com/posters/42.webp',
  wallUrl: 'https://cache.dreamerscast.com/walls/42.webp',
  description: 'Описание тестового релиза.',
  currentEpisodes: 12,
  type: 'ТВ',
  year: 2026,
  status: 'Выходит',
);

const _episode = DreamEpisode(
  id: 'ep-1',
  releaseId: 42,
  ordinal: 1,
  title: 'Серия 1',
  file: 'https://dreamerscast.com/releases/42/episodes/1',
);

DreamStream _stream({
  required String id,
  required DreamStreamType type,
  required int quality,
}) {
  return DreamStream(
    id: id,
    releaseId: 42,
    episodeId: 'ep-1',
    url: Uri.parse('https://cdn$id.example.com/$id/index.m3u8'),
    type: type,
    quality: quality,
  );
}

void main() {
  late SharedPreferences preferences;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferences = await SharedPreferences.getInstance();
  });

  Future<void> pumpSheet(
    WidgetTester tester,
    List<DreamStream> streams, {
    bool television = true,
  }) async {
    final sheet = StreamSelectionSheet(
      release: _release,
      episode: _episode,
      streams: streams,
      episodeQueue: const [],
      isStale: false,
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPreferencesProvider.overrideWithValue(preferences)],
        child: MaterialApp(
          home: TvModeScope(
            isTelevision: television,
            child: Scaffold(body: sheet),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('offers the single-file episode above the streams', (
    tester,
  ) async {
    await pumpSheet(tester, [
      _stream(id: 'a', type: DreamStreamType.hls, quality: 1080),
      _stream(id: 'b', type: DreamStreamType.dash, quality: 1080),
      _stream(id: 'c', type: DreamStreamType.hls, quality: 720),
    ]);

    final bundle = find.text('1080p • одним файлом');
    expect(bundle, findsOneWidget);

    // It is the first row of the list, so the remote sees it without scrolling.
    final bundleTop = tester.getTopLeft(bundle).dy;
    for (final title in ['HLS • 1080p', 'DASH • 1080p', 'HLS • 720p']) {
      expect(find.text(title), findsOneWidget);
      expect(tester.getTopLeft(find.text(title)).dy, greaterThan(bundleTop));
    }
  });

  testWidgets('a remote lands on the single-file row', (tester) async {
    await pumpSheet(tester, [
      _stream(id: 'a', type: DreamStreamType.hls, quality: 1080),
      _stream(id: 'b', type: DreamStreamType.hls, quality: 720),
    ]);

    final primary = FocusManager.instance.primaryFocus;
    expect(primary?.debugLabel, 'stream-row-0');
  });

  testWidgets('a rendition without HLS gets no single-file row', (
    tester,
  ) async {
    await pumpSheet(tester, [
      _stream(id: 'a', type: DreamStreamType.dash, quality: 1080),
      _stream(id: 'b', type: DreamStreamType.mp4, quality: 720),
    ]);

    expect(find.textContaining('одним файлом'), findsNothing);
  });

  testWidgets('a phone is not forced onto the single-file row', (tester) async {
    await pumpSheet(tester, [
      _stream(id: 'a', type: DreamStreamType.hls, quality: 1080),
      _stream(id: 'b', type: DreamStreamType.hls, quality: 720),
    ], television: false);

    expect(find.text('1080p • одним файлом'), findsOneWidget);
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      isNot('stream-row-0'),
    );
  });
}
