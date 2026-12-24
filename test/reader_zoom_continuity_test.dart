import 'dart:convert';
import 'dart:ui' as ui;
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jasmine/configs/reader_zoom_scale.dart';
import 'package:jasmine/screens/components/images.dart';
import 'package:jasmine/screens/components/reader_zoom_list.dart';
import 'package:jasmine/screens/components/reader_wheel.dart';
import 'package:zoomable_positioned_list/zoomable_positioned_list.dart';

class _TestFrames extends ImageStreamCompleter {
  void publish(int factor) {
    final rec = ui.PictureRecorder();
    Canvas(rec)
      ..scale(factor.toDouble())
      ..drawColor(Colors.black, BlendMode.src)
      ..drawRect(
        const Rect.fromLTWH(4, 3, 16, 20),
        Paint()..color = Colors.white,
      );
    final picture = rec.endRecording();
    setImage(
      ImageInfo(
        image: picture.toImageSync(48 * factor, 48 * factor),
        scale: factor.toDouble(),
      ),
    );
    picture.dispose();
  }
}

class _Page extends PageImageProvider {
  _Page(int id) : super(id, 'sample');
  final frames = _TestFrames();
  int loads = 0;
  @override
  ImageStreamCompleter loadImage(
    PageImageProvider key,
    ImageDecoderCallback decode,
  ) {
    loads++;
    return frames;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'default pinch supports 5x, keeps double tap at 2x and honors custom limits',
    () async {
      const channel = MethodChannel('methods');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final props = <String, String>{};
      messenger.setMockMethodCallHandler(channel, (call) async {
        final request = jsonDecode(call.arguments as String);
        expect(request['method'], 'load_property');
        return jsonEncode({
          'error_message': '',
          'response_data': props[request['params']] ?? '',
        });
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await initReaderZoomScale();
      expect(readerZoomMaxScale, 8);
      expect(readerZoomDoubleTapScale, 2);
      props['readerZoomMaxScale'] = '12.5';
      await initReaderZoomScale();
      expect(readerZoomMaxScale, 12.5);
      props['readerZoomMaxScale'] = '1.5';
      await initReaderZoomScale();
      expect(readerZoomMaxScale, 1.5);
      expect(readerZoomDoubleTapScale, 1.5);
    },
  );

  for (final min in [1.0, 0.75]) {
    testWidgets(
      'pinch at minimum $min keeps the page mounted through 1x and 4x frame replacement',
      (tester) async {
        final page = _Page((min * 100).round());
        final changes = <bool>[];
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ReaderPinchGuard(
                onPinch: changes.add,
                child: ReaderZoomList(
                  scrollOffsetController: ScrollOffsetController(),
                  itemCount: 6,
                  minScale: min,
                  maxScale: defaultReaderZoomMaxScale,
                  enableDoubleTapZoom: false,
                  itemBuilder:
                      (_, i) => ReaderZoomItem(
                        onScroll: (_) {},
                        child: SizedBox(
                          height: 1100,
                          child:
                              i == 0
                                  ? ReaderPageImage(
                                    image: page,
                                    fit: BoxFit.cover,
                                  )
                                  : null,
                        ),
                      ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        page.frames.publish(1);
        await tester.pumpAndSettle();
        final frame = find.byType(RawImage);
        final element = tester.element(frame);
        final render = tester.renderObject(frame);
        final initialSize = tester.getSize(frame);
        var factor = 1;
        double checkFrame() {
          expect(element.mounted, isTrue);
          expect(tester.element(frame), same(element));
          expect(tester.renderObject(frame), same(render));
          expect(tester.getSize(frame), initialSize);
          final raw = tester.widget<RawImage>(frame);
          expect(raw.image?.width, 48 * factor);
          expect(raw.scale, factor.toDouble());
          expect(page.loads, 1);
          return render.getTransformTo(null).entry(0, 0);
        }

        expect(checkFrame(), 1);
        for (var cycle = 0; cycle < 2; cycle++) {
          final a = await tester.startGesture(
            const Offset(310, 300),
            pointer: 11,
          );
          final b = await tester.startGesture(
            const Offset(490, 300),
            pointer: 12,
          );
          double maximum = 1;
          for (final radius in [
            95,
            115,
            130,
            150,
            170,
            185,
            205,
            170,
            150,
            105,
            92,
            90,
            83,
            70,
            64,
            55,
          ]) {
            await a.moveTo(Offset(400.0 - radius, 300));
            await b.moveTo(Offset(400.0 + radius, 300));
            await tester.pump(const Duration(milliseconds: 16));
            final scale = checkFrame();
            if (scale > maximum) maximum = scale;
          }
          expect(maximum, greaterThan(1.25));
          expect(checkFrame(), closeTo(min, 0.001));
          await a.up();
          await b.up();
          await tester.pumpAndSettle();
          expect(checkFrame(), closeTo(min, 0.001));
          if (cycle == 0) {
            factor = 4;
            page.frames.publish(factor);
            await tester.pump();
            expect(checkFrame(), closeTo(min, 0.001));
          }
        }
        expect(changes, [true, false, true, false]);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await page.evict();
      },
    );
  }
  for (final (axis, reversed) in [
    (Axis.vertical, false),
    (Axis.horizontal, false),
    (Axis.horizontal, true),
  ]) {
    testWidgets('4x and 8x can reach both edges in $axis reverse=$reversed', (
      tester,
    ) async {
      const key = ValueKey('first and last');
      final scroll = ScrollOffsetController();
      final vertical = axis == Axis.vertical;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ReaderZoomList(
              scrollOffsetController: scroll,
              itemCount: 1,
              scrollDirection: axis,
              reverse: reversed,
              maxScale: defaultReaderZoomMaxScale,
              doubleTapScale: 4,
              itemBuilder:
                  (_, i) => SizedBox(
                    key: key,
                    width: vertical ? 800 : 960,
                    height: vertical ? 740 : 600,
                  ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final page = find.byKey(key);
      final render = tester.renderObject(page) as RenderBox;
      double zoom() => render.getTransformTo(null).entry(0, 0);
      Offset top() => render.localToGlobal(Offset.zero);
      Offset end() =>
          render.localToGlobal(render.size.bottomRight(Offset.zero));
      Future<void> doubleTap() async {
        await tester.tapAt(const Offset(400, 300));
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tapAt(const Offset(400, 300));
        await tester.pumpAndSettle();
      }

      await doubleTap();
      expect(zoom(), closeTo(4, 0.001));
      final a = await tester.startGesture(const Offset(360, 300), pointer: 21);
      final b = await tester.startGesture(const Offset(440, 300), pointer: 22);
      for (final r in [50, 75, 100, 180, 255]) {
        await a.moveTo(Offset(400.0 - r, 300));
        await b.moveTo(Offset(400.0 + r, 300));
        await tester.pump();
      }
      await a.up();
      await b.up();
      await tester.pumpAndSettle();
      expect(zoom(), closeTo(8, 0.001));
      for (final sign in [1.0, -1.0, 1.0]) {
        await tester.dragFrom(
          const Offset(400, 300),
          Offset(10000 * sign, 10000 * sign),
        );
        await tester.pumpAndSettle();
        final where = sign > 0 ? top() : end();
        final goal = sign > 0 ? Offset.zero : const Offset(800, 600);
        expect(where.dx, closeTo(goal.dx, 0.01));
        expect(where.dy, closeTo(goal.dy, 0.01));
        expect(
          scroll.offset,
          inInclusiveRange(scroll.minScrollExtent!, scroll.maxScrollExtent),
        );
        expect(zoom(), closeTo(8, 0.001));
      }
      await doubleTap();
      expect(zoom(), closeTo(1, 0.001));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('single finger scrolling at 1x remains native', (tester) async {
    final scroll = ScrollOffsetController();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ReaderZoomList(
            scrollOffsetController: scroll,
            itemCount: 10,
            maxScale: defaultReaderZoomMaxScale,
            itemBuilder: (_, i) => const SizedBox(height: 900),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.dragFrom(const Offset(200, 450), const Offset(0, -175));
    await tester.pumpAndSettle();
    expect(scroll.offset, greaterThan(100));
  });
}
