import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import '../basic/methods.dart';
import 'image_upscale.dart';
import 'hybrid_reader.dart';
import 'reader_native.dart';
import 'page_trace.dart';

/// Count final RGBA bytes separately from transient decode / upload buffers.
final class ReaderMemory {
  static const mib = 1024 * 1024;
  static const normal = 96 * mib;
  static const fourPage = 160 * mib;
  // Soft, foreground-only budget for the opt-in hardware reader. These
  // are admission limits, never preallocated pools.
  static const maxWorking = 2048 * mib;
  // RGB888 holds the same number of opaque pixels as 192 MiB of RGBA.
  // Leave the 48 MiB saving unallocated as transfer headroom.
  static const nativeCaches = (144 + 192) * mib;
  static const overhead = 496 * mib;
  static const fourWindow = maxWorking - nativeCaches - overhead - 2 * fourPage;
  static const legacyWindow = 448 * mib;

  int _visibleRetry = 0;
  int _prefetchRetry = 0;

  // A speculative allocation can be refused while the next visible page
  // still fits. Do not delay that page when it reaches the viewport.
  void pressure(int now, {required bool ahead}) {
    _prefetchRetry = now + 15000;
    if (!ahead) _visibleRetry = _prefetchRetry;
  }

  bool deferVisible(int now, int bytes, {bool hybrid = false}) =>
      (hybrid || bytes > normal) && now < _visibleRetry;
  int prefetchDelay(int now) => math.max(0, _prefetchRetry - now);

  static bool extended(UpscaleConfig config) =>
      config.hardware &&
      config.type == ImageUpscaleType.artcnn &&
      config.param == 'c4f16' &&
      config.factor == 4;

  // Two jobs at most. Account for both resident results and transient copies. The
  // copied image, texture and the new result may coexist briefly.
  static bool roomForTransfer(int rss, int incoming, {required bool ahead}) =>
      rss >= 0 &&
      incoming > 0 &&
      incoming <= fourPage &&
      rss + 2 * incoming + (ahead ? 224 : 160) * mib <= maxWorking;

  static bool canOverlap(int resident, int pending, int incoming, int rss) =>
      pending > 0 &&
      incoming > 0 &&
      fitsWindow(resident + pending, incoming) &&
      resident + 2 * (pending + incoming) + nativeCaches + overhead <=
          maxWorking &&
      roomForTransfer(rss, incoming, ahead: false);

  static bool fitsWindow(
    int resident,
    int incoming, {
    int budget = fourWindow,
  }) => incoming <= fourPage && resident + incoming <= budget;

  // Above the previous 96 MiB limit, reserve room for the native output,
  // the Flutter buffer and texture upload. Be more conservative for prefetch.
  static bool hasRoom(
    int bytes,
    int headroom, {
    required bool ahead,
    bool hybrid = false,
  }) =>
      (!hybrid && bytes <= normal) ||
      headroom >= 3 * bytes + (ahead ? 768 : 512) * mib;
}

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
  final limit =
      !accelerated
          ? 6291456
          : switch (config.factor) {
            4 => ReaderMemory.fourPage ~/ 4,
            5 => 36 * ReaderMemory.mib,
            _ => ReaderMemory.normal ~/ 4,
          };
  if (x <= w || y < h || x > 5 * w || x > 16384 || y > 16384 || x * y > limit) {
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
  HybridReader.cancel(id);
  try {
    openReaderLibrary().lookupFunction<_Cancel, void Function(int)>(
      'cancel_page_job_ffi',
    )(id);
  } catch (_) {}
}

void _release(Pointer<Uint8> output, int length, bool hybrid, int descriptor) {
  if (hybrid) {
    HybridReader.free(output, length, descriptor);
    return;
  }
  openReaderLibrary().lookupFunction<_Free, void Function(Pointer<Uint8>, int)>(
    'free_page_bytes_ffi',
  )(output, length);
}

