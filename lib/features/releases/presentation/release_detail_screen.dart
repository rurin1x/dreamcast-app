import 'package:dream_cast/app/widgets/app_error_view.dart';
import 'package:dream_cast/core/database/app_database.dart';
import 'package:dream_cast/core/ui/tv_focus_ring.dart';
import 'package:dream_cast/core/ui/tv_segmented_button.dart';
import 'package:dream_cast/core/ui/tv_support.dart';
import 'package:dream_cast/features/downloads/data/download_providers.dart';
import 'package:dream_cast/features/downloads/data/download_service.dart';
import 'package:dream_cast/features/library/data/release_bookmark_providers.dart';
import 'package:dream_cast/features/notifications/data/episode_notification_providers.dart';
import 'package:dream_cast/features/player/data/player_providers.dart';
import 'package:dream_cast/features/player/domain/playback_request.dart';
import 'package:dream_cast/features/releases/domain/release.dart';
import 'package:dream_cast/features/releases/presentation/episode_list_screen.dart';
import 'package:dream_cast/features/releases/presentation/release_title_formatter.dart';
import 'package:dream_cast/features/releases/presentation/release_list_providers.dart';
import 'package:dream_cast/features/releases/presentation/widgets/metadata_chip.dart';
import 'package:dream_cast/features/releases/presentation/widgets/release_poster.dart';
import 'package:dream_cast/features/releases/presentation/widgets/stale_cache_banner.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Padding around the scrollable detail body. Shared with the poster sizing so
/// both stay in sync.
const _detailBodyPadding = EdgeInsets.fromLTRB(16, 16, 16, 8);

/// Poster next to the title: twice the old 108dp on wide (TV and landscape)
/// screens, still compact on phones held upright.
///
/// On a TV and in any landscape window the poster is sized from the height that
/// is actually left between the app bar and the bottom edge of the window, so
/// the whole artwork fits without scrolling the page.
double _detailPosterWidth(BuildContext context) {
  final media = MediaQuery.of(context);
  if (usesWideDetailLayout(context)) {
    final available =
        media.size.height -
        media.padding.top -
        media.padding.bottom -
        kToolbarHeight -
        _detailBodyPadding.vertical;
    // Fill the free height, but never eat more than 45% of the window width so
    // the text column keeps a comfortable measure.
    final maxWidth = media.size.width * 0.45;
    return (available / 1.5).clamp(140.0, maxWidth < 140.0 ? 140.0 : maxWidth);
  }
  return (media.size.width * 0.30).clamp(108.0, 216.0);
}

class ReleaseDetailScreen extends ConsumerStatefulWidget {
  const ReleaseDetailScreen({required this.release, super.key});

  final DreamRelease release;

  @override
  ConsumerState<ReleaseDetailScreen> createState() =>
      _ReleaseDetailScreenState();
}

class _ReleaseDetailScreenState extends ConsumerState<ReleaseDetailScreen> {
  bool _descriptionExpanded = false;

  @override
  Widget build(BuildContext context) {
    final detailState = ref.watch(releaseDetailProvider(widget.release));
    final isTv = isTenFootUi(context);
    final wide = usesWideDetailLayout(context);

    return Scaffold(
      // A floating button can not be reached with a D-pad once the focus has
      // left it, so on a TV the same action lives inside the scrollable body.
      // Landscape windows follow the TV arrangement and put the play button
      // into the body row as well.
      floatingActionButton: wide
          ? null
          : detailState.maybeWhen(
              data: (data) => FloatingActionButton.extended(
                onPressed: () => _showEpisodeList(context, data.value),
                icon: const Icon(Icons.play_arrow),
                label: const Text('Смотреть'),
              ),
              orElse: () => null,
            ),
      body: detailState.when(
        loading: () => _DetailSkeleton(release: widget.release),
        error: (error, stackTrace) => CustomScrollView(
          slivers: [
            _HeaderSliver(release: widget.release),
            SliverFillRemaining(
              child: AppErrorView(
                error: error,
                onRetry: () =>
                    ref.invalidate(releaseDetailProvider(widget.release)),
              ),
            ),
          ],
        ),
        data: (data) {
          final detail = data.value;
          return CustomScrollView(
            slivers: [
              _HeaderSliver(release: widget.release, detail: detail),
              if (data.isStale)
                const SliverToBoxAdapter(child: StaleCacheBanner()),
              SliverToBoxAdapter(
                child: _DetailBody(
                  release: widget.release,
                  detail: detail,
                  expanded: _descriptionExpanded,
                  isTv: isTv,
                  onWatch: wide
                      ? () => _showEpisodeList(context, detail)
                      : null,
                  onToggleDescription: () {
                    setState(
                      () => _descriptionExpanded = !_descriptionExpanded,
                    );
                  },
                ),
              ),
              SliverToBoxAdapter(child: SizedBox(height: wide ? 8 : 104)),
            ],
          );
        },
      ),
    );
  }

