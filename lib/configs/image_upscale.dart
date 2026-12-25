import 'dart:async';

import 'package:flutter/material.dart';
import 'reader_native.dart';
import 'page_acceleration.dart';
import 'page_trace.dart';
import 'hybrid_reader.dart';

import '../basic/methods.dart';

enum ImageUpscaleMode { off, screenWidth, screenHeight, always }

enum ImageUpscaleType { artcnn, acnet, anime4k, lanczos3, fsr1 }

ImageUpscaleMode _mode = ImageUpscaleMode.off;
int _threshold = 50;
ImageUpscaleType _type = ImageUpscaleType.anime4k;
String _param = 's';
int _factor = 2;
int _threads = 1;
bool _preferHardware = false;
bool get _useHardware =>
    snapdragonEdition &&
    _preferHardware &&
    _type == ImageUpscaleType.artcnn &&
    _param == 'c4f16' &&
    _factor >= 2 &&
    _factor <= 5;

int _notedW = 0;
int _notedH = 0;
final upscaleRevision = ValueNotifier<int>(0);

typedef UpscaleConfig =
    ({
      ImageUpscaleMode mode,
      int threshold,
      ImageUpscaleType type,
      String param,
      int factor,
      int threads,
      bool hardware,
      int screenW,
      int screenH,
    });

UpscaleConfig? get currentUpscale =>
    _mode == ImageUpscaleMode.off
        ? null
        : (
          mode: _mode,
          threshold: _threshold,
          type: _type,
          param: _param,
          factor: _factor,
          threads: _threads,
          hardware: _useHardware,
          screenW: _notedW,
          screenH: _notedH,
        );

Future<String> _load(String key, String fallback) async {
  final value = await methods.loadProperty(key);
  return value.isEmpty ? fallback : value;
}

const _zh = {
  'mode': '图片超分',
  'off': '关闭',
  'screen_width': '屏幕宽度',
  'screen_height': '屏幕高度',
  'always': '始终开启',
  'mode_hint': '保留原文件。动图与超出内存预算的图片显示原图。',
  'threshold': '超分临界值',
  'below': '小于 {n}%',
  'threshold_hint': '图片宽度对比屏幕短边，高度对比长边，按物理像素计算',
  'type': '超分类型',
  'param': '类型参数',
  'factor': '超分倍数',
  'factor_hint': '3 倍和 5 倍时，卷积网络会多做一轮 2 倍',
  'scale': '缩放尺寸',
  'screen_scale_hint': '宽度缩放到当前屏幕的物理宽度，高度按原图比例',
  'threads': '超分线程数',
  'threads_hint': 'CPU 每次处理一页，增加线程会提高功耗',
  'slow_c4f32': '很慢，大约是 C4F16 的四倍计算量',
  'slow_acnet': '偏慢',
  'slow_m': '比 S 慢',
  'fsr_hint': '不是倍数。0 最锐，默认 0.2，数值越小越锐',
};

String _t(String key) => _zh[key] ?? key;

// The independent backend may not bundle the optional upstream upscaler.
final bool supportsImageUpscale = _hasUpscaleApi();

bool _hasUpscaleApi() {
  try {
    final lib = openReaderLibrary();
    return [
      'upscale_page_rgba_ffi',
      'free_page_bytes_ffi',
      'upscale_page_job_ffi',
      'cancel_page_job_ffi',
    ].every(lib.providesSymbol);
  } catch (_) {
    return false;
  }
}

