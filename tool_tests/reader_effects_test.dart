import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:jasmine/configs/content_convert.dart';
import 'package:jasmine/configs/image_upscale.dart';
import 'package:jasmine/configs/page_acceleration.dart';
import 'package:jasmine/configs/upscale_bitmap.dart';
import 'package:jasmine/configs/page_trace.dart';
import 'package:jasmine/screens/components/images.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final props = <String, String>{};
  final bridge = Platform.environment['JASMINE_TEST_BRIDGE_BINARY'];
  const channel = MethodChannel('methods');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() {
    messenger.setMockMethodCallHandler(channel, (call) async {
      final request = jsonDecode(call.arguments as String);
      expect(request['method'], 'load_property');
      return jsonEncode({
        'error_message': '',
        'response_data': props[request['params']] ?? '',
      });
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  test(
    'desktop builds reject acceleration and release cached probe state',
    () async {
      final report = await readerAcceleration(1, action: 1);
      expect(report['enabled'], isFalse);
      expect(report['backend'], 'CPU');
      expect(await readerAcceleration(1), report);
      expect(await readerAcceleration(1, action: 2), isEmpty);
    },
    skip: bridge == null,
  );

  test(
    'OpenCC display conversion uses the native dictionary in both directions',
    () async {
      expect(supportsContentConversion, isTrue);
      for (final entry in [
        ('s2t', '漫画和理发', '漫畫和理髮'),
        ('t2s', '漫畫和理髮', '漫画和理发'),
        ('off', '漫畫', '漫畫'),
      ]) {
        props['contentConvertMode'] = entry.$1;
        await initContentConvert();
        expect(ccConvert(entry.$2), entry.$3);
        expect(ccConvert('A\u0000漫画'), 'A\u0000漫画');
      }
    },
    skip: bridge == null,
  );

  test(
    'gallery publishes original then neural 2x, preserves the source and keys',
    () async {
      expect(supportsImageUpscale, isTrue);
      final folder = Directory('.tmp').createTempSync('page-test-');
      final file = File(folder.path + '/test.png');
      addTearDown(() => folder.deleteSync(recursive: true));
      final rec = ui.PictureRecorder();
      Canvas(rec)
        ..drawColor(Colors.white, BlendMode.src)
        ..drawRect(
          const Rect.fromLTWH(0, 0, 16, 16),
          Paint()..color = Colors.black,
        );
      final picture = rec.endRecording();
      final img = await picture.toImage(32, 16);
      picture.dispose();
      final png =
          (await img.toByteData(
            format: ui.ImageByteFormat.png,
          ))!.buffer.asUint8List();
      img.dispose();
      file.writeAsBytesSync(png);
      final original = PageImageProvider(1, 'a', path: file.path);
      props.addAll({
        'imageUpscaleMode': 'always',
        'imageUpscaleType': 'anime4k',
        'imageUpscaleParam': 's',
      });
      await initImageUpscale();
      final page = PageImageProvider(1, 'a', path: file.path);
      expect(page, isNot(equals(original)));
      expect(upscaleTarget(page.config!, 10000, 10000), isNull);
      final stream = page.resolve(ImageConfiguration.empty);
      final widths = <int>[];
      final done = Completer<void>();
      final listener = ImageStreamListener(
        (info, _) {
          widths.add(info.image.width);
          expect(info.image.width / info.scale, 32);
          info.dispose();
          if (widths.length == 2) done.complete();
        },
        onError: (e, st) {
          done.completeError(e, st);
        },
      );
      stream.addListener(listener);
      try {
        await done.future.timeout(const Duration(seconds: 12));
        expect(widths, [32, 64]);
        expect(file.readAsBytesSync(), png);
      } finally {
        stream.removeListener(listener);
        await page.evict();
      }
      props['imageUpscaleMode'] = 'off';
      await initImageUpscale();
      expect(PageImageProvider(1, 'a'), original);
    },
    skip: bridge == null,
  );

  test(
    'a multiframe codec keeps its frames without neural replacements',
    () async {
      props['imageUpscaleMode'] = 'always';
      await initImageUpscale();
      final folder = Directory('.tmp').createTempSync('page-motion-');
      addTearDown(() => folder.deleteSync(recursive: true));
      final source = img.Image(width: 16, height: 16);
      source.clear(img.ColorRgb8(255, 255, 255));
      source.frameDuration = 40;
      source.addFrame(img.Image(width: 16, height: 16)..frameDuration = 40);
      final file = File(folder.path + '/animated.gif')
        ..writeAsBytesSync(img.encodeGif(source));
      final page = PageImageProvider(2, 'animated', path: file.path);
      final stream = page.resolve(ImageConfiguration.empty);
      final widths = <int>[];
      final done = Completer<void>();
      final listener = ImageStreamListener(
        (info, _) {
          widths.add(info.image.width);
          info.dispose();
          if (widths.length == 2) done.complete();
        },
        onError: (e, st) {
          done.completeError(e, st);
        },
      );
      stream.addListener(listener);
      try {
        for (var i = 0; i < 50 && !done.isCompleted; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 15));
          final now = Duration(milliseconds: i * 50);
          TestWidgetsFlutterBinding.instance.handleBeginFrame(now);
          TestWidgetsFlutterBinding.instance.handleDrawFrame();
        }
        await done.future.timeout(const Duration(seconds: 2));
        expect(widths, [16, 16]);
      } finally {
        stream.removeListener(listener);
        await page.evict();
      }
    },
    skip: bridge == null,
  );
  test(
    'reader preserves the original during pinch and serves pinned 4x frames',
    () async {
      final folder = Directory('.tmp').createTempSync('schedule-');
      final file = File('${folder.path}/test.png');
      addTearDown(() => folder.deleteSync(recursive: true));
      final original = img.Image(width: 35, height: 37)
        ..clear(img.ColorRgb8(140, 140, 140));
      file.writeAsBytesSync(img.encodePng(original));
      var loads = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        final req = jsonDecode(call.arguments as String);
        if (req['method'] == 'jm_page_image') {
          loads++;
          return jsonEncode({'error_message': '', 'response_data': file.path});
        }
        return jsonEncode({
          'error_message': '',
          'response_data': props[req['params']] ?? '',
        });
      });
      props.addAll({
        'imageUpscaleMode': 'always',
        'imageUpscaleType': 'artcnn',
        'imageUpscaleParam': 'c4f16',
        'imageUpscaleHardware': 'auto',
        'imageUpscaleFactor': '4',
      });
      await initImageUpscale();
      expect(currentUpscale!.hardware, true);
      final session = ReaderEnhancement(
        761,
        ['first', 'next', 'third'],
        0,
        scrolling: true,
        spread: false,
      );
      session.scrub(true);
      final page = PageImageProvider(761, 'first', path: file.path);
      final stream = page.resolve(ImageConfiguration.empty);
      final widths = <int>[];
      final logicalWidths = <double>[];
      final listener = ImageStreamListener((info, _) {
        widths.add(info.image.width);
        logicalWidths.add(info.image.width / info.scale);
        info.dispose();
      });
      stream.addListener(listener);
      Future<void> until(bool Function() done) async {
        for (int i = 0; i < 350 && !done(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        expect(
          done(),
          isTrue,
          reason:
              'trace: ${PageTrace.history.map((x) => [x.page, x.result, x.ahead])} loads $loads',
        );
      }

      try {
        await until(() => widths.isNotEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 110));
        expect(widths, [35]);
        expect(loads, 0);
        session.pinch(true);
        session.scrub(false);
        await Future<void>.delayed(const Duration(milliseconds: 480));
        expect(widths, [35]);
        expect(loads, 0);
        session.pinch(false);
        await until(() => widths.length == 2);
        expect(widths, [35, 140]);
        expect(logicalWidths, [35.0, 35.0]);
        await until(
          () => PageTrace.history.any(
            (x) => x.page == 2 && x.ahead && x.result == 'ok',
          ),
        );
        final next = PageImageProvider(761, 'next', path: file.path);
        session.view(1, 1);
        final nextStream = next.resolve(ImageConfiguration.empty);
        final nextWidths = <int>[];
        final consume = ImageStreamListener((info, _) {
          nextWidths.add(info.image.width);
          info.dispose();
        });
        nextStream.addListener(consume);
        expect(nextWidths, [140]);
        expect(loads, 1);
        expect(PageTrace.history.where((x) => x.page == 2), hasLength(1));
        session.didHaveMemoryPressure();
        // A visible prefetched page stays enhanced when its extra pin drops.
        expect(nextWidths, [140]);
        expect(widths.last, 35);
        session.didChangeAppLifecycleState(AppLifecycleState.paused);
        expect(nextWidths, [140, 35]);
        session.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await until(() => nextWidths.length == 3);
        expect(nextWidths, [140, 35, 140]);
        expect(loads, 1);
        nextStream.removeListener(consume);
        await next.evict();
      } finally {
        stream.removeListener(listener);
        session.dispose();
        await page.evict();
        props.clear();
        props['imageUpscaleMode'] = 'off';
        await initImageUpscale();
      }
    },
    skip: bridge == null || !snapdragonEdition,
  );
}
