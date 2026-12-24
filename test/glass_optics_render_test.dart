import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('resting lens disperses a grey ramp only along its local rim', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final program = await ui.FragmentProgram.fromAsset(
        'shaders/hot_glass_backdrop.frag',
      );
      // An off-centre control in a larger render pass. The ramp makes a
      // change in sample position measurable without platform-specific goldens.
      const rect = ui.Rect.fromLTWH(0, 0, 240, 160);
      final scene = ui.PictureRecorder();
      ui.Canvas(scene).drawRect(
        rect,
        ui.Paint()
          ..shader = ui.Gradient.linear(
            const ui.Offset(0, 30),
            const ui.Offset(0, 50),
            [const ui.Color(0xff000000), const ui.Color(0xffffffff)],
          ),
      );
      final picture = scene.endRecording();
      final texture = await picture.toImage(240, 160);
      for (final (dispersion, dark) in [(0.0, 0.0), (2.2, 0.0), (2.2, 1.0)]) {
        final shader = program.fragmentShader();
        final values = <double>[
          240,
          160,
          54,
          32,
          160,
          80,
          32,
          32,
          32,
          32,
          0,
          1,
          12,
          dispersion,
          0,
          .5,
          .5,
          0,
          dark,
          .58,
        ];
        for (var i = 0; i < values.length; i++) {
          shader.setFloat(i, values[i]);
        }
        shader.setImageSampler(0, texture);
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder).drawRect(rect, ui.Paint()..shader = shader);
        final result = recorder.endRecording();
        final image = await result.toImage(240, 160);
        final pixels =
            (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
        int channel(int y, int c) => pixels.getUint8((y * 240 + 134) * 4 + c);
        expect(
          channel(33, 1),
          greaterThan(65),
          reason: 'Refraction bends into the lens',
        );
        expect(
          channel(33, 2) - channel(33, 0),
          dispersion == 0 ? equals(0) : greaterThan(1),
        );
        for (var i = 0; i < 3; i++) {
          expect(
            channel(72, i),
            dark == 0 ? equals(255) : lessThan(150),
            reason: 'Bright artwork under light labels is attenuated locally',
          );
        }
        expect(channel(72, 3), 255);
        image.dispose();
        result.dispose();
        shader.dispose();
      }
      texture.dispose();
      picture.dispose();
    });
  });

  testWidgets('glass optics keep local geometry at different pixel densities', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final program = await ui.FragmentProgram.fromAsset(
        'shaders/hot_glass.frag',
      );
      for (final ratio in [1, 3]) {
        final shader = program.fragmentShader();
        final values = <double>[
          300,
          80,
          0,
          .5,
          .5,
          0,
          28,
          28,
          28,
          28,
          1.25,
          0,
          0,
          -.78,
          -.62,
        ];
        for (var i = 0; i < values.length; i++) {
          shader.setFloat(i, values[i]);
        }
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder)..scale(ratio.toDouble());
        canvas.drawRect(
          const ui.Rect.fromLTWH(0, 0, 300, 80),
          ui.Paint()..shader = shader,
        );
        final picture = recorder.endRecording();
        final image = await picture.toImage(300 * ratio, 80 * ratio);
        final pixels =
            (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
        int alpha(int x, int y) =>
            pixels.getUint8(((y * ratio) * 300 * ratio + x * ratio) * 4 + 3);
        expect(
          alpha(150, 40),
          lessThan(4),
          reason: 'No painted reflection stripe through the centre',
        );
        expect(
          alpha(150, 2),
          greaterThan(alpha(150, 77)),
          reason: 'Highlight faces the shared upper light',
        );
        for (var i = 0; i < pixels.lengthInBytes; i += 4) {
          final a = pixels.getUint8(i + 3);
          expect(pixels.getUint8(i), lessThanOrEqualTo(a));
          expect(pixels.getUint8(i + 1), lessThanOrEqualTo(a));
          expect(pixels.getUint8(i + 2), lessThanOrEqualTo(a));
        }
        final dir = Directory('.tmp/glass-audit')..createSync(recursive: true);
        File('${dir.path}/optics-${ratio}x.png').writeAsBytesSync(
          (await image.toByteData(
            format: ui.ImageByteFormat.png,
          ))!.buffer.asUint8List(),
        );
        image.dispose();
        picture.dispose();
        shader.dispose();
      }
    });
  });
}