Future<void> initImageUpscale() async {
  if (!supportsImageUpscale) return;
  _preferHardware =
      snapdragonEdition &&
      await _load('imageUpscaleHardware', 'auto') == 'auto';
  final modeName = await _load(
    'imageUpscaleMode',
    _preferHardware ? 'screenWidth' : 'off',
  );
  _mode = ImageUpscaleMode.values.firstWhere(
    (item) => item.name == modeName,
    orElse: () => ImageUpscaleMode.off,
  );
  _threshold = (int.tryParse(
            await _load(
              'imageUpscaleThreshold',
              _preferHardware ? '100' : '50',
            ),
          ) ??
          50)
      .clamp(1, 100);
  final typeName = await _load(
    'imageUpscaleType',
    _preferHardware ? 'artcnn' : 'anime4k',
  );
  _type = ImageUpscaleType.values.firstWhere(
    (item) => item.name == typeName,
    orElse: () => ImageUpscaleType.anime4k,
  );
  _param = await _load('imageUpscaleParam', 's');
  _factor = int.tryParse(await _load('imageUpscaleFactor', '2')) ?? 2;
  _threads = (int.tryParse(await _load('imageUpscaleThreads', '1')) ?? 1).clamp(
    1,
    4,
  );
  _normalizeParam();
  final storedFactor = _factor;
  _normalizeFactor();
  if (_factor != storedFactor) await _save('imageUpscaleFactor', '$_factor');
  if (_type.name != typeName) await _setType(ImageUpscaleType.anime4k);
  if (_useHardware && _mode != ImageUpscaleMode.off && !_hybrid) {
    unawaited(readerAcceleration(_threads, action: 3));
  }
}

bool get _hybrid =>
    _useHardware && (_factor == 2 || _factor == 4) && HybridReader.available;

void warmReader(String origin) {
  if (_mode != ImageUpscaleMode.off && _hybrid) {
    unawaited(HybridReader.lease.request(origin));
  }
}

void openReaderGraphs() {
  HybridReader.lease.enter();
  warmReader('reader');
}

void closeReaderGraphs() => HybridReader.lease.leave();

void noteUpscaleView(BuildContext context) {
  if (!supportsImageUpscale) return;
  final size = View.of(context).physicalSize;
  final w = size.width.round();
  final h = size.height.round();
  if (w <= 0 || h <= 0 || (w == _notedW && h == _notedH)) return;
  _notedW = w;
  _notedH = h;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (currentUpscale != null) upscaleRevision.value++;
  });
}

Future<void> _save(String key, String value) =>
    methods.saveProperty(key, value);

Future<void> _setType(ImageUpscaleType type) async {
  _type = type;
  _param = _defaultParam(type);
  _normalizeFactor();
  await _save('imageUpscaleType', type.name);
  await _save('imageUpscaleParam', _param);
  await _save('imageUpscaleFactor', '$_factor');
}

void _normalizeParam() {
  switch (_type) {
    case ImageUpscaleType.artcnn:
      if (_param != 'c4f32') _param = 'c4f16';
    case ImageUpscaleType.anime4k:
      if (_param != 'm' && _param != 'restore_s') _param = 's';
    case ImageUpscaleType.fsr1:
      final stops = double.tryParse(_param);
      if (stops == null || !stops.isFinite || stops < 0 || stops > 1) {
        _param = '0.2';
      }
    case ImageUpscaleType.acnet:
    case ImageUpscaleType.lanczos3:
      _param = '';
  }
}

String _defaultParam(ImageUpscaleType type) {
  switch (type) {
    case ImageUpscaleType.artcnn:
      return 'c4f16';
    case ImageUpscaleType.anime4k:
      return 's';
    case ImageUpscaleType.fsr1:
      return '0.2';
    case ImageUpscaleType.acnet:
    case ImageUpscaleType.lanczos3:
      return '';
  }
}

String _modeLabel(ImageUpscaleMode mode) {
  switch (mode) {
    case ImageUpscaleMode.off:
      return _t('off');
    case ImageUpscaleMode.screenWidth:
      return _t('screen_width');
    case ImageUpscaleMode.screenHeight:
      return _t('screen_height');
    case ImageUpscaleMode.always:
      return _t('always');
  }
}