  void _showEpisodeList(BuildContext context, DreamReleaseDetail detail) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => _EpisodeListSheet(detail: detail),
    );
  }
}

class _HeaderSliver extends StatelessWidget {
  const _HeaderSliver({required this.release, this.detail});

  final DreamRelease release;
  final DreamReleaseDetail? detail;

  @override
  Widget build(BuildContext context) {
    return SliverAppBar(
      pinned: true,
      title: Text(
        detail == null
            ? displayReleaseTitle(release)
            : displayDetailTitle(detail!),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}

class _DetailBody extends StatelessWidget {
  const _DetailBody({
    required this.release,
    required this.detail,
    required this.expanded,
    required this.onToggleDescription,
    required this.isTv,
    this.onWatch,
  });

  final DreamRelease release;
  final DreamReleaseDetail detail;
  final bool expanded;
  final VoidCallback onToggleDescription;

  /// True only on a ten-foot UI: the icon-only bookmark picker and the
  /// autofocused play button are TV affordances.
  final bool isTv;

  /// Set where the play action sits inside the scrollable body instead of a
  /// floating button: on a TV and on a wide touch screen.
  final VoidCallback? onWatch;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final description = detail.description ?? release.description;
    final watchAction = onWatch;
    final wide = usesWideDetailLayout(context);

    final poster = SizedBox(
      width: _detailPosterWidth(context),
      child: ReleasePoster(
        imageUrl: detail.thumbnailUrl ?? release.posterUrl,
        borderRadius: 14,
      ),
    );

    final meta = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          displayDetailTitle(detail),
          style: theme.textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.w800,
            height: 1.1,
          ),
        ),
        if (release.originalTitle.isNotEmpty &&
            release.originalTitle != displayDetailTitle(detail)) ...[
          const SizedBox(height: 4),
          Text(
            release.originalTitle,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
        const SizedBox(height: 10),
        Wrap(
          spacing: 7,
          runSpacing: 7,
          children: [
            if (release.currentEpisodes != null)
              MetadataChip(
                icon: Icons.video_library_outlined,
                label: '${release.currentEpisodes} серий',
              ),
            if (release.rating != null)
              MetadataChip(icon: Icons.star_outline, label: release.rating!),
            if (release.year != null)
              MetadataChip(
                icon: Icons.calendar_today_outlined,
                label: '${release.year}',
              ),
            if (release.type != null)
              MetadataChip(icon: Icons.movie_outlined, label: release.type!),
          ],
        ),
      ],
    );

    final playButton = FilledButton.icon(
      autofocus: isTv,
      onPressed: watchAction,
      icon: const Icon(Icons.play_arrow),
      label: const Text('Смотреть'),
      style: FilledButton.styleFrom(
        minimumSize: const Size(64, 56),
        textStyle: theme.textTheme.titleMedium?.copyWith(
          fontWeight: FontWeight.w700,
        ),
      ),
    );

    // The wide arrangement keeps the TV row of buttons under the title. A
    // [Wrap] instead of a [Row] is only a safety net: on a narrow unfoldable
    // column the bell drops to the next line rather than overflowing.
    final actions = wide
        ? Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              if (watchAction != null) SizedBox(width: 260, child: playButton),
              _BookmarkStatusButton(release: release, compact: true),
              _EpisodeNotificationButton(release: release),
            ],
          )
        : Row(
            children: [
              Expanded(child: _BookmarkStatusButton(release: release)),
              const SizedBox(width: 10),
              _EpisodeNotificationButton(release: release),
            ],
          );

    final descriptionBlock = description?.trim().isNotEmpty == true
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: 18),
              Text(
                'Описание',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                description!,
                maxLines: expanded ? null : 8,
                overflow: expanded
                    ? TextOverflow.visible
                    : TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(height: 1.36),
              ),
              TextButton(
                onPressed: onToggleDescription,
                child: Text(expanded ? 'Свернуть' : 'Показать полностью'),
              ),
            ],
          )
        : null;

    return Padding(
      padding: _detailBodyPadding,
      // The TV and every landscape window share one arrangement: the poster
      // stays on the left, and the title, the metadata, the actions and the
      // description share the right column. That keeps the text at a readable
      // width and puts the description right under the buttons.
      child: wide
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                poster,
                const SizedBox(width: 20),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      meta,
                      const SizedBox(height: 14),
                      actions,
                      if (descriptionBlock != null) descriptionBlock,
                    ],
                  ),
                ),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    poster,
                    const SizedBox(width: 16),
                    Expanded(child: meta),
                  ],
                ),
                const SizedBox(height: 14),
                actions,
                if (descriptionBlock != null) descriptionBlock,
              ],
            ),
    );
  }
}

