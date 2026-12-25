import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:jasmine/configs/image_upscale.dart';
import 'package:jasmine/configs/hybrid_reader.dart';
import 'package:jasmine/configs/reading_pace.dart';
import 'package:jasmine/configs/page_trace.dart';
import 'package:jasmine/configs/upscale_bitmap.dart';

void main() {
  test('shared and window delivery never pass a fake file descriptor', () {
    expect(PageTexture.isTexture(PageTexture.gpuPosted), isTrue);
    expect(PageTexture.isTexture(PageTexture.posted), isTrue);
    expect(PageTexture.isTexture(0), isFalse);
    expect(PageTexture.isTexture(123), isFalse);
    expect(PageTexture.gpuPosted, isNot(PageTexture.posted));
  });
  testWidgets('detail and reader share preheat and expire only when idle', (
    tester,
  ) async {
    final events = <String>[];
    final lease = ReaderWarmup(
      (source) async {
        events.add(source);
      },
      () async {
        events.add('release');
      },
    );
    await lease.request('detail');
    await tester.pump(const Duration(seconds: 15));
    lease.enter();
    await lease.request('reader');
    await tester.pump(const Duration(seconds: 45));
    expect(events, ['detail']);
    lease.leave();
    await tester.pump(const Duration(seconds: 29));
    expect(events, ['detail']);
    await tester.pump(const Duration(seconds: 1));
    expect(events, ['detail', 'release']);
    await lease.request('detail');
    lease.didHaveMemoryPressure();
    await tester.pump();
    expect(events, ['detail', 'release', 'detail', 'release']);
  });

  testWidgets('background teardown is ordered before another preheat', (
    tester,
  ) async {
    final events = <String>[];
    final first = Completer<void>();
    final lease = ReaderWarmup(
      (source) async {
        events.add(source);
        if (source == 'reader') await first.future;
      },
      () async {
        events.add('release');
      },
    );
    lease.enter();
    unawaited(lease.request('reader'));
    await tester.pump();
    lease.didChangeAppLifecycleState(AppLifecycleState.paused);
    unawaited(lease.request('resume'));
    await tester.pump();
    expect(events, ['reader']);
    first.complete();
    await tester.pump();
    expect(events, ['reader', 'release', 'resume']);
    lease.leave();
    await lease.release();
  });
  test(
    'only a paired visible neighbour waits before the buffer copy',
    () async {
      final neighbour = PageTrace(23, 4, false)..queueUs = 200;
      expect(neighbour.deferCopy, isFalse);
      final done = Completer<void>();
      neighbour.previousUpload = done.future;
      expect(neighbour.deferCopy, isTrue);
      expect(
        (PageTrace(22, 4, false, focused: true)
          ..previousUpload = done.future).deferCopy,
        isFalse,
      );
      expect(
        (PageTrace(24, 4, true)..previousUpload = done.future).deferCopy,
        isFalse,
      );
      var completed = false;
      final waiting = neighbour.waitForPrevious().then((_) {
        completed = true;
      });
      await Future<void>.value();
      expect(completed, isFalse);
      done.complete();
      await waiting;
      expect(completed, isTrue);
      expect(neighbour.previousUpload, isNull);
      final once = neighbour.queueUs;
      expect(once, 200 + neighbour.orderUs);
      await neighbour.waitForPrevious();
      expect(neighbour.queueUs, once);
    },
  );
  test('RGB cache releases space without growing the display window', () {
    const m = ReaderMemory.mib;
    expect(ReaderMemory.nativeCaches, 336 * m);
    expect(ReaderMemory.fourWindow, 896 * m);
    expect(ReaderMemory.maxWorking, 2048 * m);
    expect(
      ReaderMemory.canOverlap(560 * m, 160 * m, 160 * m, 1200 * m),
      isTrue,
    );
    expect(
      ReaderMemory.canOverlap(580 * m, 160 * m, 160 * m, 1200 * m),
      isFalse,
    );
  });
  test(
    'paired pages charge device waits to the queue, separate from execution',
    () {
      final trace = PageTrace(22, 4, false)..queueUs = 700;
      trace.native([
        1,
        172450,
        88000,
        48,
        1,
        0,
        2,
        0,
        80000,
        0,
        260000000,
        0,
        0,
        1,
        11,
        13000,
        7050,
      ]);
      expect(trace.queueUs, 20750);
      expect(trace.nativeUs, 172450);
      expect(trace.gpuWaitUs, 7050);
      expect(trace.npuWaitUs, 13000);
      expect(trace.gpu, 'SGSR');
    },
  );
  test('large speculative uploads reserve memory for the current page', () {
    const m = ReaderMemory.mib;
    expect(
      ReaderMemory.roomForTransfer(1500 * m, 146 * m, ahead: true),
      isTrue,
    );
    expect(
      ReaderMemory.roomForTransfer(1550 * m, 146 * m, ahead: true),
      isFalse,
    );
    expect(
      ReaderMemory.roomForTransfer(1550 * m, 146 * m, ahead: false),
      isTrue,
    );
    expect(
      ReaderMemory.roomForTransfer(1600 * m, 146 * m, ahead: false),
      isFalse,
    );
  });
  test('after a jump the actual centre leads, with directional tiebreaks', () {
    final pace = ReadingPace(0, 0, step: 1, scrolling: true);
    pace.move(20, 22, 200);
    pace.focusOn(21);
    expect(pace.paused(210), isTrue);
    expect(pace.priority, [21, 22, 20]);
    expect(pace.trailing(19), isTrue);
    expect(pace.trailing(18), isFalse);
    pace.move(18, 20, 1700);
    pace.focusOn(19);
    expect(pace.priority, [19, 18, 20]);
    expect(pace.trailing(21), isTrue);
    expect(pace.trailing(17), isFalse);
    pace.focusOn(21);
    expect(pace.priority, [20, 19, 18]);
    pace.move(3, 3, 2500);
    expect(pace.priority, [3]);
  });

  test(
    'upload handoff requires both space in the window and process RSS reserve',
    () {
      const m = ReaderMemory.mib;
      expect(ReaderMemory.canOverlap(0, 146 * m, 146 * m, 620 * m), isTrue);
      expect(ReaderMemory.canOverlap(0, 146 * m, 146 * m, 1600 * m), isFalse);
      expect(
        ReaderMemory.canOverlap(630 * m, 146 * m, 146 * m, 320 * m),
        isFalse,
      );
      expect(ReaderMemory.canOverlap(0, 0, 146 * m, 320 * m), isFalse);
      expect(ReaderMemory.canOverlap(0, 146 * m, 0, 320 * m), isFalse);
      expect(ReaderMemory.canOverlap(0, 146 * m, 161 * m, 320 * m), isFalse);
    },
  );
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
      expect(upscaleTarget(config(4), 1280, 1871), (5120, 7484));
      expect(upscaleTarget(config(4), 1280, 2048), (5120, 8192));
      expect(upscaleTarget(config(4), 2048, 1280), (8192, 5120));
      expect(upscaleTarget(config(4), 1280, 2049), isNull);
      expect(upscaleTarget(config(4), 4097, 256), isNull);
      expect(upscaleTarget(config(4, hardware: false), 1280, 1871), isNull);
      expect(upscaleTarget(config(3), 1280, 2200), isNull);
      expect(upscaleTarget(config(2), 2048, 3200), isNull);
    },
  );
  test('4x window admits six 1280x1871 pages and reserves transient space', () {
    const size = 1280 * 1871 * 16 * 4;
    expect(ReaderMemory.fitsWindow(0, size), isTrue);
    expect(ReaderMemory.fitsWindow(size, size), isTrue);
    expect(ReaderMemory.fitsWindow(2 * size, size), isTrue);
    expect(ReaderMemory.fitsWindow(5 * size, size), isTrue);
    expect(ReaderMemory.fitsWindow(6 * size, size), isFalse);
    expect(
      ReaderMemory.fitsWindow(
        3 * size,
        size,
        budget: ReaderMemory.legacyWindow,
      ),
      isFalse,
    );
    expect(
      ReaderMemory.fourWindow +
          2 * ReaderMemory.fourPage +
          ReaderMemory.overhead +
          ReaderMemory.nativeCaches,
      ReaderMemory.maxWorking,
    );
    expect(
      ReaderMemory.fitsWindow(ReaderMemory.fourPage, ReaderMemory.fourPage),
      isTrue,
    );
    expect(ReaderMemory.fitsWindow(0, ReaderMemory.fourPage + 4), isFalse);
    expect(
      ReaderMemory.fitsWindow(2 * ReaderMemory.normal, ReaderMemory.normal),
      isTrue,
    );
  });
  test('protect large pages and stop prefetch before visible processing', () {
    const size = 1280 * 1871 * 16 * 4;
    const mib = ReaderMemory.mib;
    expect(ReaderMemory.hasRoom(ReaderMemory.normal, 0, ahead: true), isTrue);
    expect(ReaderMemory.hasRoom(size, 0, ahead: false), isFalse);
    expect(ReaderMemory.hasRoom(size, 900 * mib, ahead: false), isFalse);
    expect(ReaderMemory.hasRoom(size, 1024 * mib, ahead: false), isTrue);
    expect(ReaderMemory.hasRoom(size, 1024 * mib, ahead: true), isFalse);
    expect(ReaderMemory.hasRoom(size, 1300 * mib, ahead: true), isTrue);
  });
  test('a rejected prefetch does not block a newly visible page', () {
    final gate = ReaderMemory();
    const large = 1280 * 1871 * 4 * 4 * 4;
    gate.pressure(10, ahead: true);
    expect(gate.prefetchDelay(20), 14990);
    expect(gate.deferVisible(20, large), isFalse);
    gate.pressure(30, ahead: false);
    expect(gate.deferVisible(40, large), isTrue);
    expect(gate.deferVisible(40, ReaderMemory.normal), isFalse);
    expect(gate.deferVisible(40, ReaderMemory.normal, hybrid: true), isTrue);
    expect(
      ReaderMemory.hasRoom(ReaderMemory.normal, 0, ahead: false, hybrid: true),
      isFalse,
    );
    expect(
      gate.deferVisible(15030, ReaderMemory.normal, hybrid: true),
      isFalse,
    );
    expect(gate.prefetchDelay(15029), 1);
    expect(gate.prefetchDelay(15030), 0);
    expect(gate.deferVisible(15030, large), isFalse);
  });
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
  test('timings distinguish 2x reuse, 4x R8 reuse and a full model pass', () {
    final trace = PageTrace(22, 4, false)..queueUs = 391919;
    trace.native([
      1,
      198446,
      104935,
      48,
      1,
      0,
      2,
      0,
      89064,
      0,
      1234,
      103,
      379,
      1,
    ]);
    expect(trace.breakdown, contains('CuNNy 4×24'));
    expect(trace.breakdown, contains('排队 391.9 ms'));
    expect(trace.breakdown, contains('SGSR 89.1 ms'));
    trace.native([1, 77177, 0, 0, 0, 0, 1, 0, 77071, 1, 1234, 0, 0, 2]);
    expect(trace.breakdown, contains('2× RGBA 缓存命中'));
    expect(trace.breakdown, contains('NIS 77.1 ms'));
    trace.native([1, 53553, 0, 0, 0, 0, 1, 1, 0, 2, 1234, 0, 0, 0]);
    expect(trace.engine, 'Cache');
    expect(trace.breakdown, contains('4× R8 缓存命中'));
    expect(trace.breakdown, isNot(contains('NIS')));
    expect(trace.breakdown, isNot(contains('首段')));
  });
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