String _typeLabel(ImageUpscaleType type) {
  switch (type) {
    case ImageUpscaleType.artcnn:
      return 'ArtCNN';
    case ImageUpscaleType.acnet:
      return 'ACNet';
    case ImageUpscaleType.anime4k:
      return 'Anime4K';
    case ImageUpscaleType.lanczos3:
      return 'Lanczos-3';
    case ImageUpscaleType.fsr1:
      return 'FSR1';
  }
}

String? _typeDetail(ImageUpscaleType type) {
  switch (type) {
    case ImageUpscaleType.acnet:
      return _t('slow_acnet');
    default:
      return null;
  }
}

String _paramLabel() {
  switch (_type) {
    case ImageUpscaleType.artcnn:
      if (_useHardware &&
          HybridReader.available &&
          (_factor == 4 || _factor == 2)) {
        return '自动 · CuNNy / ArtCNN DS';
      }
      return _param == 'c4f32' ? 'C4F32' : 'C4F16';
    case ImageUpscaleType.anime4k:
      if (_param == 'm') return 'M';
      if (_param == 'restore_s') return 'Restore+S';
      return 'S';
    case ImageUpscaleType.fsr1:
      return 'stops $_param';
    default:
      return '';
  }
}

String? _paramDetail() {
  if (_type == ImageUpscaleType.artcnn && _param == 'c4f32') {
    return _t('slow_c4f32');
  }
  if (_type == ImageUpscaleType.anime4k && _param == 'm') return _t('slow_m');
  if (_type == ImageUpscaleType.fsr1) return _t('fsr_hint');
  return null;
}

bool get _hasParam {
  switch (_type) {
    case ImageUpscaleType.artcnn:
    case ImageUpscaleType.anime4k:
    case ImageUpscaleType.fsr1:
      return true;
    case ImageUpscaleType.acnet:
    case ImageUpscaleType.lanczos3:
      return false;
  }
}

bool get _scaleToScreen =>
    _type == ImageUpscaleType.lanczos3 || _type == ImageUpscaleType.fsr1;

void _normalizeFactor() {
  if (_factor == 0 && _scaleToScreen) return;
  if (_factor < 2 || _factor > 5) _factor = 2;
}

String _factorValue() => _factor == 0 ? _t('screen_width') : '$_factor×';

String? _factorDetail() {
  if (_factor == 0) return _t('screen_scale_hint');
  if (_factor == 4 && _useHardware) {
    return '按原图宽高各放大 4 倍。单页上限 160 MiB，按阅读节奏和可用内存预取最多三页。';
  }
  if (_factor != 3 && _factor != 5) return null;
  switch (_type) {
    case ImageUpscaleType.artcnn:
    case ImageUpscaleType.acnet:
    case ImageUpscaleType.anime4k:
      return _t('factor_hint');
    case ImageUpscaleType.lanczos3:
    case ImageUpscaleType.fsr1:
      return null;
  }
}

class _Action {
  final IconData icon;
  final String title;
  final String value;
  final String? detail;
  final Future<void> Function(BuildContext context) run;
  const _Action(this.icon, this.title, this.value, this.detail, this.run);
}

Future<void> _chooseAcceleration(BuildContext context) async {
  final choice = await showDialog<bool>(
    context: context,
    builder:
        (_) => AccelerationDialog(threads: _threads, enabled: _useHardware),
  );
  if (choice == null) return;
  if (choice) {
    if (_factor < 2 || _factor > 5) _factor = 2;
    await _setType(ImageUpscaleType.artcnn);
  }
  _preferHardware = choice;
  await _save('imageUpscaleHardware', choice ? 'auto' : 'cpu');
}