class _BookmarkStatusButton extends ConsumerWidget {
  const _BookmarkStatusButton({required this.release, this.compact = false});

  final DreamRelease release;

  /// Icon-only form, used wherever the button shares a row with the play button
  /// (the TV and any landscape window). A labelled button does not fit there.
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final releaseId = release.id;
    final status = ref.watch(releaseBookmarkProvider(releaseId));
    final controller = ref.read(releaseBookmarkProvider(releaseId).notifier);
    final label = status?.label ?? 'Добавить в закладки';

    final button = Material(
      color: theme.colorScheme.secondaryContainer,
      borderRadius: BorderRadius.circular(18),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: compact ? () => _showStatusSheet(context, status) : null,
        child: compact
            ? SizedBox(
                width: 56,
                height: 50,
                child: Icon(
                  status == null ? Icons.bookmark_add_outlined : Icons.bookmark,
                  color: theme.colorScheme.onSecondaryContainer,
                ),
              )
            : Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 13,
                ),
                child: Row(
                  children: [
                    Icon(
                      status == null
                          ? Icons.bookmark_add_outlined
                          : Icons.bookmark,
                      color: theme.colorScheme.onSecondaryContainer,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: theme.colorScheme.onSecondaryContainer,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Icon(
                      Icons.keyboard_arrow_down,
                      color: theme.colorScheme.onSecondaryContainer,
                    ),
                  ],
                ),
              ),
      ),
    );

    // A popup menu can not draw a focus outline around its entries and its
    // Material highlight is invisible from the sofa, so on a TV the choices are
    // shown in a sheet instead. The icon-only button on any wide screen uses
    // the same sheet, which is just as usable by touch.
    if (compact) {
      return TvFocusOutline(
        borderRadius: BorderRadius.circular(20),
        child: Tooltip(message: label, child: button),
      );
    }

    return TvFocusOutline(
      borderRadius: BorderRadius.circular(20),
      child: PopupMenuButton<Object>(
        tooltip: 'Закладки',
        position: PopupMenuPosition.under,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        onSelected: (value) {
          if (value == _BookmarkAction.remove) {
            controller.remove();
          } else if (value is ReleaseBookmarkStatus) {
            controller.setStatus(value, release: release);
          }
        },
        itemBuilder: (context) => [
          for (final value in ReleaseBookmarkStatus.values)
            PopupMenuItem<Object>(
              value: value,
              child: Row(
                children: [
                  Icon(
                    status == value ? Icons.check : Icons.bookmark_border,
                    size: 20,
                  ),
                  const SizedBox(width: 12),
                  Text(value.label),
                ],
              ),
            ),
          const PopupMenuDivider(),
          const PopupMenuItem<Object>(
            value: _BookmarkAction.remove,
            child: Row(
              children: [
                Icon(Icons.delete_outline, size: 20),
                SizedBox(width: 12),
                Text('Удалить'),
              ],
            ),
          ),
        ],
        child: button,
      ),
    );
  }

  void _showStatusSheet(BuildContext context, ReleaseBookmarkStatus? status) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      // Five entries do not fit into the default 9/16 sheet on a 540 dp tall
      // TV, so the sheet is allowed to grow to its natural height.
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHigh,
      builder: (context) =>
          _BookmarkStatusSheet(release: release, status: status),
    );
  }
}

