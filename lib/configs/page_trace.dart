import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';

typedef _Check = Int32 Function(Int32, Pointer<Utf8>, Int32);
typedef _Write = Int32 Function(Int32, Pointer<Utf8>, Pointer<Utf8>);

/// Optional, process-local diagnostics. No book IDs, filenames, URLs or titles.
class PageTrace {
  static final _android =
      Platform.isAndroid ? DynamicLibrary.open('liblog.so') : null;
  static final _tag = 'JasmineSR'.toNativeUtf8();
  static final _check = _android
      ?.lookupFunction<_Check, int Function(int, Pointer<Utf8>, int)>(
        '__android_log_is_loggable',
      );
  static final _write = _android
      ?.lookupFunction<_Write, int Function(int, Pointer<Utf8>, Pointer<Utf8>)>(
        '__android_log_write',
      );
  static void log(String message) {
    if (!Platform.isAndroid) return;
    try {
      // Only emit when enabled explicitly with adb shell setprop log.tag.JasmineSR DEBUG.
      if ((_check?.call(3, _tag, 6) ?? 0) <= 0) return;
      final p = message.toNativeUtf8();
      try {
        _write?.call(3, _tag, p);
      } finally {
        malloc.free(p);
      }
    } catch (_) {
      /* Logging is optional on old Android versions. */
    }
  }

  static final history = <PageTrace>[];
  static int _next = DateTime.now().microsecondsSinceEpoch;
  final int id = ++_next;
  final int page, factor;
  final bool ahead;
  final Stopwatch clock = Stopwatch()..start();
  int width = 0, height = 0;
  int nativeUs = 0,
      computeUs = 0,
      tiles = 0,
      passes = 0,
      totalUs = 0,
      queueUs = 0;
  String engine = 'none', result = 'pending';
  final int backlogUs;
  PageTrace(this.page, this.factor, this.ahead, {this.backlogUs = 0});
  void native(List<int> values) {
    engine = const ['CPU', 'HTP', 'NNAPI', 'OpenCL'][values[0]];
    nativeUs = values[1];
    computeUs = values[2];
    tiles = values[3];
    passes = values[4];
    result = const ['ok', 'cancel', 'unavailable', 'invalid'][values[5]];
    if (result != 'ok') engine = 'none';
  }

  void finish(String state, {bool record = true}) {
    clock.stop();
    totalUs = clock.elapsedMicroseconds + backlogUs;
    result = state;
    if (record) {
      history.insert(0, this);
      if (history.length > 100) history.removeLast();
    }
    log(
      'event=page page=$page factor=$factor mode=${ahead ? "prefetch" : "visible"} status=$state engine=$engine width=$width height=$height native_us=$nativeUs compute_us=$computeUs ready_us=$totalUs queue_us=$queueUs passes=$passes tiles=$tiles',
    );
  }

  static String ms(int us) => (us / 1000).toStringAsFixed(1);
  static String get summary {
    final times = [
      for (final entry in history)
        if (entry.result == 'ok') entry.nativeUs,
    ]..sort();
    if (times.isEmpty) return '还没有完成的超分页面';
    final mid = times.length ~/ 2;
    final median = (times[mid] + times[(times.length - 1) ~/ 2]) ~/ 2;
    return '${times.length} 次完成 · 中位 ${ms(median)} ms · P95 ${ms(times[(times.length * .95).ceil() - 1])} ms';
  }

  static Future<void> show(BuildContext context) {
    final snapshot = List.of(history);
    final heading = summary;
    return showDialog<void>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            title: const Text('逐页超分耗时'),
            content: SizedBox(
              width: 440,
              child: ListView(
                shrinkWrap: true,
                children: [
                  Text(heading),
                  const SizedBox(height: 8),
                  const Text(
                    '本章最近 100 条记录。原生耗时包括分块和颜色合成，就绪耗时还包括排队和图像转换。均不含下载与屏幕刷新。',
                    style: TextStyle(fontSize: 13),
                  ),
                  for (final e in snapshot) ...[
                    const Divider(),
                    Text(
                      '第 ${e.page} 页 · ${e.factor == 0 ? '适屏' : '${e.factor}×'} · ${e.ahead ? "预处理" : "当前页"} · ${e.engine}',
                    ),
                    Text(
                      e.result == 'ok'
                          ? '原生 ${ms(e.nativeUs)} ms　就绪 ${ms(e.totalUs)} ms'
                          : (const {
                                'cancel': '已取消',
                                'threshold': '原图已达到显示阈值',
                                'limit': '超出尺寸或内存限制，显示原图',
                                'unavailable': '加速不可用或超出预算',
                                'invalid': '参数无效',
                                'error': '处理失败',
                                'animated': '动图保留原图',
                              }[e.result] ??
                              e.result),
                      style: const TextStyle(fontSize: 13),
                    ),
                    if (e.result == 'ok' && e.tiles > 0)
                      Text(
                        '模型 ${ms(e.computeUs)} ms · ${e.passes} 轮 · ${e.tiles} 块',
                        style: const TextStyle(fontSize: 12),
                      ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('关闭'),
              ),
            ],
          ),
    );
  }
}
