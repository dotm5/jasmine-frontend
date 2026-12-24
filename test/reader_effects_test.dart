import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jasmine/configs/image_upscale.dart';
import 'package:jasmine/configs/page_acceleration.dart';
import 'package:jasmine/configs/surface_appearance.dart';
import 'package:jasmine/configs/upscale_bitmap.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('hardware report distinguishes HTP from GPU and rejected devices', () {
    final result = <String, dynamic>{
      'enabled': true,
      'name': 'test',
      'cpuUs': 29000,
      'deviceUs': 980,
      'psnr': 57.3,
      'initMs': 430,
      'lastPageUs': 86000,
    };
    expect(
      accelerationSummary({...result, 'backend': 'QNN HTP'}),
      contains('骁龙 NPU'),
    );
    final gpu = accelerationSummary({...result, 'backend': 'OpenCL'});
    expect(gpu, contains('GPU · OpenCL'));
    expect(gpu, isNot(contains('NPU')));
    expect(gpu, contains('86.00 ms'));
    final fallback = accelerationSummary({
      'enabled': false,
      'attempts': [
        {'reason': 'quality'},
      ],
    });
    expect(fallback, contains('当前使用 CPU'));
    expect(fallback, contains('差异过大'));
  });
  UpscaleConfig config(
    ImageUpscaleMode mode, {
    int factor = 2,
    ImageUpscaleType type = ImageUpscaleType.anime4k,
  }) => (
    mode: mode,
    threshold: 50,
    type: type,
    param: 's',
    factor: factor,
    threads: 1,
    hardware: false,
    screenW: 1800,
    screenH: 1080,
  );

  test(
    'landscape reference is the short side for width and long side for height',
    () {
      final byWidth = config(ImageUpscaleMode.screenWidth);
      final byHeight = config(ImageUpscaleMode.screenHeight);
      expect(upscaleTarget(byWidth, 539, 800), (1078, 1600));
      expect(upscaleTarget(byWidth, 540, 800), isNull);
      expect(upscaleTarget(byHeight, 540, 899), (1080, 1798));
      expect(upscaleTarget(byHeight, 540, 900), isNull);
      expect(upscaleTarget(config(ImageUpscaleMode.off), 320, 240), isNull);
    },
  );

  test(
    'screen fitting never shrinks or allocates an oversized intermediate',
    () {
      final fit = config(
        ImageUpscaleMode.always,
        factor: 0,
        type: ImageUpscaleType.lanczos3,
      );
      expect(upscaleTarget(fit, 900, 450), (1800, 900));
      expect(upscaleTarget(fit, 1900, 950), isNull);
      expect(
        upscaleTarget(config(ImageUpscaleMode.always, factor: 3), 600, 900),
        isNull,
      );
      expect(
        upscaleTarget(
          config(
            ImageUpscaleMode.always,
            factor: 3,
            type: ImageUpscaleType.fsr1,
          ),
          600,
          900,
        ),
        (1800, 2700),
      );
    },
  );

  test(
    'Material is default, saved glass and legacy density survive an upgrade',
    () async {
      final props = <String, String>{};
      const channel = MethodChannel('methods');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        final request = jsonDecode(call.arguments as String);
        return jsonEncode({
          'error_message': '',
          'response_data': props[request['params']] ?? '',
        });
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await initSurfaceAppearance();
      expect(surfaceAppearance.value.isLiquidGlass, isFalse);
      props['liquidGlassTransmission'] = '0.65';
      await initSurfaceAppearance();
      expect(surfaceAppearance.value.isLiquidGlass, isTrue);
      expect(surfaceAppearance.value.glassTransmission, .65);
      props['surfaceAppearanceMode'] = 'material3';
      await initSurfaceAppearance();
      expect(surfaceAppearance.value.isLiquidGlass, isFalse);
      props['surfaceAppearanceMode'] = 'liquid_glass';
      await initSurfaceAppearance();
      expect(surfaceAppearance.value.isLiquidGlass, isTrue);
    },
  );
}
