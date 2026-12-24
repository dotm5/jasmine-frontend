import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';

import 'reader_native.dart';

const snapdragonEdition = bool.fromEnvironment('JASMINE_SNAPDRAGON');
typedef _Probe = Pointer<Utf8> Function(Uint32, Uint32);
typedef _Free = Void Function(Pointer<Utf8>);

Future<Map<String, dynamic>> readerAcceleration(
  int threads, {
  int action = 0,
}) async {
  try {
    return await Isolate.run(() {
      final library = openReaderLibrary();
      final probe = library
          .lookupFunction<_Probe, Pointer<Utf8> Function(int, int)>(
            'reader_accelerator_ffi',
          );
      final free = library.lookupFunction<_Free, void Function(Pointer<Utf8>)>(
        'free_str_ffi',
      );
      final result = probe(threads, action);
      if (result == nullptr) return <String, dynamic>{};
      try {
        return jsonDecode(result.toDartString()) as Map<String, dynamic>;
      } finally {
        free(result);
      }
    });
  } catch (e) {
    debugPrint('Accelerator unavailable: $e');
    return {};
  }
}

String _ms(num us) => '${(us / 1000).toStringAsFixed(2)} ms';

String accelerationSummary(Map<String, dynamic> report) {
  final engine = switch (report['backend']) {
    'QNN HTP' => '骁龙 NPU · QNN HTP',
    'OpenCL' => 'GPU · OpenCL',
    'NNAPI' => '系统硬件加速器 · NNAPI',
    _ => 'CPU',
  };
  final reasons = <String>{
    if (report['reason'] != null) '驱动运行中断，已切回 CPU。',
    for (final attempt in report['attempts'] as List? ?? [])
      switch (attempt['reason']) {
        'no_htp' || 'htp_unavailable' => '当前设备无法启用 Hexagon V75。',
        'no_api' || 'partial_graph' => '系统加速器未能接管完整模型。',
        'no_opencl' => '设备未开放 OpenCL。',
        'quality' => '测试输出与 CPU 参考图差异过大。',
        'speed' => '提速未达到 10%。',
        _ => '硬件推理未通过测试。',
      },
  };
  return [
    if (report['enabled'] == true) ...[
      engine,
      report['name'].toString(),
      '',
      '128 × 128 测试块 · 三次中位数',
      '硬件 ${_ms(report['deviceUs'])}  /  CPU ${_ms(report['cpuUs'])}',
      '与浮点参考图对比  ${(report['psnr'] as num).toStringAsFixed(1)} dB',
      '初始化 ${report['initMs']} ms',
      if (report['lastPageUs'] != null)
        '上次整页处理 ${_ms(report['lastPageUs'])} · ${report['lastFactor'] ?? 2}×',
    ] else ...[
      '当前使用 CPU',
      ...reasons,
      if (reasons.isEmpty) '未检测到可用的硬件加速器。',
    ],
    '',
    '支持 ArtCNN C4F16 的 2× 至 5×。4× 运行两轮，3× 与 5× 在末轮缩至目标尺寸。超出预算时显示原图。',
  ].join('\n');
}

class AccelerationDialog extends StatefulWidget {
  const AccelerationDialog({
    super.key,
    required this.threads,
    required this.enabled,
  });
  final int threads;
  final bool enabled;
  @override
  State<AccelerationDialog> createState() => _AccelerationDialogState();
}

class _AccelerationDialogState extends State<AccelerationDialog> {
  late Future<Map<String, dynamic>> status = readerAcceleration(
    widget.threads,
    action: 3,
  );
  @override
  Widget build(BuildContext context) => FutureBuilder<Map<String, dynamic>>(
    future: status,
    builder: (context, snapshot) {
      final busy = snapshot.connectionState != ConnectionState.done;
      return AlertDialog(
        title: const Text('超分硬件检测'),
        scrollable: true,
        content:
            busy
                ? const Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    LinearProgressIndicator(),
                    SizedBox(height: 16),
                    Text('正在用本地线稿测试画质和速度…'),
                  ],
                )
                : Text(accelerationSummary(snapshot.data ?? {})),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
          if (!busy)
            TextButton(
              onPressed:
                  () => setState(
                    () =>
                        status = readerAcceleration(widget.threads, action: 1),
                  ),
              child: const Text('重新检测'),
            ),
          if (widget.enabled)
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('仅用 CPU'),
            ),
          if (!busy && snapshot.data?['enabled'] == true && !widget.enabled)
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('启用硬件加速'),
            ),
        ],
      );
    },
  );
}