/// Bookmark picker for the TV. The rows are chained by hand for the same reason
/// as in the quality and episode sheets: a scrollable would swallow the D-pad.
class _BookmarkStatusSheet extends ConsumerStatefulWidget {
  const _BookmarkStatusSheet({required this.release, required this.status});

  final DreamRelease release;
  final ReleaseBookmarkStatus? status;

  @override
  ConsumerState<_BookmarkStatusSheet> createState() =>
      _BookmarkStatusSheetState();
}

class _BookmarkStatusSheetState extends ConsumerState<_BookmarkStatusSheet> {
  /// `null` stands for the «Удалить» entry.
  final _choices = <ReleaseBookmarkStatus?>[
    ...ReleaseBookmarkStatus.values,
    null,
  ];
  final _nodes = <int, FocusNode>{};
  final _rowKeys = <int, GlobalKey>{};

  FocusNode _nodeOf(int index) =>
      _nodes.putIfAbsent(index, () => FocusNode(debugLabel: 'bookmark-$index'));

  GlobalKey _keyOf(int index) => _rowKeys.putIfAbsent(
    index,
    () => GlobalKey(debugLabel: 'bookmark-$index'),
  );

  @override
  void dispose() {
    for (final node in _nodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  KeyEventResult _handleKey(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final down = key == LogicalKeyboardKey.arrowDown;
    final up = key == LogicalKeyboardKey.arrowUp;
    if (!down && !up) return KeyEventResult.ignored;

    final primary = FocusManager.instance.primaryFocus;
    int? current;
    for (final entry in _nodes.entries) {
      if (entry.value == primary) {
        current = entry.key;
        break;
      }
    }
    if (current == null) return KeyEventResult.ignored;

    final next = current + (down ? 1 : -1);
    if (next < 0 || next >= _choices.length) {
      return KeyEventResult.handled;
    }
    _nodeOf(next).requestFocus();
    // The sheet can still be shorter than its content on a low-end TV: keep
    // the row that just got the focus on screen, otherwise the ring vanishes.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = _rowKeys[next]?.currentContext;
      if (context == null) return;
      Scrollable.ensureVisible(
        context,
        alignment: 0.5,
        duration: const Duration(milliseconds: 120),
      );
    });
    return KeyEventResult.handled;
  }

