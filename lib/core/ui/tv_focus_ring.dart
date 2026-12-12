import 'package:flutter/material.dart';

/// Draws a clearly visible outline around [child] while [focusNode] is
/// focused.
///
/// The Material focus overlay is almost invisible on filled and outlined
/// controls, which makes the 10-foot UI unusable with a D-pad: you cannot tell
/// which element `OK` is going to activate.
class TvFocusRing extends StatelessWidget {
  const TvFocusRing({
    required this.focusNode,
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(16)),
    this.width = 2.5,
    super.key,
  });

  final FocusNode focusNode;
  final Widget child;
  final BorderRadius borderRadius;
  final double width;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;

    return ListenableBuilder(
      listenable: focusNode,
      builder: (context, child) {
        final focused = focusNode.hasPrimaryFocus;
        return Container(
          padding: EdgeInsets.all(width),
          decoration: BoxDecoration(
            borderRadius: borderRadius,
            border: Border.all(
              color: focused ? primary : Colors.transparent,
              width: width,
            ),
          ),
          child: child,
        );
      },
      child: child,
    );
  }
}

/// Same outline as [TvFocusRing], but for widgets that own their focus
/// handling internally (for example [PopupMenuButton] or [CheckboxListTile])
/// and therefore cannot accept an external [FocusNode].
class TvFocusOutline extends StatefulWidget {
  const TvFocusOutline({
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(16)),
    this.width = 2.5,
    super.key,
  });

  final Widget child;
  final BorderRadius borderRadius;
  final double width;

  @override
  State<TvFocusOutline> createState() => _TvFocusOutlineState();
}

class _TvFocusOutlineState extends State<TvFocusOutline> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (value) {
        if (value != _focused) setState(() => _focused = value);
      },
      child: Container(
        padding: EdgeInsets.all(widget.width),
        decoration: BoxDecoration(
          borderRadius: widget.borderRadius,
          border: Border.all(
            color: _focused ? primary : Colors.transparent,
            width: widget.width,
          ),
        ),
        child: widget.child,
      ),
    );
  }
}
