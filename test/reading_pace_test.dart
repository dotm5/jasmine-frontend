import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:jasmine/configs/image_upscale.dart';
import 'package:jasmine/configs/reading_pace.dart';
import 'package:jasmine/configs/page_trace.dart';
import 'package:jasmine/configs/upscale_bitmap.dart';

void main() {
  test('scrolling looks beyond the entire viewport and learns direction', () {
    final p = ReadingPace(1, 3, step: 1, scrolling: true);
    expect(p.ahead(679, 50), isEmpty);
    expect(p.ahead(680, 50), [4]);
    p.move(2, 4, 1000);
    p.move(3, 5, 1900);
    expect(p.ahead(2100, 50), [6, 7]);
    p.move(4, 6, 2900);
    expect(p.ahead(3100, 50), [7, 8, 9]);
    expect(p.ahead(3100, 8), [7]);
    p.move(3, 5, 3800);
    expect(p.ahead(4350, 50), [2]);
    p.move(2, 4, 4800);
    expect(p.ahead(5100, 50), [1, 0]);
  });
  test('burst, sustained skips and slider suspend until settled', () {
    final p = ReadingPace(0, 2, step: 1, scrolling: true);
    p.move(1, 3, 50);
    p.move(2, 4, 220);
    p.move(3, 5, 391);
    expect(p.paused(400), true);
    p.move(4, 6, 660);
    expect(p.paused(880), true);
    expect(p.wait(1040), 0);
    expect(p.ahead(1400, 30), isEmpty);
    expect(p.ahead(1560, 30), [7]);
    p.scrub(1600, true);
    expect(p.wait(20000), -1);
    p.scrub(21000, false);
    expect(p.wait(21000), 380);
    expect(p.paused(21381), false);
    p.move(18, 20, 22200);
    expect(p.ahead(22400, 30), isEmpty);
    expect(p.paused(22400), true);
  });
  test(
    'single-page taps and regular two-page turns prefetch in chapter order',
    () {
      for (final step in [1, 2]) {
        final p = ReadingPace(0, step - 1, step: step, scrolling: false);
        for (var n = 1; n <= 3; n++) {
          p.move(n * step, (n + 1) * step - 1, n * 1100);
          expect(p.paused(n * 1100), false);
        }
        expect(p.ahead(3510, 15), [4 * step, 4 * step + 1, 4 * step + 2]);
        p.move(13, 14, 5000);
        expect(p.paused(5010), true);
        expect(p.ahead(6010, 15), isEmpty);
      }
    },
  );
  test(
    'only exact hardware ArtCNN sizes get the bounded larger allocation',
    () {
      UpscaleConfig config(int f, {bool hardware = true}) => (
        mode: ImageUpscaleMode.always,
        threshold: 100,
        type: ImageUpscaleType.artcnn,
        param: 'c4f16',
        factor: f,
        threads: 2,
        hardware: hardware,
        screenW: 1440,
        screenH: 3200,
      );
      for (final f in [2, 3, 4, 5]) {
        expect(upscaleTarget(config(f), 640, 900), (640 * f, 900 * f));
      }
      expect(upscaleTarget(config(4), 768, 1080), (3072, 4320));
      expect(upscaleTarget(config(4, hardware: false), 768, 1080), isNull);
      expect(upscaleTarget(config(5), 768, 1080), (3840, 5400));
      for (final (w, h) in [(960, 1280), (1024, 1360), (1080, 1440)]) {
        expect(upscaleTarget(config(4), w, h), (w * 4, h * 4));
      }
      expect(upscaleTarget(config(5), 1024, 1360), (5120, 6800));
      expect(upscaleTarget(config(5), 1280, 1800), isNull);
      expect(upscaleTarget(config(4), 5000, 128), isNull);
      expect(upscaleTarget(config(4), 1280, 2000), isNull);
    },
  );
  test(
    'statistics exclude cancelled jobs, use the nearest upper p95 and stay bounded',
    () {
      PageTrace.history.clear();
      for (int i = 1; i <= 105; i++) {
        final t = PageTrace(i, 4, false);
        t.native([1, i * 1000, 100, 100, 2, 0]);
        t.finish('ok');
      }
      PageTrace(106, 4, true).finish('cancel');
      expect(PageTrace.history.length, 100);
      expect(PageTrace.summary, contains('99 次'));
      expect(PageTrace.summary, contains('56.0 ms'));
      expect(PageTrace.summary, contains('101.0 ms'));
      PageTrace.history.clear();
    },
  );
  testWidgets(
    'per-page timings can be opened, scrolled and dismissed on a phone',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 740);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      PageTrace.history.clear();
      for (int i = 1; i <= 100; i++) {
        final trace = PageTrace(i, 4, true);
        trace.native([1, 424220, 224800, 350, 2, 0]);
        trace.finish('ok');
      }
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder:
                  (ctx) => TextButton(
                    onPressed: () => PageTrace.show(ctx),
                    child: const Text('查看'),
                  ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('查看'));
      await tester.pumpAndSettle();
      expect(find.textContaining('第 100 页'), findsOneWidget);
      expect(find.textContaining('224.8 ms'), findsWidgets);
      await tester.drag(find.byType(ListView), const Offset(0, -300));
      await tester.pumpAndSettle();
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      PageTrace.history.clear();
    },
  );
}