// Return ownership of the native buffer, not another 50+ MiB copy. The UI
// isolate frees it as soon as ImmutableBuffer has copied the pixels.
(int, List<int>) _scale(
  Uint8List rgba,
  String options,
  int length,
  int id,
  int key,
  bool nis,
  SendPort? started,
) {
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
  bool hybrid = false;
  int descriptor = 0;
  try {
    src.asTypedList(rgba.length).setAll(0, rgba);
    List<int>? report;
    if (key != 0 && HybridReader.available) {
      final cfg = jsonDecode(options) as Map<String, dynamic>;
      // Release one scheduling slot once the first worker has its pixels
      // ready. Keep the next job behind it at the NPU and publish in order.
      started?.send(null);
      final res = HybridReader.run(
        src,
        cfg['width'] as int,
        cfg['height'] as int,
        (cfg['targetWidth'] as int) ~/ (cfg['width'] as int),
        nis,
        id,
        key,
      );
      if (res.$2[5] == 1 || PageTexture.isTexture(res.$2[14])) {
        return (0, res.$2);
      }
      output = res.$1;
      if (output != nullptr) {
        hybrid = true;
        descriptor = res.$2[14];
        report = res.$2;
      }
    }
    if (!hybrid) {
      output = scale(src, rgba.length, opts, id, stats);
      report = stats.asTypedList(6).toList();
    }
    if (output == nullptr) return (0, report!);
    final bytes = output.asTypedList(length);
    if (rgbaUnusable(rgba, bytes)) return (0, report!);
    if (!hybrid) {
      for (var i = 3; i < length; i += 4) {
        final a = bytes[i];
        if (a != 255) {
          for (var c = i - 3; c < i; c++) {
            bytes[c] = (bytes[c] * a + 127) ~/ 255;
          }
        }
      }
    }
    final address = output.address;
    output = nullptr;
    return (address, report!);
  } finally {
    if (output != nullptr) _release(output, length, hybrid, descriptor);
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
  int key,
  bool nis,
  SendPort? started,
) => Isolate.run(() => _scale(pixels, options, length, id, key, nis, started));

// A cache-only miss must still run the normal path. A hit never reads
// the original texture back, and uses the session-scoped key plus dimensions.
Future<(int, List<int>)> _restore(int w, int h, int id, int key) =>
    Isolate.run(() {
      final result = HybridReader.run(nullptr, w, h, 4, false, id, key);
      return (result.$1.address, result.$2);
    });

Future<ui.ImmutableBuffer> _copy(
  Pointer<Uint8> raw,
  int length,
  int descriptor,
  PageTrace trace,
) async {
  if (descriptor > 0) {
    try {
      final buffer = await ui.ImmutableBuffer.fromFilePath(
        '/proc/self/fd/${descriptor - 1}',
      );
      if (buffer.length == length) {
        trace.mapped = true;
        return buffer;
      }
      buffer.dispose();
    } catch (_) {
      // Some Android builds restrict opening a process-owned descriptor.
    }
  }
  return ui.ImmutableBuffer.fromUint8List(raw.asTypedList(length));
}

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
  final availableSlot = Completer<void>();
  final previous = _tail;
  _tail = availableSlot.future;
  PageTexture? surface;
  Future<void>? allocation;
  final job = previous
      .then<ui.Image?>((_) async {
        if (!active()) return null;
        final bytes = x * y * 4;
        if (ReaderMemory.extended(config) &&
            (bytes > ReaderMemory.normal || HybridReader.available)) {
          final available = await methods.androidReaderHeadroom();
          if (!active()) return null;
          if (!ReaderMemory.hasRoom(
            bytes,
            available,
            ahead: trace.ahead,
            hybrid: HybridReader.available,
          )) {
            trace.result = 'pressure';
            return null;
          }
        }
        trace.queueUs = trace.clock.elapsedMicroseconds + trace.backlogUs;
        if (HybridReader.available) trace.rssBefore = ProcessInfo.currentRss;
        if (ReaderMemory.extended(config) &&
            HybridReader.available &&
            !ReaderMemory.roomForTransfer(
              trace.rssBefore,
              bytes,
              ahead: trace.ahead,
            )) {
          // An earlier texture may be released just after the previous
          // frame. Give it two frames before falling back to the original.
          await Future<void>.delayed(const Duration(milliseconds: 36));
          if (!active()) return null;
          trace.rssBefore = ProcessInfo.currentRss;
          if (!ReaderMemory.roomForTransfer(
            trace.rssBefore,
            bytes,
            ahead: trace.ahead,
          )) {
            trace.result = 'pressure';
            return null;
          }
          trace.queueUs = trace.clock.elapsedMicroseconds + trace.backlogUs;
        }
        if (trace.cacheKey != 0 &&
            ReaderMemory.extended(config) &&
            HybridReader.available &&
            bytes >= 16 * ReaderMemory.mib) {
          final reserve = Stopwatch()..start();
          // The 2x graph and Android producer can run independently.
          // Cache replays need the output immediately, so keep them ordered.
          final overlap =
              !trace.replay && HybridReader.preparing(trace.id, true);
          allocation = PageTexture.reserve(trace.id, x, y)
              .then<void>((value) {
                surface = value;
                trace.surfaceUs = reserve.elapsedMicroseconds;
              })
              .whenComplete(() {
                if (overlap) HybridReader.preparing(trace.id, false);
              });
          if (!overlap) await allocation;
          if (!active()) return null;
        }
        final work = Stopwatch()..start();
        (int, List<int>)? cached;
        if (trace.replay &&
            trace.cacheKey != 0 &&
            config.factor == 4 &&
            HybridReader.available) {
          final restore = await _restore(w, h, trace.id, trace.cacheKey);
          if (restore.$1 != 0 ||
              restore.$2[5] == 1 ||
              (restore.$2.length > 14 &&
                  PageTexture.isTexture(restore.$2[14]))) {
            cached = restore;
          }
        }
        if (cached == null) {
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
          trace.readUs = work.elapsedMicroseconds;
          RawReceivePort? signal;
          if (trace.onUpload != null && trace.previousUpload == null) {
            signal = RawReceivePort((_) {
              final next = trace.onUpload;
              if (next == null || availableSlot.isCompleted || !active()) {
                return;
              }
              trace.onUpload = null;
              availableSlot.complete();
              next();
            });
          }
          try {
            cached = await _work(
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
              config.hardware &&
                      config.type == ImageUpscaleType.artcnn &&
                      config.param == 'c4f16' &&
                      (config.factor == 4 || config.factor == 2)
                  ? trace.cacheKey
                  : 0,
              trace.preferNis,
              signal?.sendPort,
            );
          } finally {
            signal?.close();
          }
        }
        trace.workerUs = work.elapsedMicroseconds - trace.readUs;
        if (cached.$2.length > 14 && PageTexture.isTexture(cached.$2[14])) {
          trace.native(cached.$2);
          if (allocation != null) await allocation;
          if (!active() || surface == null) return null;
          if (trace.previousUpload != null) await trace.waitForPrevious();
          if (!active()) return null;
          final publish = Stopwatch()..start();
          if (await surface!.publish()) {
            trace.uploadUs = publish.elapsedMicroseconds;
            trace.rssAfter = ProcessInfo.currentRss;
            trace.external = true;
            trace.gpuShared = cached.$2[14] == PageTexture.gpuPosted;
            surface!.gpuShared = trace.gpuShared;
            trace.texture = surface;
            surface = null;
            return null;
          }
          // An unconsumed image can always be dropped. Retry from the 2x
          // or R8 cache without registering another window.
          await surface!.close();
          surface = null;
          if (!active()) return null;
          cached = await _restore(w, h, trace.id, trace.cacheKey);
          if (cached.$1 == 0) {
            trace.result = 'unavailable';
            return null;
          }
        }
        final (address, report) = cached;
        final raw = Pointer<Uint8>.fromAddress(address);
        final descriptor = report.length > 14 ? report[14] : 0;
        final transfer = Stopwatch()..start();
        final ui.ImmutableBuffer buffer;
        try {
          trace.native(report);
          if (address == 0 || !active()) return null;
          if (descriptor > 0 && trace.onUpload != null) {
            // The native producer has already relinquished its resident
            // mapping. Let the next visible job prepare during the async copy.
            final early = trace.onUpload!;
            trace.onUpload = null;
            availableSlot.complete();
            early();
          }
          if (trace.deferCopy) {
            await trace.waitForPrevious();
            if (!active()) return null;
            transfer.reset();
          }
          buffer = await _copy(raw, bytes, descriptor, trace);
        } finally {
          if (address != 0) _release(raw, bytes, report.length > 6, descriptor);
        }
        try {
          trace.copyUs = transfer.elapsedMicroseconds;
          if (!active()) return null;
          // Focus and paired prefetch can copy early. All transfers still
          // create textures in order, with a single wait per page.
          if (trace.previousUpload != null) {
            await trace.waitForPrevious();
            if (!active()) return null;
          }
          transfer.reset();
          if (trace.onUpload != null && report.length > 14) {
            // Only hand off the next job after freeing its predecessor's
            // full-sized output, while the engine instantiates the texture.
            availableSlot.complete();
            trace.onUpload!();
            trace.onUpload = null;
          }
          final desc = ui.ImageDescriptor.raw(
            buffer,
            width: x,
            height: y,
            pixelFormat: ui.PixelFormat.rgba8888,
          );
          try {
            final codec = await desc.instantiateCodec();
            try {
              final out = (await codec.getNextFrame()).image;
              trace.uploadUs = transfer.elapsedMicroseconds;
              if (HybridReader.available) {
                trace.rssAfter = ProcessInfo.currentRss;
              }
              return out;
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
  return job.whenComplete(() async {
    if (allocation != null) await allocation;
    final unused = surface;
    if (unused != null) unawaited(unused.close());
    if (!availableSlot.isCompleted) availableSlot.complete();
  });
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
