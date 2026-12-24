import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../configs/surface_appearance.dart';
import 'hot_glass.dart';

/// Uses the available window, not the device model or its orientation.
/// The content remains in the same element slot while navigation changes.
class AdaptiveAppScaffold extends StatelessWidget {
  final Widget body;
  final int selectedIndex;
  final ValueChanged<int> onDestinationSelected;
  final List<NavigationDestination> destinations;

  const AdaptiveAppScaffold({
    super.key,
    required this.body,
    required this.selectedIndex,
    required this.onDestinationSelected,
    required this.destinations,
  });

  @override
  Widget build(
    BuildContext context,
  ) => ValueListenableBuilder<SurfaceAppearance>(
    valueListenable: surfaceAppearance,
    builder:
        (context, appearance, _) => LayoutBuilder(
          builder: (context, constraints) {
            final useRail = constraints.maxWidth >= 600;
            final extended =
                constraints.maxWidth >= 1200 &&
                MediaQuery.textScalerOf(context).scale(14) < 21;
            final scheme = Theme.of(context).colorScheme;
            return Scaffold(
              extendBody: appearance.isLiquidGlass,
              backgroundColor: scheme.surface,
              body: SafeArea(
                top: false,
                bottom: false,
                child: Row(
                  children: [
                    SizedBox(
                      width: useRail ? (extended ? 240 : 96) : 0,
                      child:
                          useRail
                              ? SafeArea(
                                child: LayoutBuilder(
                                  builder: (context, railConstraints) {
                                    return SingleChildScrollView(
                                      child: SizedBox(
                                        height: math.max(
                                          400,
                                          railConstraints.maxHeight,
                                        ),
                                        child: NavigationRail(
                                          key: const ValueKey(
                                            'adaptive-navigation-rail',
                                          ),
                                          extended: extended,
                                          minWidth: 96,
                                          minExtendedWidth: 240,
                                          backgroundColor:
                                              scheme.surfaceContainer,
                                          useIndicator: true,
                                          labelType:
                                              extended
                                                  ? NavigationRailLabelType.none
                                                  : NavigationRailLabelType.all,
                                          leading: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              vertical: 24,
                                            ),
                                            child: Icon(
                                              Icons.auto_stories_rounded,
                                              color: scheme.primary,
                                              size: 32,
                                            ),
                                          ),
                                          selectedIndex: selectedIndex,
                                          onDestinationSelected:
                                              onDestinationSelected,
                                          destinations:
                                              destinations
                                                  .map(
                                                    (entry) =>
                                                        NavigationRailDestination(
                                                          icon: entry.icon,
                                                          selectedIcon:
                                                              entry
                                                                  .selectedIcon,
                                                          label: Text(
                                                            entry.label,
                                                          ),
                                                        ),
                                                  )
                                                  .toList(),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              )
                              : null,
                    ),
                    Expanded(child: body),
                  ],
                ),
              ),
              bottomNavigationBar:
                  useRail
                      ? null
                      : appearance.isLiquidGlass
                      ? SafeArea(
                        top: false,
                        minimum: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                        child: HotGlassCluster(
                          key: const ValueKey('adaptive-navigation-glass'),
                          borderRadius: BorderRadius.circular(36),
                          activeTintAlpha: .11,
                          activeDarkTintAlpha: .21,
                          morphStrength: 0.3,
                          refraction: 10,
                          dispersion: 1.8,
                          child: _DestinationStrip(
                            glass: true,
                            selected: selectedIndex,
                            onSelected: onDestinationSelected,
                            items: destinations,
                          ),
                        ),
                      )
                      : _DestinationStrip(
                        glass: false,
                        selected: selectedIndex,
                        onSelected: onDestinationSelected,
                        items: destinations,
                      ),
            );
          },
        ),
  );
}

/// Slide across destinations to preview, then release to switch. Only the
/// navigation strip participates so galleries and Android own their gestures.
class _DestinationStrip extends StatefulWidget {
  const _DestinationStrip({
    required this.glass,
    required this.selected,
    required this.onSelected,
    required this.items,
  });
  final bool glass;
  final int selected;
  final ValueChanged<int> onSelected;
  final List<NavigationDestination> items;

  @override
  State<_DestinationStrip> createState() => _DestinationStripState();
}

class _DestinationStripState extends State<_DestinationStrip> {
  int? _preview;
  bool _aborted = false;

  void _select(int index) {
    if (index != widget.selected) HapticFeedback.selectionClick();
    widget.onSelected(index);
  }

  void _reset() {
    if (_preview != null) setState(() => _preview = null);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final reduce = MediaQuery.disableAnimationsOf(context);
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final count = widget.items.length;
    return LayoutBuilder(
      builder: (context, bounds) {
        void track(Offset point) {
          final height = context.size?.height ?? 80;
          _aborted =
              point.dy < -20 ||
              point.dy > height + 20 ||
              point.dx < 0 ||
              point.dx > bounds.maxWidth;
          if (_aborted) {
            _reset();
            return;
          }
          final i = (point.dx * count / bounds.maxWidth).floor().clamp(
            0,
            count - 1,
          );
          final tab = rtl ? count - i - 1 : i;
          if (tab != _preview) setState(() => _preview = tab);
        }

        return Listener(
          // DragGestureRecognizer may send an end event for a cancelled drag.
          onPointerCancel: (_) {
            _aborted = true;
            _reset();
          },
          child: GestureDetector(
            excludeFromSemantics: true,
            onHorizontalDragStart: (d) => track(d.localPosition),
            onHorizontalDragUpdate: (d) => track(d.localPosition),
            onHorizontalDragCancel: _reset,
            onHorizontalDragEnd: (d) {
              final target = _preview;
              _reset();
              if (!_aborted && target != null && target != widget.selected) {
                _select(target);
              }
            },
            child: NavigationBar(
              key: const ValueKey('adaptive-navigation-bar'),
              animationDuration:
                  reduce
                      ? Duration.zero
                      : Duration(milliseconds: _preview == null ? 260 : 125),
              backgroundColor: widget.glass ? Colors.transparent : null,
              surfaceTintColor: Colors.transparent,
              shadowColor: Colors.transparent,
              indicatorColor:
                  widget.glass ? colors.primary.withValues(alpha: .19) : null,
              elevation: 0,
              selectedIndex: _preview ?? widget.selected,
              onDestinationSelected: _select,
              destinations: widget.items,
            ),
          ),
        );
      },
    );
  }
}