List<_Action> _actions() {
  final items = <_Action>[
    _Action(
      Icons.photo_size_select_large,
      _t('mode'),
      _modeLabel(_mode),
      _t('mode_hint'),
      _chooseMode,
    ),
  ];
  if (_mode == ImageUpscaleMode.screenWidth ||
      _mode == ImageUpscaleMode.screenHeight) {
    items.add(
      _Action(
        Icons.straighten,
        _t('threshold'),
        _t('below').replaceAll('{n}', '$_threshold'),
        _t('threshold_hint'),
        _chooseThreshold,
      ),
    );
  }
  if (_mode != ImageUpscaleMode.off) {
    if (snapdragonEdition) {
      items.add(
        _Action(
          Icons.memory_rounded,
          '超分硬件加速',
          !_useHardware
              ? 'CPU'
              : HybridReader.available && (_factor == 4 || _factor == 2)
              ? '自动 · CuNNy / ArtCNN DS $_factor×'
              : '自动选择 · ArtCNN $_factor×',
          '检测加速器。快速跳页时暂停，稳定阅读时提前增强。',
          _chooseAcceleration,
        ),
      );
    }
    items.add(
      _Action(
        Icons.auto_awesome,
        _t('type'),
        _typeLabel(_type),
        _typeDetail(_type),
        _chooseType,
      ),
    );
    if (_hasParam) {
      items.add(
        _Action(
          Icons.tune,
          _t('param'),
          _paramLabel(),
          _paramDetail(),
          _chooseParam,
        ),
      );
    }
    items.add(
      _Action(
        Icons.zoom_in,
        _scaleToScreen ? _t('scale') : _t('factor'),
        _factorValue(),
        _factorDetail(),
        _chooseFactor,
      ),
    );
    items.add(
      _Action(
        Icons.account_tree,
        _t('threads'),
        '$_threads',
        _t('threads_hint'),
        _chooseThreads,
      ),
    );
  }
  if (_mode != ImageUpscaleMode.off) {
    items.add(
      _Action(
        Icons.timer_outlined,
        '逐页超分耗时',
        PageTrace.summary,
        '查看处理时间、加速器和预处理记录',
        PageTrace.show,
      ),
    );
  }
  return items;
}

List<Widget> imageUpscaleTiles(
  BuildContext context,
  void Function(void Function()) setState, {
  required bool reader,
}) {
  if (!supportsImageUpscale) return const [];
  final color = reader ? Colors.white : null;
  final sub = reader ? Colors.white70 : null;
  return [
    Divider(color: reader ? Colors.white24 : null),
    for (final action in _actions())
      ListTile(
        leading: Icon(action.icon, color: color),
        title: Text(action.title, style: TextStyle(color: color)),
        subtitle: Text(
          action.detail == null
              ? action.value
              : '${action.value}\n${action.detail}',
          style: TextStyle(color: sub),
        ),
        onTap: () async {
          final before = currentUpscale;
          await action.run(context);
          if (before != currentUpscale) {
            upscaleRevision.value++;
            if (currentUpscale != null && _hybrid) {
              warmReader('settings');
            } else if (currentUpscale?.hardware == true) {
              unawaited(HybridReader.trim(release: true));
              unawaited(readerAcceleration(_threads, action: 3));
            } else if (before?.hardware == true) {
              unawaited(HybridReader.trim(release: true));
              unawaited(readerAcceleration(_threads, action: 2));
            }
          }
          if (context.mounted) setState(() {});
        },
      ),
  ];
}

Future<void> _chooseMode(BuildContext context) async {
  final picked = await _pick<ImageUpscaleMode>(
    context,
    _t('mode'),
    ImageUpscaleMode.values
        .map(
          (mode) => (
            mode,
            _modeLabel(mode),
            mode == ImageUpscaleMode.off ? null : _t('mode_hint'),
          ),
        )
        .toList(),
  );
  if (picked == null) return;
  _mode = picked;
  await _save('imageUpscaleMode', picked.name);
}

