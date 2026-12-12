import 'package:flutter/material.dart';

import 'package:dream_cast/core/ui/tv_focus_ring.dart';

/// One choice of [TvSegmentedButton].
class TvSegment<T> {
  const TvSegment({required this.value, this.label, this.icon, this.tooltip});

  final T value;
  final String? label;
  final IconData? icon;
  final String? tooltip;
}

/// A segmented control that stays usable with a D-pad.
///
/// [SegmentedButton] moves the focus between its segments but does not show it,
/// which leaves a TV user guessing where `OK` will land. Every segment here owns
/// a [FocusNode] and gets a clearly visible [TvFocusRing].
class TvSegmentedButton<T> extends StatelessWidget {
  const TvSegmentedButton({
    required this.segments,
    required this.selected,
    required this.onSelectionChanged,
    this.showSelectedIcon = true,
    this.minHeight = 48,
    this.autofocusValue,
    super.key,
  });

  final List<TvSegment<T>> segments;
  final T selected;
  final ValueChanged<T> onSelectionChanged;
  final bool showSelectedIcon;
  final double minHeight;

  /// The segment that grabs the focus when the control appears. Set it on a TV
  /// so the remote presses land on the current choice instead of the first one.
  final T? autofocusValue;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 4,
      runSpacing: 6,
      children: [
        for (final segment in segments)
          _TvSegmentTile<T>(
            key: ValueKey(segment.value),
            segment: segment,
            selected: segment.value == selected,
            showSelectedIcon: showSelectedIcon,
            minHeight: minHeight,
            autofocus:
                autofocusValue != null && segment.value == autofocusValue,
            onTap: () => onSelectionChanged(segment.value),
          ),
      ],
    );
  }
}

class _TvSegmentTile<T> extends StatefulWidget {
  const _TvSegmentTile({
    required this.segment,
    required this.selected,
    required this.showSelectedIcon,
    required this.minHeight,
    required this.onTap,
    this.autofocus = false,
    super.key,
  });

  final TvSegment<T> segment;
  final bool selected;
  final bool showSelectedIcon;
  final double minHeight;
  final bool autofocus;
  final VoidCallback onTap;

  @override
  State<_TvSegmentTile<T>> createState() => _TvSegmentTileState<T>();
}

class _TvSegmentTileState<T> extends State<_TvSegmentTile<T>> {
  late final FocusNode _focusNode = FocusNode(debugLabel: 'segment-$T');

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(12);
    final label = widget.segment.label;
    final icon = widget.segment.icon;
    final foreground = widget.selected
        ? colors.onSecondaryContainer
        : colors.onSurfaceVariant;

    Widget content = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.selected && widget.showSelectedIcon) ...[
          Icon(Icons.check, size: 18, color: foreground),
          if (label != null || icon != null) const SizedBox(width: 8),
        ],
        if (icon != null) Icon(icon, size: 18, color: foreground),
        if (icon != null && label != null) const SizedBox(width: 8),
        if (label != null)
          Text(
            label,
            style: Theme.of(context).textTheme.labelLarge?.copyWith(
              color: foreground,
              fontWeight: widget.selected ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
      ],
    );

    Widget tile = ConstrainedBox(
      constraints: BoxConstraints(minHeight: widget.minHeight),
      child: Material(
        color: widget.selected
            ? colors.secondaryContainer
            : colors.surfaceContainerHigh,
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          focusNode: _focusNode,
          autofocus: widget.autofocus,
          onTap: widget.onTap,
          focusColor: Colors.transparent,
          hoverColor: Colors.transparent,
          highlightColor: Colors.transparent,
          borderRadius: radius,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Center(widthFactor: 1, heightFactor: 1, child: content),
          ),
        ),
      ),
    );

    final tooltip = widget.segment.tooltip;
    if (tooltip != null) {
      tile = Tooltip(message: tooltip, child: tile);
    }

    return TvFocusRing(
      focusNode: _focusNode,
      borderRadius: BorderRadius.circular(14),
      child: Semantics(
        button: true,
        selected: widget.selected,
        label: tooltip ?? label,
        child: tile,
      ),
    );
  }
}
