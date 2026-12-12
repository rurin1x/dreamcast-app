import 'package:dream_cast/core/ui/tv_support.dart';
import 'package:dream_cast/features/releases/domain/release.dart';
import 'package:dream_cast/features/releases/presentation/release_title_formatter.dart';
import 'package:dream_cast/features/releases/presentation/widgets/release_poster.dart';
import 'package:flutter/material.dart';

class ReleaseCard extends StatefulWidget {
  const ReleaseCard({
    required this.release,
    required this.onTap,
    this.autofocus = false,
    super.key,
  });

  final DreamRelease release;
  final VoidCallback onTap;

  /// Requests focus as soon as the card is built. Used on TV so the remote
  /// works right away without touching anything.
  final bool autofocus;

  @override
  State<ReleaseCard> createState() => _ReleaseCardState();
}

class _ReleaseCardState extends State<ReleaseCard> {
  late final FocusNode _focusNode = FocusNode(debugLabel: 'release-card');
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _focusNode.addListener(_handleFocusChange);
  }

  @override
  void dispose() {
    _focusNode.removeListener(_handleFocusChange);
    _focusNode.dispose();
    super.dispose();
  }

  void _handleFocusChange() {
    final focused = _focusNode.hasFocus;
    if (focused != _focused) setState(() => _focused = focused);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tv = isTenFootUi(context);
    final borderRadius = BorderRadius.circular(10);

    return AnimatedScale(
      scale: _focused ? 1.045 : 1,
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOut,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        decoration: BoxDecoration(
          borderRadius: borderRadius,
          color: _focused
              ? theme.colorScheme.primary.withValues(alpha: 0.16)
              : Colors.transparent,
          border: Border.all(
            color: _focused ? theme.colorScheme.primary : Colors.transparent,
            width: 2,
          ),
          boxShadow: _focused
              ? [
                  BoxShadow(
                    color: theme.colorScheme.primary.withValues(alpha: 0.35),
                    blurRadius: 18,
                    spreadRadius: 1,
                  ),
                ]
              : null,
        ),
        child: InkWell(
          onTap: widget.onTap,
          autofocus: widget.autofocus,
          focusNode: _focusNode,
          // The focus indication is drawn by the container above.
          focusColor: Colors.transparent,
          hoverColor: Colors.transparent,
          borderRadius: borderRadius,
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: ReleasePoster(imageUrl: widget.release.posterUrl)),
                const SizedBox(height: 6),
                Text(
                  displayReleaseTitle(widget.release),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style:
                      (tv
                              ? theme.textTheme.titleSmall
                              : theme.textTheme.labelMedium)
                          ?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: theme.colorScheme.onSurface,
                            height: 1.15,
                          ),
                ),
                const SizedBox(height: 2),
                Text(
                  _subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w500,
                    fontSize: 10,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String get _subtitle {
    final parts = [
      if (widget.release.currentEpisodes != null)
        '${widget.release.currentEpisodes} сер.',
      if (widget.release.type != null && widget.release.type!.trim().isNotEmpty)
        widget.release.type!,
      if (widget.release.year != null) '${widget.release.year}',
    ];
    return parts.isEmpty ? 'Dream Cast' : parts.join(' • ');
  }
}

class ReleaseListTile extends StatelessWidget {
  const ReleaseListTile({
    required this.release,
    required this.onTap,
    super.key,
  });

  final DreamRelease release;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return ListTile(
      onTap: onTap,
      leading: SizedBox(
        width: 48,
        child: ReleasePoster(imageUrl: release.posterUrl, borderRadius: 8),
      ),
      title: Text(
        displayReleaseTitle(release),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        [
          if (release.currentEpisodes != null)
            '${release.currentEpisodes} серий',
          if (release.status != null) release.status!,
          if (release.rating != null) '★ ${release.rating}',
        ].join(' • '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Icon(
        Icons.chevron_right,
        color: theme.colorScheme.onSurfaceVariant,
      ),
    );
  }
}
