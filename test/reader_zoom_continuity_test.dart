import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jasmine/screens/components/images.dart';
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
                child: ZoomablePositionedList.builder(
                  itemCount: 6,
                  minScale: min,
                  maxScale: 2,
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
}
