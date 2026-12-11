import 'package:dream_cast/core/ui/tv_focus_ring.dart';
import 'package:dream_cast/core/ui/tv_focus_scroll.dart';
import 'package:dream_cast/core/ui/tv_support.dart';
import 'package:dream_cast/features/player/data/hls_bundle_service.dart';
import 'package:dream_cast/features/player/data/player_providers.dart';
import 'package:dream_cast/features/player/data/stream_preference_providers.dart';
import 'package:dream_cast/features/player/domain/playback_request.dart';
import 'package:dream_cast/features/releases/domain/release.dart';
import 'package:dream_cast/features/releases/presentation/widgets/stale_cache_banner.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

class StreamSelectionSheet extends ConsumerStatefulWidget {
  const StreamSelectionSheet({
    required this.release,
    required this.episode,
    required this.streams,
    required this.episodeQueue,
    required this.isStale,
    super.key,
  });

  final DreamRelease release;
  final DreamEpisode episode;
  final List<DreamStream> streams;
  final List<DreamEpisode> episodeQueue;
  final bool isStale;

  @override
  ConsumerState<StreamSelectionSheet> createState() =>
      _StreamSelectionSheetState();
}

class _StreamSelectionSheetState extends ConsumerState<StreamSelectionSheet> {
  bool _rememberChoice = false;
  final _rowNodes = <int, FocusNode>{};

