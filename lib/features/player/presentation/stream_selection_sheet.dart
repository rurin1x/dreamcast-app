import 'package:dream_cast/core/ui/tv_focus_ring.dart';
import 'package:dream_cast/core/ui/tv_focus_scroll.dart';
import 'package:dream_cast/core/ui/tv_support.dart';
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
  final _streamNodes = <String, FocusNode>{};

  @override
  void dispose() {
    for (final node in _streamNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  String _keyOf(DreamStream stream, int index) => '$index|${stream.url}';

  FocusNode _nodeOf(DreamStream stream, int index) => _streamNodes.putIfAbsent(
    _keyOf(stream, index),
    () => FocusNode(debugLabel: 'stream-${stream.type.name}-${stream.quality}'),
  );

  /// Entering a scrollable with the D-pad is a dead end: the scrollable owns a
  /// focus node whose rectangle covers every row, so the directional search
  /// stops there. On a TV the rows are therefore chained manually.
  KeyEventResult _handleVerticalKey(List<DreamStream> streams, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final down = key == LogicalKeyboardKey.arrowDown;
    final up = key == LogicalKeyboardKey.arrowUp;
    if ((!down && !up) || streams.isEmpty) return KeyEventResult.ignored;

    final primary = FocusManager.instance.primaryFocus;
    int? current;
    for (var index = 0; index < streams.length; index++) {
      if (_streamNodes[_keyOf(streams[index], index)] == primary) {
        current = index;
        break;
      }
    }

    if (current == null) {
      if (!down) return KeyEventResult.ignored;
      final node = _nodeOf(streams.first, 0);
      node.requestFocus();
      revealFocusedRow(node);
      return KeyEventResult.handled;
    }

    final next = current + (down ? 1 : -1);
    if (next < 0) return KeyEventResult.ignored;
    if (next >= streams.length) return KeyEventResult.handled;
    final node = _nodeOf(streams[next], next);
    node.requestFocus();
    revealFocusedRow(node, movingForward: down);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final preference = ref.watch(preferredStreamTechnologyProvider);
    final streams = sortStreamsByPreference(widget.streams, preference);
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
      for (var index = 0; index < streams.length; index++)
        TvFocusOutline(
          borderRadius: BorderRadius.circular(18),
          child: ListTile(
            focusNode: isTv ? _nodeOf(streams[index], index) : null,
            // On a TV the remote should land on the first stream right away,
            // so `OK` starts playback instead of toggling the checkbox.
            autofocus: isTv && index == 0,
            onFocusChange: isTv
                ? (focused) {
                    if (focused) {
                      revealFocusedRow(_nodeOf(streams[index], index));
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
              onKeyEvent: (node, event) => _handleVerticalKey(streams, event),
              child: content,
            )
          : content,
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
