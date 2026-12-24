import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import 'image_upscale.dart';
import 'reader_native.dart';
import 'page_trace.dart';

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
  final accelerated =
      config.hardware &&
      config.type == ImageUpscaleType.artcnn &&
      config.param == 'c4f16' &&
      config.factor >= 2 &&
      config.factor <= 5 &&
      w >= 128 &&
      h >= 128;
  if (x <= w ||
      y < h ||
      x > 5 * w ||
      x > 16384 ||
      y > 16384 ||
      x * y >
          (accelerated
              ? (config.factor == 5 ? 36 : 24) * 1024 * 1024
              : 6291456)) {
    return null;
  }
  if (!accelerated &&
      config.type != ImageUpscaleType.fsr1 &&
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
    Pointer<Uint8> Function(
      Pointer<Uint8>,
      UintPtr,
      Pointer<Utf8>,
      Uint64,
      Pointer<Uint64>,
    );
typedef _Free = Void Function(Pointer<Uint8>, UintPtr);
typedef _Cancel = Void Function(Uint64);

void cancelEnhancement(int id) {
  try {
    openReaderLibrary().lookupFunction<_Cancel, void Function(int)>(
      'cancel_page_job_ffi',
    )(id);
  } catch (_) {}
}

void _release(Pointer<Uint8> output, int length) => openReaderLibrary()
    .lookupFunction<_Free, void Function(Pointer<Uint8>, int)>(
      'free_page_bytes_ffi',
    )(output, length);

// Return ownership of the native buffer, not another 50+ MiB copy. The UI
// isolate frees it as soon as ImmutableBuffer has copied the pixels.
(int, List<int>) _scale(Uint8List rgba, String options, int length, int id) {
  final scale = openReaderLibrary().lookupFunction<
    _Scale,
    Pointer<Uint8> Function(
      Pointer<Uint8>,
      int,
      Pointer<Utf8>,
      int,
      Pointer<Uint64>,
    )
  >('upscale_page_job_ffi');
  final src = malloc<Uint8>(rgba.length);
  final opts = options.toNativeUtf8();
  final stats = calloc<Uint64>(6);
  Pointer<Uint8> output = nullptr;
  try {
    src.asTypedList(rgba.length).setAll(0, rgba);
    output = scale(src, rgba.length, opts, id, stats);
    final report = stats.asTypedList(6).toList();
    if (output == nullptr) return (0, report);
    final bytes = output.asTypedList(length);
    if (rgbaUnusable(rgba, bytes)) return (0, report);
    for (var i = 3; i < length; i += 4) {
      final a = bytes[i];
      if (a != 255) {
        for (var c = i - 3; c < i; c++) {
          bytes[c] = (bytes[c] * a + 127) ~/ 255;
        }
      }
    }
    final address = output.address;
    output = nullptr;
    return (address, report);
  } finally {
    if (output != nullptr) _release(output, length);
    malloc.free(src);
    malloc.free(opts);
    calloc.free(stats);
  }
}

Future<(int, List<int>)> _work(
  Uint8List pixels,
  String options,
  int length,
  int id,
) => Isolate.run(() => _scale(pixels, options, length, id));

Future<void> _tail = Future.value();

/// Queue a borrowed image, skip obsolete work before allocating any buffers.
/// Only the active job holds a clone. Errors never replace a readable page.
Future<ui.Image?> enhancePage(
  ui.Image image,
  UpscaleConfig config,
  bool Function() active,
  PageTrace trace,
) {
  final w = image.width, h = image.height;
  trace.width = w;
  trace.height = h;
  final target = upscaleTarget(config, w, h);
  if (target == null) {
    trace.result =
        (config.mode == ImageUpscaleMode.screenWidth &&
                    w * 100 >=
                        math.min(config.screenW, config.screenH) *
                            config.threshold) ||
                (config.mode == ImageUpscaleMode.screenHeight &&
                    h * 100 >=
                        math.max(config.screenW, config.screenH) *
                            config.threshold)
            ? 'threshold'
            : 'limit';
    return Future.value(null);
  }
  final (x, y) = target;
  final job = _tail
      .then<ui.Image?>((_) async {
        if (!active()) return null;
        trace.queueUs = trace.clock.elapsedMicroseconds + trace.backlogUs;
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
        final (address, report) = await _work(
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
          trace.id,
        );
        final raw = Pointer<Uint8>.fromAddress(address);
        final ui.ImmutableBuffer buffer;
        try {
          trace.native(report);
          if (address == 0 || !active()) return null;
          buffer = await ui.ImmutableBuffer.fromUint8List(
            raw.asTypedList(x * y * 4),
          );
        } finally {
          if (address != 0) _release(raw, x * y * 4);
        }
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