  void _select(ReleaseBookmarkStatus? value) {
    final controller = ref.read(
      releaseBookmarkProvider(widget.release.id).notifier,
    );
    if (value == null) {
      controller.remove();
    } else {
      controller.setStatus(value, release: widget.release);
    }
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final isTv = isTenFootUi(context);
    final rows = <Widget>[
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
        child: Text(
          'Закладки',
          style: Theme.of(
            context,
          ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
        ),
      ),
      for (var index = 0; index < _choices.length; index++)
        TvFocusOutline(
          key: _keyOf(index),
          borderRadius: BorderRadius.circular(18),
          child: ListTile(
            focusNode: isTv ? _nodeOf(index) : null,
            // The remote lands on the first entry, so `OK` is predictable.
            autofocus: isTv && index == 0,
            visualDensity: isTv ? VisualDensity.compact : null,
            leading: Icon(
              _choices[index] == null
                  ? Icons.delete_outline
                  : _choices[index] == widget.status
                  ? Icons.check
                  : Icons.bookmark_border,
            ),
            title: Text(_choices[index]?.label ?? 'Удалить'),
            onTap: () => _select(_choices[index]),
          ),
        ),
    ];

    final content = isTv
        ? SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: rows,
            ),
          )
        : ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.only(bottom: 16),
            children: rows,
          );

    return SafeArea(
      child: isTv
          ? Focus(
              canRequestFocus: false,
              onKeyEvent: (node, event) => _handleKey(event),
              child: content,
            )
          : content,
    );
  }
}

enum _BookmarkAction { remove }

class _EpisodeNotificationButton extends ConsumerWidget {
  const _EpisodeNotificationButton({required this.release});

  final DreamRelease release;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final enabled = ref.watch(
      episodeNotificationSubscriptionProvider(release.id),
    );

    return TvFocusOutline(
      borderRadius: BorderRadius.circular(20),
      child: Tooltip(
        message: enabled ? 'Уведомления включены' : 'Уведомлять о новых сериях',
        child: Material(
          color: enabled
              ? theme.colorScheme.primaryContainer
              : theme.colorScheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(18),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => _toggle(context, ref, enabled),
            child: SizedBox(
              width: 56,
              height: 50,
              child: Icon(
                enabled
                    ? Icons.notifications_active
                    : Icons.notifications_none_outlined,
                color: enabled
                    ? theme.colorScheme.onPrimaryContainer
                    : theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _toggle(
    BuildContext context,
    WidgetRef ref,
    bool enabled,
  ) async {
    final controller = ref.read(
      episodeNotificationSubscriptionProvider(release.id).notifier,
    );
    if (enabled) {
      await controller.disable();
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Уведомления о новых сериях выключены.')),
      );
      return;
    }

    final granted = await controller.enable(release);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          granted
              ? 'Уведомления о новых сериях включены.'
              : 'Разрешите уведомления в настройках Android.',
        ),
      ),
    );
  }
}

class _EpisodeListSheet extends ConsumerStatefulWidget {
  const _EpisodeListSheet({required this.detail});

  final DreamReleaseDetail detail;

  @override
  ConsumerState<_EpisodeListSheet> createState() => _EpisodeListSheetState();
}

class _EpisodeListSheetState extends ConsumerState<_EpisodeListSheet> {
  bool _ascending = true;
  final _rowNodes = <String, FocusNode>{};

  /// The D-pad can not walk into a [ListView] from above: the scrollable owns a
  /// focus node whose rectangle covers every row, so the directional search
  /// lands on it and then has nowhere to go. The rows are therefore connected
  /// manually, while the scrollable itself is never focused.
  KeyEventResult _handleVerticalKey(
    List<DreamEpisode> visible,
    KeyEvent event,
  ) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final down = key == LogicalKeyboardKey.arrowDown;
    final up = key == LogicalKeyboardKey.arrowUp;
    if ((!down && !up) || visible.isEmpty) return KeyEventResult.ignored;

    final primary = FocusManager.instance.primaryFocus;
    final ids = visible.map((episode) => episode.id).toList();
    String? current;
    for (final entry in _rowNodes.entries) {
      if (entry.value == primary) {
        current = entry.key;
        break;
      }
    }

    if (current == null) {
      if (!down) return KeyEventResult.ignored;
      _focusRow(ids.first);
      return KeyEventResult.handled;
    }

    final index = ids.indexOf(current);
    final next = index + (down ? 1 : -1);
    if (next < 0) return KeyEventResult.ignored;
    if (next >= ids.length) return KeyEventResult.handled;
    _focusRow(ids[next]);
    return KeyEventResult.handled;
  }

