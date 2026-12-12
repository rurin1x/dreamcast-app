import 'package:flutter/material.dart';

/// One entry of [TvNavRail].
class TvNavDestination {
  const TvNavDestination({
    required this.icon,
    required this.selectedIcon,
    required this.label,
  });

  final IconData icon;
  final IconData selectedIcon;
  final String label;
}

/// Icon-only navigation rail used on TV and other wide screens.
///
/// Unlike [NavigationRail] every destination owns an explicit [FocusNode], so
/// the surrounding shell can move focus from the content to the rail (and back)
/// when a D-pad reaches the edge of the screen.
class TvNavRail extends StatelessWidget {
  const TvNavRail({
    required this.destinations,
    required this.selectedIndex,
    required this.onDestinationSelected,
    required this.focusNodes,
    super.key,
  });

  final List<TvNavDestination> destinations;
  final int selectedIndex;
  final ValueChanged<int> onDestinationSelected;
  final List<FocusNode> focusNodes;

  @override
  Widget build(BuildContext context) {
    assert(focusNodes.length == destinations.length);

    // Rebuild on every focus change in the app and read the real focus state
    // directly, so the highlight can never lag behind or stay on an old item.
    return ListenableBuilder(
      listenable: FocusManager.instance,
      builder: (context, _) => SizedBox(
        width: 92,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            for (var index = 0; index < destinations.length; index++)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: _RailItem(
                  destination: destinations[index],
                  selected: index == selectedIndex,
                  focusNode: focusNodes[index],
                  onTap: () => onDestinationSelected(index),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _RailItem extends StatelessWidget {
  const _RailItem({
    required this.destination,
    required this.selected,
    required this.focusNode,
    required this.onTap,
  });

  final TvNavDestination destination;
  final bool selected;
  final FocusNode focusNode;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(18);
    // The only visual state of a rail entry is whether its page is currently
    // open, but the remote must still show where the focus went. The ring is
    // drawn for both the selected and the other entries so pressing Left on
    // the content visibly lands on the menu.
    final focused = focusNode.hasFocus;

    return Semantics(
      button: true,
      selected: selected,
      label: destination.label,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: radius,
          color: selected ? colors.primaryContainer : Colors.transparent,
          border: Border.all(
            color: focused ? colors.primary : Colors.transparent,
            width: 2.5,
          ),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            focusNode: focusNode,
            onTap: onTap,
            focusColor: Colors.transparent,
            hoverColor: Colors.transparent,
            highlightColor: Colors.transparent,
            splashFactory: NoSplash.splashFactory,
            borderRadius: radius,
            child: Padding(
              padding: const EdgeInsets.all(14),
              // The fill still reflects only whether the page is open: a
              // leftover focus tint looked like a second selection when the
              // D-pad moved fast. Focus is shown by the outline above instead.
              child: Icon(
                selected ? destination.selectedIcon : destination.icon,
                size: 30,
                color: selected
                    ? colors.onPrimaryContainer
                    : colors.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