Future<void> _chooseThreshold(BuildContext context) async {
  var value = _threshold.toDouble();
  final picked = await showDialog<int>(
    context: context,
    builder: (context) {
      return AlertDialog(
        title: Text(_t('threshold')),
        content: StatefulBuilder(
          builder: (context, setLocal) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(_t('below').replaceAll('{n}', '${value.round()}')),
                Slider(
                  min: 1,
                  max: 100,
                  divisions: 99,
                  value: value,
                  label: '${value.round()}',
                  onChanged: (next) => setLocal(() => value = next),
                ),
              ],
            );
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(value.round()),
            child: Text(MaterialLocalizations.of(context).okButtonLabel),
          ),
        ],
      );
    },
  );
  if (picked == null) return;
  _threshold = picked.clamp(1, 100);
  await _save('imageUpscaleThreshold', '$_threshold');
}

Future<void> _chooseType(BuildContext context) async {
  final picked = await _pick<ImageUpscaleType>(
    context,
    _t('type'),
    ImageUpscaleType.values
        .map((type) => (type, _typeLabel(type), _typeDetail(type)))
        .toList(),
  );
  if (picked == null || picked == _type) return;
  await _setType(picked);
}

Future<void> _chooseParam(BuildContext context) async {
  switch (_type) {
    case ImageUpscaleType.artcnn:
      final picked = await _pick<String>(context, _t('param'), [
        ('c4f16', 'C4F16', null),
        ('c4f32', 'C4F32', _t('slow_c4f32')),
      ]);
      if (picked == null) return;
      _param = picked;
    case ImageUpscaleType.anime4k:
      final picked = await _pick<String>(context, _t('param'), [
        ('s', 'S', null),
        ('m', 'M', _t('slow_m')),
        ('restore_s', 'Restore+S', null),
      ]);
      if (picked == null) return;
      _param = picked;
    case ImageUpscaleType.fsr1:
      final picked = await _chooseStops(context);
      if (picked == null) return;
      _param = picked.toStringAsFixed(2);
    default:
      return;
  }
  await _save('imageUpscaleParam', _param);
}

Future<double?> _chooseStops(BuildContext context) async {
  var value = double.tryParse(_param) ?? 0.2;
  value = value.clamp(0, 1);
  return showDialog<double>(
    context: context,
    builder: (context) {
      return AlertDialog(
        title: const Text('FSR1 stops'),
        content: StatefulBuilder(
          builder: (context, setLocal) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(_t('fsr_hint')),
                Slider(
                  min: 0,
                  max: 1,
                  divisions: 20,
                  value: value,
                  label: value.toStringAsFixed(2),
                  onChanged: (next) => setLocal(() => value = next),
                ),
              ],
            );
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(value),
            child: Text(MaterialLocalizations.of(context).okButtonLabel),
          ),
        ],
      );
    },
  );
}

Future<void> _chooseFactor(BuildContext context) async {
  final picked = await _pick<int>(context, _t('factor'), [
    for (final factor in [2, 3, 4, 5])
      (
        factor,
        '$factor×',
        factor == 3 || factor == 5 ? _t('factor_hint') : null,
      ),
    if (_scaleToScreen) (0, _t('screen_width'), _t('screen_scale_hint')),
  ]);
  if (picked == null) return;
  _factor = picked;
  await _save('imageUpscaleFactor', '$_factor');
}

Future<void> _chooseThreads(BuildContext context) async {
  final picked = await _pick<int>(context, _t('threads'), [
    for (var n = 1; n <= 4; n++) (n, '$n', n == 1 ? _t('threads_hint') : null),
  ]);
  if (picked == null) return;
  _threads = picked;
  await _save('imageUpscaleThreads', '$_threads');
}

Future<T?> _pick<T>(
  BuildContext context,
  String title,
  List<(T, String, String?)> options,
) {
  return showDialog<T>(
    context: context,
    builder: (context) {
      return SimpleDialog(
        title: Text(title),
        children: [
          for (final option in options)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(option.$1),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(option.$2),
                  if (option.$3 != null)
                    Text(
                      option.$3!,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                ],
              ),
            ),
        ],
      );
    },
  );
}
