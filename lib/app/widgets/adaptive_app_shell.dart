import 'dart:async';

import 'package:dream_cast/app/widgets/tv_nav_rail.dart';
import 'package:dream_cast/core/ui/tv_support.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';

class AdaptiveAppShell extends StatefulWidget {
  const AdaptiveAppShell({required this.navigationShell, super.key});

  final StatefulNavigationShell navigationShell;

  @override
  State<AdaptiveAppShell> createState() => _AdaptiveAppShellState();
}

class _AdaptiveAppShellState extends State<AdaptiveAppShell> {
  static const _destinations = <TvNavDestination>[
    TvNavDestination(
      icon: Icons.home_outlined,
      selectedIcon: Icons.home,
      label: 'Главная',
    ),
    TvNavDestination(
      icon: Icons.collections_bookmark_outlined,
      selectedIcon: Icons.collections_bookmark,
      label: 'Библиотека',
    ),
    TvNavDestination(
      icon: Icons.calendar_month_outlined,
      selectedIcon: Icons.calendar_month,
      label: 'Календарь',
    ),
    TvNavDestination(
      icon: Icons.settings_outlined,
      selectedIcon: Icons.settings,
      label: 'Настройки',
    ),
  ];

  late final List<FocusNode> _railFocusNodes = [
    for (var index = 0; index < _destinations.length; index++)
      FocusNode(debugLabel: 'nav-rail-$index'),
  ];

  /// Last focused widget inside the content area, per navigation branch. Used to
  /// jump back from the rail with the right arrow of a TV remote.
  final Map<int, FocusNode> _contentFocusByBranch = {};
  final _contentKey = GlobalKey();

  @override
  void dispose() {
    for (final node in _railFocusNodes) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final useRail = width >= 720;
    final overscan = tvSafePadding(context);
    final navigationShell = widget.navigationShell;

    if (useRail) {
      // The rail strip starts at the physical screen edge, so half of the
      // overscan is kept as a symmetric inset around the rail itself: the
      // icons end up horizontally centred inside the menu area, and the
      // divider (and therefore the menu width) stays exactly where it was.
      final railInset = overscan.left / 2;

      return Scaffold(
        body: Padding(
          padding: overscan.copyWith(left: 0, right: 0),
          child: Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onKeyEvent: _handleEdgeKeyEvent,
            child: Row(
              children: [
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: railInset),
                  child: TvNavRail(
                    destinations: _destinations,
                    selectedIndex: navigationShell.currentIndex,
                    onDestinationSelected: _goBranch,
                    focusNodes: _railFocusNodes,
                  ),
                ),
                const VerticalDivider(width: 1),
                Expanded(
                  key: _contentKey,
                  child: Padding(
                    padding: EdgeInsets.only(right: overscan.right),
                    child: navigationShell,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Scaffold(
      body: navigationShell,
      bottomNavigationBar: NavigationBar(
        selectedIndex: navigationShell.currentIndex,
        onDestinationSelected: _goBranch,
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.home_outlined),
            selectedIcon: Icon(Icons.home),
            label: 'Главная',
          ),
          NavigationDestination(
            icon: Icon(Icons.collections_bookmark_outlined),
            selectedIcon: Icon(Icons.collections_bookmark),
            label: 'Библиотека',
          ),
          NavigationDestination(
            icon: Icon(Icons.calendar_month_outlined),
            selectedIcon: Icon(Icons.calendar_month),
            label: 'Календарь',
          ),
          NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings),
            label: 'Настройки',
          ),
        ],
      ),
    );
  }

  void _goBranch(int index) {
    widget.navigationShell.goBranch(
      index,
      initialLocation: index == widget.navigationShell.currentIndex,
    );
    unawaited(_restoreRemoteFocus(index));
  }

  /// If the newly shown branch ends up with nothing focusable (empty library,
  /// for example), leave focus on the rail entry that was just activated so the
  /// remote keeps working.
  Future<void> _restoreRemoteFocus(int index) async {
    // Wait for the branch route to settle before inspecting the focus tree.
    await Future<void>.delayed(const Duration(milliseconds: 250));
    if (!mounted || index >= _railFocusNodes.length) return;
    final primary = FocusManager.instance.primaryFocus;
    final focusLost = primary == null ||
        primary == FocusManager.instance.rootScope ||
        primary is FocusScopeNode;
    if (focusLost) _railFocusNodes[index].requestFocus();
  }

  /// Lets the D-pad leave the content area and reach the navigation rail (and
  /// come back), which plain directional traversal cannot do because the
  /// branch navigator owns a nested focus scope.
  KeyEventResult _handleEdgeKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final primary = FocusManager.instance.primaryFocus;
    final inRail = primary != null && _railFocusNodes.contains(primary);
    final key = event.logicalKey;

    if (key == LogicalKeyboardKey.arrowRight && inRail) {
      final target = _contentFocusByBranch[widget.navigationShell.currentIndex];
      if (target != null && target.context != null && target.canRequestFocus) {
        target.requestFocus();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (key == LogicalKeyboardKey.arrowLeft &&
        !inRail &&
        _isAtContentLeftEdge(primary)) {
      if (primary != null) {
        _contentFocusByBranch[widget.navigationShell.currentIndex] = primary;
      }
      _railFocusNodes[widget.navigationShell.currentIndex].requestFocus();
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  bool _isAtContentLeftEdge(FocusNode? primary) {
    if (primary == null) return false;
    final contentBox = _contentKey.currentContext?.findRenderObject();
    final focusedBox = primary.context?.findRenderObject();
    if (contentBox is! RenderBox ||
        focusedBox is! RenderBox ||
        !contentBox.attached ||
        !focusedBox.attached) {
      return false;
    }
    final contentLeft = contentBox.localToGlobal(Offset.zero).dx;
    final focusedLeft = focusedBox.localToGlobal(Offset.zero).dx;
    // Content is inset by the grid padding (16 dp), so compare in logical
    // pixels instead of raw device pixels to keep this stable on any density.
    final ratio = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    final gutter = (focusedLeft - contentLeft) / ratio;
    return gutter < 40;
  }
}
