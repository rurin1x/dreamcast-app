import 'package:dream_cast/core/ui/tv_support.dart';
import 'package:flutter/material.dart';

/// Height cap of a list sheet.
///
/// Material shows a modal bottom sheet at 9/16 of the screen, which hides most
/// of a quality, stream or episode list on a TV. A list sheet is therefore
/// allowed to grow with its content up to almost the whole screen; a short list
/// still wraps and stays compact instead of stretching.
BoxConstraints choiceSheetConstraints(BuildContext context) {
  final height = MediaQuery.sizeOf(context).height;
  return BoxConstraints(
    // Material 3 caps a modal sheet at 640dp wide; keep that look while the
    // sheet grows in height.
    maxWidth: 640,
    maxHeight: height * (isTenFootUi(context) ? 0.92 : 0.9),
  );
}

/// Shows a sheet that holds a list of choices.
///
/// The sheet follows its content and only scrolls once it reaches
/// [choiceSheetConstraints], so on a TV the whole list is visible at once.
Future<T?> showChoiceSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  Color? backgroundColor,
}) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    backgroundColor: backgroundColor,
    constraints: choiceSheetConstraints(context),
    builder: builder,
  );
}
