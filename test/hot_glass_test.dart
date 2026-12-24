import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jasmine/configs/surface_appearance.dart';
import 'package:jasmine/screens/components/adaptive_app_scaffold.dart';
import 'package:jasmine/screens/components/hot_glass.dart';

void main() {
  setUp(() {
    previewSurfaceStyle(AppSurfaceStyle.liquidGlass);
    previewGlassTransmission(SurfaceAppearance.defaultGlassTransmission);
  });

  test('quartic corners morph to a capsule and respect top-only radii', () {
    const size = Size(160, 80);
    const radius = BorderRadius.vertical(top: Radius.circular(40));
    final rest = GlassClipper(radius, 0).getClip(size);
    final pressed = GlassClipper(radius, 1).getClip(size);
    expect(rest.contains(const Offset(9, 9)), isTrue);
    expect(pressed.contains(const Offset(9, 9)), isFalse);
    expect(rest.contains(const Offset(1, 1)), isFalse);
    expect(rest.contains(const Offset(1, 79)), isTrue);
    expect(rest.contains(const Offset(159, 79)), isTrue);
    expect(pressed.contains(const Offset(1, 79)), isFalse);
  });

  test('glass key light is shared in screen space instead of local centre', () {
    const screen = Size(400, 800);
    final upperDirection = glassLightDirectionForRect(
      const Rect.fromLTWH(24, 72, 352, 80),
      screen,
    );
    final lowerDirection = glassLightDirectionForRect(
      const Rect.fromLTWH(24, 680, 352, 88),
      screen,
    );

    expect(upperDirection.distance, closeTo(1, 0.0001));
    expect(lowerDirection.distance, closeTo(1, 0.0001));
    expect(lowerDirection.dy, lessThan(upperDirection.dy));
    expect(lowerDirection, isNot(upperDirection));
  });

  testWidgets('hot glass fallback preserves child interaction and semantics', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: HotGlassCluster(
              child: Material(
                type: MaterialType.transparency,
                child: TextButton(
                  onPressed: () => taps++,
                  child: const Text('玻璃操作'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    expect(find.byType(BackdropFilter), findsOneWidget);
    await tester.tap(find.text('玻璃操作'));
    await tester.pumpAndSettle();
    expect(taps, 1);
    expect(tester.takeException(), isNull);
  });

  test('lower transmission produces a denser liquid-glass tint', () {
    const baseAlpha = .07;
    previewGlassTransmission(SurfaceAppearance.minGlassTransmission);
    final dense = surfaceAppearance.value.resolveActiveTintAlpha(baseAlpha);
    previewGlassTransmission(SurfaceAppearance.maxGlassTransmission);
    final clear = surfaceAppearance.value.resolveActiveTintAlpha(baseAlpha);

    expect(dense, greaterThan(clear));
    expect(dense, closeTo(.53, .001));
    expect(clear, closeTo(.09, .001));
  });

  test('transmission previews clamp values to the supported range', () {
    previewGlassTransmission(-1);
    expect(
      surfaceAppearance.value.glassTransmission,
      SurfaceAppearance.minGlassTransmission,
    );
    previewGlassTransmission(2);
    expect(
      surfaceAppearance.value.glassTransmission,
      SurfaceAppearance.maxGlassTransmission,
    );
  });

  testWidgets('material mode removes optical filters and keeps interaction', (
    tester,
  ) async {
    previewSurfaceStyle(AppSurfaceStyle.material3);
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HotGlassCluster(
            child: TextButton(
              onPressed: () => taps++,
              child: const Text('纯 Material 操作'),
            ),
          ),
        ),
      ),
    );

    expect(find.byType(BackdropFilter), findsNothing);
    await tester.tap(find.text('纯 Material 操作'));
    await tester.pump();
    expect(taps, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('transmission slider follows the selected surface style', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: glassTransmissionSetting())),
    );
    expect(tester.widget<Slider>(find.byType(Slider)).onChanged, isNotNull);

    previewSurfaceStyle(AppSurfaceStyle.material3);
    await tester.pump();
    expect(tester.widget<Slider>(find.byType(Slider)).onChanged, isNull);
  });

  testWidgets('large glass groups keep press morph bounded by their geometry', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 320,
              height: 480,
              child: HotGlassCluster(
                borderRadius: BorderRadius.circular(28),
                morphStrength: .08,
                child: const SizedBox.expand(),
              ),
            ),
          ),
        ),
      ),
    );

    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(HotGlassCluster)),
    );
    await tester.pump(const Duration(milliseconds: 260));
    final clip = tester.widget<ClipPath>(
      find.descendant(
        of: find.byType(HotGlassCluster),
        matching: find.byWidgetPredicate(
          (w) => w is ClipPath && w.clipper is GlassClipper,
        ),
      ),
    );
    expect(
      clip.clipper!.getClip(const Size(320, 480)).contains(const Offset(48, 1)),
      isTrue,
    );
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('mobile destinations share one fused glass shader container', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        home: AdaptiveAppScaffold(
          body: const SizedBox.expand(),
          selectedIndex: 0,
          onDestinationSelected: (_) {},
          destinations: const [
            NavigationDestination(icon: Icon(Icons.home), label: '首页'),
            NavigationDestination(icon: Icon(Icons.bookmarks), label: '收藏'),
            NavigationDestination(icon: Icon(Icons.history), label: '最近'),
          ],
        ),
      ),
    );

    expect(find.byType(NavigationBar), findsOneWidget);
    expect(tester.widget<Scaffold>(find.byType(Scaffold)).extendBody, isTrue);
    expect(
      find.ancestor(
        of: find.byType(NavigationBar),
        matching: find.byType(HotGlassCluster),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('material mode uses the standard non-floating navigation bar', (
    tester,
  ) async {
    previewSurfaceStyle(AppSurfaceStyle.material3);
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        home: AdaptiveAppScaffold(
          body: const SizedBox.expand(),
          selectedIndex: 0,
          onDestinationSelected: (_) {},
          destinations: const [
            NavigationDestination(icon: Icon(Icons.home), label: '首页'),
            NavigationDestination(icon: Icon(Icons.bookmarks), label: '收藏'),
          ],
        ),
      ),
    );

    expect(find.byType(HotGlassCluster), findsNothing);
    expect(find.byType(BackdropFilter), findsNothing);
    expect(tester.widget<Scaffold>(find.byType(Scaffold)).extendBody, isFalse);
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('high contrast keeps glass controls opaque and usable', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(highContrast: true),
          child: HotGlassCluster(child: Text('内容')),
        ),
      ),
    );
    expect(find.byType(BackdropFilter), findsNothing);
    expect(find.text('内容'), findsOneWidget);
  });

  for (final style in AppSurfaceStyle.values) {
    testWidgets('drag previews then commits a destination in $style', (
      tester,
    ) async {
      previewSurfaceStyle(style);
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final selections = <int>[];
      await tester.pumpWidget(
        MaterialApp(
          home: AdaptiveAppScaffold(
            body: const SizedBox.expand(),
            selectedIndex: 0,
            onDestinationSelected: selections.add,
            destinations: const [
              NavigationDestination(icon: Icon(Icons.home), label: '首页'),
              NavigationDestination(icon: Icon(Icons.history), label: '历史'),
              NavigationDestination(icon: Icon(Icons.book), label: '书架'),
            ],
          ),
        ),
      );
      final gesture = await tester.startGesture(
        tester.getCenter(find.text('首页')),
      );
      await gesture.moveBy(const Offset(48, 0));
      await gesture.moveTo(tester.getCenter(find.text('书架')));
      await tester.pump();
      expect(selections, isEmpty);
      expect(
        tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
        2,
      );
      await gesture.up();
      await tester.pumpAndSettle();
      expect(selections, [2]);
      final second = await tester.startGesture(
        tester.getCenter(find.text('首页')),
      );
      await second.moveBy(const Offset(50, 0));
      await second.moveTo(tester.getCenter(find.text('历史')));
      await second.cancel();
      await tester.pumpAndSettle();
      expect(selections, [2]);
    });
  }
}