  void _focusRow(String episodeId) {
    final node = _rowNodes.putIfAbsent(
      episodeId,
      () => FocusNode(debugLabel: 'episode-row-$episodeId'),
    );
    node.requestFocus();
  }

  @override
  void dispose() {
    for (final node in _rowNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(releaseEpisodesProvider(widget.detail));
    final downloadsState = ref.watch(downloadedEpisodesStreamProvider);
    final theme = Theme.of(context);

    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.82,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Серии',
                      style: theme.textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  TvSegmentedButton<bool>(
                    showSelectedIcon: false,
                    segments: const [
                      TvSegment(
                        value: true,
                        tooltip: 'По возрастанию',
                        icon: Icons.arrow_downward,
                      ),
                      TvSegment(
                        value: false,
                        tooltip: 'По убыванию',
                        icon: Icons.arrow_upward,
                      ),
                    ],
                    selected: _ascending,
                    onSelectionChanged: (value) {
                      setState(() => _ascending = value);
                    },
                  ),
                  const SizedBox(width: 8),
                  state.maybeWhen(
                    data: (data) => IconButton.filledTonal(
                      tooltip: 'Скачать все',
                      onPressed: data.value.isEmpty
                          ? null
                          : () => _downloadAllEpisodes(context, data.value),
                      icon: const Icon(Icons.download_for_offline_outlined),
                    ),
                    orElse: () => const SizedBox.shrink(),
                  ),
                ],
              ),
            ),
            Expanded(
              child: state.when(
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (error, stackTrace) => AppErrorView(
                  error: error,
                  onRetry: () =>
                      ref.invalidate(releaseEpisodesProvider(widget.detail)),
                ),
                data: (data) {
                  final completedDownloads = downloadsState.value
                      ?.where(
                        (download) =>
                            download.releaseId == widget.detail.release.id &&
                            download.status == 'completed',
                      )
                      .map((download) => download.episodeId)
                      .toSet();
                  final offlineOnly =
                      data.isStale && completedDownloads != null;
                  final queue =
                      (offlineOnly
                              ? data.value.where(
                                  (episode) =>
                                      completedDownloads.contains(episode.id),
                                )
                              : data.value)
                          .toList()
                        ..sort((a, b) => a.ordinal.compareTo(b.ordinal));
                  final visible = _ascending ? queue : queue.reversed.toList();

                  return Column(
                    children: [
                      if (data.isStale) const StaleCacheBanner(),
                      Expanded(
                        child: visible.isEmpty && offlineOnly
                            ? const _OfflineEpisodesEmptyState()
                            : Focus(
                                canRequestFocus: false,
                                onKeyEvent: (node, event) =>
                                    _handleVerticalKey(visible, event),
                                child: ListView.separated(
                                  padding: const EdgeInsets.only(bottom: 12),
                                  itemCount: visible.length,
                                  separatorBuilder: (context, index) =>
                                      const Divider(height: 1, indent: 72),
                                  itemBuilder: (context, index) => _EpisodeRow(
                                    release: widget.detail.release,
                                    episode: visible[index],
                                    episodeQueue: queue,
                                    focusNode: isTenFootUi(context)
                                        ? _rowNodes.putIfAbsent(
                                            visible[index].id,
                                            () => FocusNode(
                                              debugLabel:
                                                  'episode-row-${visible[index].id}',
                                            ),
                                          )
                                        : null,
                                    autofocus:
                                        isTenFootUi(context) && index == 0,
                                  ),
                                ),
                              ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _downloadAllEpisodes(
    BuildContext context,
    List<DreamEpisode> episodes,
  ) async {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Добавляем ${episodes.length} серий в загрузки...'),
      ),
    );

    final requests = <DreamEpisodeDownloadRequest>[];
    for (final episode in episodes) {
      try {
        final streamsData = await ref.read(
          episodeStreamsProvider(episode).future,
        );
        final stream = pickDownloadStream(streamsData.value);
        if (stream == null) continue;
        requests.add(
          DreamEpisodeDownloadRequest(episode: episode, stream: stream),
        );
      } catch (_) {
        // Ошибка одной серии не должна останавливать всю очередь.
      }
    }

    if (requests.isEmpty) return;
    await ref
        .read(downloadServiceProvider)
        .startBatchDownload(release: widget.detail.release, requests: requests);
  }
}

class _OfflineEpisodesEmptyState extends StatelessWidget {
  const _OfflineEpisodesEmptyState();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.wifi_off_rounded,
              size: 48,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(height: 14),
            Text(
              'Нет скачанных серий',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Возможно у вас нет доступа к интернету. В офлайн-режиме здесь отображаются только скачанные серии.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                height: 1.35,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EpisodeRow extends ConsumerWidget {
  const _EpisodeRow({
    required this.release,
    required this.episode,
    required this.episodeQueue,
    this.focusNode,
    this.autofocus = false,
  });

  final DreamRelease release;
  final DreamEpisode episode;
  final List<DreamEpisode> episodeQueue;
  final FocusNode? focusNode;
  final bool autofocus;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final progress = ref.watch(
      episodeWatchEntryProvider((release: release, episode: episode)),
    );
    final downloadState = ref.watch(
      downloadedEpisodeStreamProvider((
        releaseId: release.id,
        episodeId: episode.id,
      )),
    );
    final download = downloadState.value;

    final row = ListTile(
      focusNode: focusNode,
      autofocus: autofocus,
      minVerticalPadding: 10,
      leading: _EpisodeNumberBadge(episode.ordinal),
      title: Text(episode.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 3),
        child: progress.when(
          loading: () => const Text('Проверяем прогресс...'),
          error: (error, stackTrace) => const Text('Прогресс не загружен'),
          data: (entry) => _EpisodeRowSubtitle(progress: _progressLabel(entry)),
        ),
      ),
      trailing: _EpisodeRowActions(
        download: download,
        onDownload: () => startEpisodeDownload(
          context: context,
          ref: ref,
          release: release,
          episode: episode,
        ),
        onCancelDownload: () => ref
            .read(downloadServiceProvider)
            .cancelDownload(release.id, episode.id),
        onDeleteDownload: () => confirmDeleteDownload(
          context: context,
          ref: ref,
          release: release,
          episode: episode,
        ),
        onPlay: () => playEpisode(
          context: context,
          ref: ref,
          release: release,
          episode: episode,
          episodeQueue: episodeQueue,
        ),
      ),
      onTap: () => playEpisode(
        context: context,
        ref: ref,
        release: release,
        episode: episode,
        episodeQueue: episodeQueue,
      ),
    );

    return focusNode == null
        ? row
        : TvFocusRing(
            focusNode: focusNode!,
            borderRadius: BorderRadius.circular(14),
            child: row,
          );
  }

  String _progressLabel(ContinueWatchingItem? entry) {
    if (entry == null) return 'Не просмотрено';
    if (entry.isWatched) return 'Просмотрено';
    return 'Остановились на ${formatEpisodeDuration(entry.position)}';
  }
}

class _EpisodeNumberBadge extends StatelessWidget {
  const _EpisodeNumberBadge(this.number);

  final int number;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return CircleAvatar(
      radius: 20,
      backgroundColor: theme.colorScheme.secondaryContainer,
      foregroundColor: theme.colorScheme.onSecondaryContainer,
      child: Text(
        '$number',
        style: theme.textTheme.labelLarge?.copyWith(
          color: theme.colorScheme.onSecondaryContainer,
          fontWeight: FontWeight.w800,
        ),
      ),
    );
  }
}

class _EpisodeRowSubtitle extends StatelessWidget {
  const _EpisodeRowSubtitle({required this.progress});

  final String progress;

  @override
  Widget build(BuildContext context) {
    return Text(progress, maxLines: 1, overflow: TextOverflow.ellipsis);
  }
}

class _EpisodeRowActions extends StatelessWidget {
  const _EpisodeRowActions({
    required this.download,
    required this.onDownload,
    required this.onCancelDownload,
    required this.onDeleteDownload,
    required this.onPlay,
  });

  final DownloadedEpisode? download;
  final VoidCallback onDownload;
  final VoidCallback onCancelDownload;
  final VoidCallback onDeleteDownload;
  final VoidCallback onPlay;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _EpisodeDownloadButton(
          download: download,
          onDownload: onDownload,
          onCancelDownload: onCancelDownload,
          onDeleteDownload: onDeleteDownload,
        ),
        const SizedBox(width: 4),
        IconButton.filled(
          tooltip: 'Смотреть',
          style: IconButton.styleFrom(
            backgroundColor: theme.colorScheme.primary,
            foregroundColor: theme.colorScheme.onPrimary,
          ),
          onPressed: onPlay,
          icon: const Icon(Icons.play_arrow_rounded),
        ),
      ],
    );
  }
}

