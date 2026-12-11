import 'package:flutter/widgets.dart';

/// Scrolls a row focused by the D-pad into the visible part of a sheet.
///
/// The TV sheets move the focus manually (a [Scrollable]'s own focus node
/// covers every row, so directional traversal stops on it), which also means
/// Flutter never applies its "scroll the focused child into view" behavior.
void revealFocusedRow(FocusNode node, {bool movingForward = true}) {
  final context = node.context;
  if (context == null) return;
  Scrollable.ensureVisible(
    context,
    alignmentPolicy: movingForward
        ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
        : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
    duration: const Duration(milliseconds: 150),
    curve: Curves.easeOutCubic,
  );
}
