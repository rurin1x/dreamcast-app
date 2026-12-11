import 'package:flutter/widgets.dart';

/// Exposes whether the app is running on a TV (Android TV / Google TV), so
/// every screen can adapt without re-querying platform channels.
class TvModeScope extends InheritedWidget {
  const TvModeScope({
    required this.isTelevision,
    required super.child,
    super.key,
  });

  final bool isTelevision;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<TvModeScope>()?.isTelevision ??
      false;

  @override
  bool updateShouldNotify(TvModeScope oldWidget) =>
      oldWidget.isTelevision != isTelevision;
}

/// Ten-foot UI detection: either the hardware reports a TV, or the platform
/// reports a directional (D-pad) navigation mode.
bool isTenFootUi(BuildContext context) =>
    TvModeScope.of(context) ||
    MediaQuery.maybeNavigationModeOf(context) == NavigationMode.directional;

/// The release details put the poster on the left and the title, buttons and
/// description in a column on the right on a TV. Landscape windows get the very
/// same arrangement — phones, tablets and unfolded foldables alike — while
/// portrait keeps the compact stacked layout.
bool usesWideDetailLayout(BuildContext context) {
  if (isTenFootUi(context)) return true;
  final size = MediaQuery.sizeOf(context);
  return size.width > size.height;
}

/// Cards are kept readable on a 1080p TV (≈960dp wide) by using more,
/// slightly wider columns than the phone defaults.
///
/// [preferred] is the column count chosen in the grid settings sheet. It is
/// honoured on every form factor, including TVs, where the count would
/// otherwise be derived from the screen width alone.
int releaseColumnsFor(
  BuildContext context, {
  required int fallback,
  int? preferred,
}) {
  if (preferred != null) return preferred.clamp(1, 12);
  if (!isTenFootUi(context)) return fallback;
  final width = MediaQuery.sizeOf(context).width;
  return (width / 165).floor().clamp(4, 9);
}

/// Poster cards on TV are a bit shorter than the phone ratio so that at least
/// one full row plus a peek of the next one stays visible.
double releaseCardAspectFor(BuildContext context, {double fallback = 0.49}) =>
    isTenFootUi(context) ? 0.56 : fallback;

/// Horizontal overscan padding recommended by the Android TV guidelines.
EdgeInsets tvSafePadding(BuildContext context) => isTenFootUi(context)
    ? const EdgeInsets.symmetric(horizontal: 24, vertical: 12)
    : EdgeInsets.zero;