class _EpisodeDownloadButton extends StatelessWidget {
  const _EpisodeDownloadButton({
    required this.download,
    required this.onDownload,
    required this.onCancelDownload,
    required this.onDeleteDownload,
  });

  final DownloadedEpisode? download;
  final VoidCallback onDownload;
  final VoidCallback onCancelDownload;
  final VoidCallback onDeleteDownload;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final status = download?.status;

    if (status == 'pending') {
      return const SizedBox.square(
        dimension: 40,
        child: Padding(
          padding: EdgeInsets.all(10),
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }

    if (status == 'downloading') {
      final total = download!.fileSize;
      final value = total > 0 ? download!.downloadedBytes / total : null;
      return IconButton(
        tooltip: 'Отменить загрузку',
        onPressed: onCancelDownload,
        icon: Stack(
          alignment: Alignment.center,
          children: [
            SizedBox.square(
              dimension: 28,
              child: CircularProgressIndicator(value: value, strokeWidth: 2.4),
            ),
            const Icon(Icons.close_rounded, size: 16),
          ],
        ),
      );
    }

    if (status == 'completed') {
      return IconButton(
        tooltip: 'Удалить офлайн-копию',
        color: theme.colorScheme.primary,
        onPressed: onDeleteDownload,
        icon: const Icon(Icons.offline_pin_rounded),
      );
    }

    if (status == 'failed') {
      return IconButton(
        tooltip: 'Повторить загрузку',
        color: theme.colorScheme.error,
        onPressed: onDownload,
        icon: const Icon(Icons.error_outline_rounded),
      );
    }

    return IconButton(
      tooltip: 'Скачать',
      onPressed: onDownload,
      icon: const Icon(Icons.download_outlined),
    );
  }
}

class _DetailSkeleton extends StatelessWidget {
  const _DetailSkeleton({required this.release});

  final DreamRelease release;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.surfaceContainerHighest;

    return CustomScrollView(
      slivers: [
        _HeaderSliver(release: release),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: _detailPosterWidth(context),
                  child: ReleasePoster(imageUrl: release.posterUrl),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _SkeletonBlock(
                        color: color,
                        height: 22,
                        widthFactor: 0.9,
                      ),
                      const SizedBox(height: 10),
                      _SkeletonBlock(
                        color: color,
                        height: 14,
                        widthFactor: 0.55,
                      ),
                      const SizedBox(height: 22),
                      _SkeletonBlock(color: color, height: 80, widthFactor: 1),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _SkeletonBlock extends StatelessWidget {
  const _SkeletonBlock({
    required this.color,
    required this.height,
    required this.widthFactor,
  });

  final Color color;
  final double height;
  final double widthFactor;

  @override
  Widget build(BuildContext context) {
    return FractionallySizedBox(
      widthFactor: widthFactor,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(10),
        ),
        child: SizedBox(height: height),
      ),
    );
  }
}
