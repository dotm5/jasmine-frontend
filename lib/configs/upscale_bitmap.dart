import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import 'image_upscale.dart';
import 'reader_native.dart';

/// Reject oversized pages before reading pixels back from the GPU. Rust
/// independently checks both final and intermediate tensor dimensions.
(int, int)? upscaleTarget(UpscaleConfig config, int w, int h) {
  if (w <= 0 || h <= 0 || config.mode == ImageUpscaleMode.off) return null;
  final short = math.min(config.screenW, config.screenH);
  final long = math.max(config.screenW, config.screenH);
  if ((config.mode == ImageUpscaleMode.screenWidth &&
          w * 100 >= short * config.threshold) ||
      (config.mode == ImageUpscaleMode.screenHeight &&
          h * 100 >= long * config.threshold)) {
    return null;
  }
  final x =
      config.factor == 0 ? math.min(config.screenW, w * 5) : w * config.factor;
  final y = (x * h / w).round();
  if (x <= w ||
      y < h ||
      x > 5 * w ||
      x > 16384 ||
      y > 16384 ||
      x * y > 6291456) {
    return null;
  }
  if (config.type != ImageUpscaleType.fsr1 &&
      config.type != ImageUpscaleType.lanczos3) {
    var pass = 2;
    while (w * pass < x || h * pass < y) {
      pass *= 2;
    }
    if (w * h * pass * pass > 6291456) return null;
  }
  return (x, y);
}

typedef _Scale =
    Pointer<Uint8> Function(Pointer<Uint8>, UintPtr, Pointer<Utf8>);
typedef _Free = Void Function(Pointer<Uint8>, UintPtr);

Uint8List? _scale(Uint8List rgba, String options, int length) {
  final lib = openReaderLibrary();
  final scale = lib.lookupFunction<
    _Scale,
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Utf8>)
  >('upscale_page_rgba_ffi');
  final free = lib.lookupFunction<_Free, void Function(Pointer<Uint8>, int)>(
    'free_page_bytes_ffi',
  );
  final src = malloc<Uint8>(rgba.length);
  final opts = options.toNativeUtf8();
  try {
    src.asTypedList(rgba.length).setAll(0, rgba);
    final output = scale(src, rgba.length, opts);
    if (output == nullptr) return null;
    try {
      final bytes = output.asTypedList(length);
      if (rgbaUnusable(rgba, bytes)) return null;
      // Flutter's raw rgba8888 codec expects premultiplied alpha.
      for (var i = 0; i < length; i += 4) {
        final a = bytes[i + 3];
        if (a != 255) {
          for (var c = i; c < i + 3; c++) {
            bytes[c] = (bytes[c] * a + 127) ~/ 255;
          }
        }
      }
      return Uint8List.fromList(bytes);
    } finally {
      free(output, length);
    }
  } finally {
    malloc.free(src);
    malloc.free(opts);
  }
}

// Keep the isolate closure free of ui.Image, widget and callback references.
Future<Uint8List?> _work(Uint8List pixels, String options, int length) =>
    Isolate.run(() => _scale(pixels, options, length));

Future<void> _tail = Future.value();

/// Queue a borrowed image, skip obsolete work before allocating any buffers.
/// Only the active job holds a clone. Errors never replace a readable page.
Future<ui.Image?> enhancePage(
  ui.Image image,
  UpscaleConfig config,
  bool Function() active,
) {
  final w = image.width, h = image.height;
  final target = upscaleTarget(config, w, h);
  if (target == null) return Future.value(null);
  final (x, y) = target;
  final job = _tail
      .then<ui.Image?>((_) async {
        if (!active()) return null;
        final clone = image.clone();
        final ByteData? data;
        try {
          data = await clone.toByteData(
            format: ui.ImageByteFormat.rawStraightRgba,
          );
        } finally {
          clone.dispose();
        }
        if (data == null || !active()) return null;
        final bytes = await _work(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
          jsonEncode({
            'width': w,
            'height': h,
            'targetWidth': x,
            'targetHeight': y,
            'method': config.type.name,
            'param': config.param,
            'threads': config.threads,
            'hardware': config.hardware,
          }),
          x * y * 4,
        );
        if (bytes == null || !active()) return null;
        final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
        try {
          final desc = ui.ImageDescriptor.raw(
            buffer,
            width: x,
            height: y,
            pixelFormat: ui.PixelFormat.rgba8888,
          );
          try {
            final codec = await desc.instantiateCodec();
            try {
              return (await codec.getNextFrame()).image;
            } finally {
              codec.dispose();
            }
          } finally {
            desc.dispose();
          }
        } finally {
          buffer.dispose();
        }
      })
      .catchError((Object e) {
        debugPrint('Page enhancement skipped: $e');
        return null;
      });
  _tail = job.then<void>((_) {});
  return job;
}

/// 原图有内容，结果却接近全黑或全透明。这种结果不能拿去显示。
bool rgbaUnusable(Uint8List src, Uint8List out) {
  final source = _sample(src);
  final result = _sample(out);
  if (source.alpha > 200 && result.alpha < 16) return true;
  if (source.rgb > 12 && result.rgb < 4) return true;
  return false;
}

({int rgb, int alpha}) _sample(Uint8List rgba) {
  final pixels = rgba.length ~/ 4;
  if (pixels == 0) return (rgb: 0, alpha: 0);
  final step = pixels < 64 ? 1 : pixels ~/ 64;
  var rgb = 0;
  var alpha = 0;
  var count = 0;
  for (var i = 0; i + 3 < rgba.length; i += 4 * step) {
    rgb += rgba[i] + rgba[i + 1] + rgba[i + 2];
    alpha += rgba[i + 3];
    count++;
  }
  if (count == 0) return (rgb: 0, alpha: 0);
  return (rgb: rgb ~/ count, alpha: alpha ~/ count);
}