  @override
  void dispose() {
    for (final node in _rowNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  /// The stream the single-file row builds: the HLS rendition closest to 1080p.
  /// It is offered right here, so the viewer does not have to start a stream
  /// first and look for the option in the player.
  DreamStream? _bundleCandidate() => pickBundleStream(widget.streams);

  /// Focus index of the first network stream: the single-file row takes 0.
  int get _bundleOffset => _bundleCandidate() != null ? 1 : 0;

  FocusNode _nodeOf(int index) => _rowNodes.putIfAbsent(
    index,
    () => FocusNode(debugLabel: 'stream-row-$index'),
  );

  /// Entering a scrollable with the D-pad is a dead end: the scrollable owns a
  /// focus node whose rectangle covers every row, so the directional search
  /// stops there. On a TV the rows are therefore chained manually.
  KeyEventResult _handleVerticalKey(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final down = key == LogicalKeyboardKey.arrowDown;
    final up = key == LogicalKeyboardKey.arrowUp;
    if (!down && !up) return KeyEventResult.ignored;

    final rowCount = widget.streams.length + _bundleOffset;
    if (rowCount == 0) return KeyEventResult.ignored;

    final primary = FocusManager.instance.primaryFocus;
    int? current;
    for (final entry in _rowNodes.entries) {
      if (entry.value == primary) {
        current = entry.key;
        break;
      }
    }

    if (current == null) {
      if (!down) return KeyEventResult.ignored;
      final node = _nodeOf(0);
      node.requestFocus();
      revealFocusedRow(node);
      return KeyEventResult.handled;
    }

    final next = current + (down ? 1 : -1);
    if (next < 0) return KeyEventResult.ignored;
    if (next >= rowCount) return KeyEventResult.handled;
    final node = _nodeOf(next);
    node.requestFocus();
    revealFocusedRow(node, movingForward: down);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final preference = ref.watch(preferredStreamTechnologyProvider);
    final streams = sortStreamsByPreference(widget.streams, preference);
    final bundle = _bundleCandidate();
    final theme = Theme.of(context);
    final isTv = isTenFootUi(context);

    final children = <Widget>[
      Text(
        widget.episode.title,
        style: theme.textTheme.titleLarge?.copyWith(
          fontWeight: FontWeight.w700,
        ),
      ),
      const SizedBox(height: 8),
      if (widget.isStale) const StaleCacheBanner(),
      TvFocusOutline(
        borderRadius: BorderRadius.circular(18),
        child: Material(
          color: theme.colorScheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(16),
          clipBehavior: Clip.antiAlias,
          child: CheckboxListTile(
            value: _rememberChoice,
            onChanged: (value) {
              setState(() => _rememberChoice = value ?? false);
              if (value == true) _showRememberNotice(context);
            },
            secondary: const Icon(Icons.check_circle_outline),
            title: const Text('Запомнить выбор по умолчанию'),
            subtitle: Text(
              preference == PreferredStreamTechnology.none
                  ? 'Технология будет сохранена после выбора потока.'
                  : 'Сейчас по умолчанию: ${preference.label}',
            ),
            controlAffinity: ListTileControlAffinity.leading,
          ),
        ),
      ),
      const SizedBox(height: 8),
      if (bundle != null)
        TvFocusOutline(
          borderRadius: BorderRadius.circular(18),
          child: ListTile(
            focusNode: isTv ? _nodeOf(0) : null,
            // On a TV the remote lands on the single-file option: it is the
            // top row, so it is on screen without scrolling.
            autofocus: isTv,
            onFocusChange: isTv
                ? (focused) {
                    if (focused) revealFocusedRow(_nodeOf(0));
                  }
                : null,
            leading: const Icon(Icons.download_for_offline_outlined),
            title: Text('${bundle.quality}p • одним файлом'),
            subtitle: const Text(
              'Склеить серию в один MP4 и смотреть без буферизации',
            ),
            onTap: () => _openBundle(bundle),
          ),
        ),
      for (var index = 0; index < streams.length; index++)
        TvFocusOutline(
          borderRadius: BorderRadius.circular(18),
          child: ListTile(
            focusNode: isTv ? _nodeOf(index + _bundleOffset) : null,
            onFocusChange: isTv
                ? (focused) {
                    if (focused) {
                      revealFocusedRow(_nodeOf(index + _bundleOffset));
                    }
                  }
                : null,
            leading: Icon(
              technologyFromStreamType(streams[index].type) == preference
                  ? Icons.verified_outlined
                  : Icons.play_circle_outline,
            ),
            title: Text(
              '${_streamTypeLabel(streams[index].type)} • '
              '${streams[index].quality}p',
            ),
            subtitle: Text(
              streams[index].url.host,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            onTap: () => _openStream(context, ref, streams[index]),
          ),
        ),
    ];

    final content = isTv
        ? SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
          )
        : ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
            children: children,
          );

    return SafeArea(
      child: isTv
          ? Focus(
              canRequestFocus: false,
              onKeyEvent: (node, event) => _handleVerticalKey(event),
              child: content,
            )
          : content,
    );
  }

  /// Plays the episode as one glued file: the player downloads the rendition,
  /// shows the progress and starts the local MP4 when it is ready.
  Future<void> _openBundle(DreamStream stream) async {
    if (_rememberChoice) {
      await ref
          .read(preferredStreamTechnologyProvider.notifier)
          .setTechnology(technologyFromStreamType(stream.type));
    }
    if (!mounted) return;
    Navigator.pop(context);
    await context.push(
      '/watch',
      extra: PlaybackRequest(
        release: widget.release,
        episode: widget.episode,
        streams: widget.streams,
        initialStream: stream,
        episodeQueue: widget.episodeQueue,
        playAsBundle: true,
      ),
    );
    if (!mounted) return;
    invalidatePlaybackProgressForEpisodes(
      ref,
      release: widget.release,
      episodes: {widget.episode, ...widget.episodeQueue},
    );
  }

  Future<void> _openStream(
    BuildContext context,
    WidgetRef ref,
    DreamStream stream,
  ) async {
    if (_rememberChoice) {
      final technology = technologyFromStreamType(stream.type);
      if (technology != PreferredStreamTechnology.none) {
        await ref
            .read(preferredStreamTechnologyProvider.notifier)
            .setTechnology(technology);
      }
    }
    if (!context.mounted) return;
    Navigator.pop(context);
    await context.push(
      '/watch',
      extra: PlaybackRequest(
        release: widget.release,
        episode: widget.episode,
        streams: widget.streams,
        initialStream: stream,
        episodeQueue: widget.episodeQueue,
      ),
    );
    if (!mounted) return;
    invalidatePlaybackProgressForEpisodes(
      ref,
      release: widget.release,
      episodes: {widget.episode, ...widget.episodeQueue},
    );
  }

  void _showRememberNotice(BuildContext context) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Row(
          children: const [
            Icon(Icons.tune, color: Colors.white),
            SizedBox(width: 12),
            Expanded(
              child: Text(
                'Изменить технологию потока передачи видео можно будет в настройках.',
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _streamTypeLabel(DreamStreamType type) {
    return switch (type) {
      DreamStreamType.hls => 'HLS',
      DreamStreamType.dash => 'DASH',
      DreamStreamType.mp4 => 'MP4',
      DreamStreamType.webm => 'WebM',
      DreamStreamType.audio => 'Аудио',
      DreamStreamType.unknown => 'Поток',
    };
  }
}
