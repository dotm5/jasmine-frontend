import 'package:jasmine/screens/components/expressive_page_transitions.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_svg/svg.dart';
import 'package:jasmine/basic/commons.dart';
import 'package:jasmine/basic/log.dart';
import 'dart:io';
import 'dart:async';
import 'dart:ui' as ui show Codec, instantiateImageCodec;

import 'package:jasmine/basic/methods.dart';
import 'package:jasmine/screens/components/types.dart';

import '../file_photo_view_screen.dart';
import '../../configs/image_upscale.dart';
import '../../configs/upscale_bitmap.dart';
import '../../configs/page_trace.dart';
import '../../configs/reading_pace.dart';
import '../../configs/hybrid_reader.dart';

part 'reader_enhancement.dart';

//JM3x4Cover
class JM3x4ImageProvider extends ImageProvider<JM3x4ImageProvider> {
  final int comicId;
  final double scale;

  JM3x4ImageProvider(this.comicId, {this.scale = 1.0});

  @override
  ImageStreamCompleter loadImage(
    JM3x4ImageProvider key,
    ImageDecoderCallback decode,
  ) {
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key),
      scale: key.scale,
    );
  }

  @override
  Future<JM3x4ImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<JM3x4ImageProvider>(this);
  }

  Future<ui.Codec> _loadAsync(JM3x4ImageProvider key) async {
    assert(key == this);
    return ui.instantiateImageCodec(
      await File(await methods.jm3x4Cover(comicId)).readAsBytes(),
    );
  }

  @override
  bool operator ==(Object other) {
    if (other is! JM3x4ImageProvider || other.runtimeType != runtimeType) {
      return false;
    }
    final typedOther = other;
    return comicId == typedOther.comicId && scale == typedOther.scale;
  }

  @override
  int get hashCode => Object.hash(comicId, scale);

  @override
  String toString() =>
      '$runtimeType('
      ' comicId: ${describeIdentity(comicId)},'
      ' scale: $scale'
      ')';
}

//JM3x4Cover
class PageImageProvider extends ImageProvider<PageImageProvider> {
  final int id;
  final String imageName;
  final double scale;

  final String? path;
  final UpscaleConfig? config;
  final Object? readerKey;
  ReaderEnhancement? get session {
    final owner = ReaderEnhancement.forChapter(id);
    return owner?.token == readerKey ? owner : null;
  }

  PageImageProvider(this.id, this.imageName, {this.scale = 1.0, this.path})
    : config = currentUpscale,
      readerKey =
          currentUpscale == null
              ? null
              : ReaderEnhancement.forChapter(id)?.token;

  @override
  ImageStreamCompleter loadImage(
    PageImageProvider key,
    ImageDecoderCallback decode,
  ) {
    final codec = _loadAsync(key);
    if (key.config == null) {
      return MultiFrameImageStreamCompleter(codec: codec, scale: key.scale);
    }
    return _EnhancedFrames(key, codec);
  }

  @override
  Future<PageImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<PageImageProvider>(this);
  }

  Future<ui.Codec> _loadAsync(PageImageProvider key) async {
    assert(key == this);
    return ui.instantiateImageCodec(
      await File(path ?? await _fetchPage(id, imageName)).readAsBytes(),
    );
  }

  @override
  bool operator ==(Object other) {
    if (other is! PageImageProvider || other.runtimeType != runtimeType) {
      return false;
    }
    final typedOther = other;
    return id == typedOther.id &&
        imageName == typedOther.imageName &&
        config == typedOther.config &&
        readerKey == typedOther.readerKey &&
        scale == typedOther.scale;
  }

  @override
  int get hashCode => Object.hash(id, imageName, scale, config, readerKey);

  @override
  String toString() =>
      '$runtimeType('
      ' id: ${describeIdentity(id)},'
      ' imageName: ${describeIdentity(imageName)},'
      ' scale: $scale'
      ')';
}

/// Publish the original frame immediately. The codec retains full control over
/// animations. Off-screen prefetches can resume when a real listener arrives.
class _EnhancedFrames extends MultiFrameImageStreamCompleter {
  _EnhancedFrames(this.page, Future<ui.Codec> codec)
    : super(codec: codec, scale: page.scale) {
    codec.then(
      (value) {
        _single = value.frameCount == 1;
        if (!_single) _finished = true;
        _schedule();
      },
      onError: (Object _) {
        _finished = true;
      },
    );
  }

  final PageImageProvider page;
  ImageInfo? _original;
  bool _single = false, _busy = false, _finished = false;
  bool get ready =>
      _single &&
      !_busy &&
      !_finished &&
      _original != null &&
      hasListeners &&
      currentUpscale == page.config;
  bool get largeEnough =>
      _original != null &&
      _original!.image.width >= 128 &&
      _original!.image.height >= 128;
  int get targetBytes {
    final im = _original!.image;
    final target = upscaleTarget(page.config!, im.width, im.height);
    return target == null ? 0 : target.$1 * target.$2 * 4;
  }

  @override
  void setImage(ImageInfo image) {
    _original = image;
    super.setImage(image);
    _schedule();
  }

  @override
  void addListener(ImageStreamListener listener) {
    super.addListener(listener);
    // Flutter can put a live prefetch back in the LRU at the source size
    // when a viewer resolves it. Never retain that undercharged entry.
    if (_finished && _single && _original == null) {
      PaintingBinding.instance.imageCache.evict(page, includeLive: false);
    }
    _schedule();
  }

  @override
  void removeListener(ImageStreamListener listener) {
    super.removeListener(listener);
    if (!hasListeners) page.session?.detach(this);
  }

  void restore(ImageInfo image) {
    if (!hasListeners || _busy || currentUpscale != page.config) {
      image.dispose();
      return;
    }
    _finished = false;
    setImage(image);
  }

  void _schedule() {
    if (!ready) return;
    final session = page.session;
    if (session != null) {
      session.enqueue(this);
    } else if (page.readerKey == null) {
      unawaited(
        process(
          PageTrace(0, page.config!.factor, false),
          () => true,
          () => false,
        ),
      );
    }
  }

  Future<void> process(
    PageTrace trace,
    bool Function() allowed,
    bool Function() record,
  ) async {
    final source = _original!;
    _busy = true;
    bool active() =>
        allowed() &&
        hasListeners &&
        identical(_original, source) &&
        currentUpscale == page.config;
    var result = 'error';
    try {
      final enhanced = await enhancePage(
        source.image,
        page.config!,
        active,
        trace,
      );
      if (!active() || trace.result == 'cancel') {
        result = 'cancel';
        enhanced?.dispose();
        return;
      }
      // A pressure delay keeps the original live and can be retried later.
      _finished = trace.result != 'pressure' || page.session == null;
      final texture = trace.texture;
      if (enhanced == null && texture == null) {
        if (trace.result != 'pending' && trace.result != 'ok') {
          result = trace.result;
        }
        return;
      }
      page.session?._retainSource(this, source);
      PaintingBinding.instance.imageCache.evict(page, includeLive: false);
      if (texture != null) {
        final session = page.session;
        if (session == null) {
          result = 'cancel';
          return;
        }
        session._present(this, texture);
        trace.texture = null;
      } else {
        final ratio = enhanced!.width / source.image.width;
        _original = null;
        super.setImage(ImageInfo(image: enhanced, scale: source.scale * ratio));
      }
      result = 'ok';
      final start = trace.clock.elapsedMicroseconds;
      final presented = Stopwatch()..start();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (record() && hasListeners) {
          PageTrace.log(
            'event=frame page=${trace.page} mode=${trace.ahead ? "prefetch" : "visible"} publish_us=${presented.elapsedMicroseconds} since_request_us=${start + trace.backlogUs + presented.elapsedMicroseconds}',
          );
        }
      });
    } finally {
      _busy = false;
      final orphan = trace.texture;
      trace.texture = null;
      if (orphan != null) unawaited(orphan.close());
      trace.finish(result, record: record());
    }
  }
}

/// Re-resolve cached gallery options when the reader controls or screen change.
class ReaderPageImage extends StatelessWidget {
  const ReaderPageImage({
    super.key,
    required this.image,
    required this.fit,
    this.width,
    this.height,
    this.loadingBuilder,
    this.errorBuilder,
  });
  final ImageProvider image;
  final BoxFit fit;
  final double? width;
  final double? height;
  final ImageLoadingBuilder? loadingBuilder;
  final ImageErrorWidgetBuilder? errorBuilder;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: upscaleRevision,
    builder: (context, _, child) {
      final source = image;
      final provider =
          source is PageImageProvider && source.config != currentUpscale
              ? PageImageProvider(
                source.id,
                source.imageName,
                path: source.path,
                scale: source.scale,
              )
              : source;
      final original = Image(
        key:
            source is PageImageProvider
                ? ValueKey((source.id, source.imageName))
                : ObjectKey(source),
        gaplessPlayback: true,
        image: provider,
        fit: fit,
        width: width,
        height: height,
        loadingBuilder: loadingBuilder,
        errorBuilder: errorBuilder,
      );
      if (provider is! PageImageProvider ||
          provider.config?.factor != 4 ||
          provider.config?.hardware != true ||
          !HybridReader.available) {
        return original;
      }
      final session = provider.session;
      final index = session?.indices[provider.imageName];
      if (session == null || index == null) return original;
      return ValueListenableBuilder<PageTexture?>(
        valueListenable: session._slot(index),
        child: original,
        builder:
            (_, texture, child) => Stack(
              alignment: Alignment.center,
              fit: StackFit.passthrough,
              children: [
                // Keep the original's stream, layout and gestures live, but
                // skip its paint behind an opaque, verified hardware buffer.
                Opacity(
                  opacity: texture?.gpuShared == true ? 0 : 1,
                  child: child!,
                ),
                if (texture != null)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: FittedBox(
                        fit: fit,
                        clipBehavior: Clip.hardEdge,
                        child: SizedBox(
                          width: texture.width / 4,
                          height: texture.height / 4,
                          child: Texture(
                            textureId: texture.id,
                            filterQuality: FilterQuality.low,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
      );
    },
  );
}

// 远端图片
class JM3x4Cover extends StatefulWidget {
  final int comicId;
  final double? width;
  final double? height;
  final BoxFit fit;
  final List<LongPressMenuItem>? longPressMenuItems;

  const JM3x4Cover({
    Key? key,
    required this.comicId,
    this.width,
    this.height,
    this.fit = BoxFit.cover,
    this.longPressMenuItems,
  }) : super(key: key);

  @override
  State<StatefulWidget> createState() => _JM3x4CoverState();
}

class _JM3x4CoverState extends State<JM3x4Cover> {
  late Future<String> _future;

  @override
  void initState() {
    _future = methods.jm3x4Cover(widget.comicId);
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    return pathFutureImage(
      context,
      _future,
      widget.width,
      widget.height,
      fit: widget.fit,
      longPressMenuItems: widget.longPressMenuItems,
    );
  }
}

// 远端图片
class JMSquareCover extends StatefulWidget {
  final int comicId;
  final double? width;
  final double? height;
  final BoxFit fit;
  final List<LongPressMenuItem>? longPressMenuItems;

  const JMSquareCover({
    Key? key,
    required this.comicId,
    this.width,
    this.height,
    this.fit = BoxFit.cover,
    this.longPressMenuItems,
  }) : super(key: key);

  @override
  State<StatefulWidget> createState() => _JMSquareCoverState();
}

class _JMSquareCoverState extends State<JMSquareCover> {
  late Future<String> _future;

  @override
  void initState() {
    _future = methods.jmSquareCover(widget.comicId);
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    return pathFutureImage(
      context,
      _future,
      widget.width,
      widget.height,
      fit: widget.fit,
      longPressMenuItems: widget.longPressMenuItems,
    );
  }
}

class JMPhotoImage extends StatefulWidget {
  final String photoName;

  final double? width;
  final double? height;
  final BoxFit fit;

  const JMPhotoImage({
    Key? key,
    required this.photoName,
    this.width,
    this.height,
    this.fit = BoxFit.cover,
  }) : super(key: key);

  @override
  State<StatefulWidget> createState() => _JMPhotoImageState();
}

class _JMPhotoImageState extends State<JMPhotoImage> {
  late Future<String> _future;

  @override
  void initState() {
    _future = methods.jmPhotoImage(widget.photoName);
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    return pathFutureImage(
      context,
      _future,
      widget.width,
      widget.height,
      fit: widget.fit,
    );
  }
}

//
class JMPageImage extends StatefulWidget {
  final int id;
  final String imageName;
  final double? width;
  final double? height;
  final Function(Size size)? onTrueSize;

  const JMPageImage(
    this.id,
    this.imageName, {
    Key? key,
    this.width,
    this.height,
    this.onTrueSize,
  }) : super(key: key);

  @override
  State<StatefulWidget> createState() => _JMPageImageState();
}

// Coalesce only in-flight requests. The backend owns cache eviction, so
// retaining completed paths here would keep stale files and failures forever.
final Map<String, Future<String>> _pageImageFetches = {};

Future<String> _fetchPage(int id, String name) {
  final key = '$id\n$name';
  return _pageImageFetches.putIfAbsent(key, () async {
    try {
      return await methods.jmPageImage(id, name);
    } finally {
      _pageImageFetches.remove(key);
    }
  });
}

class _JMPageImageState extends State<JMPageImage> {
  late Future<String> _future;
  Key _futureKey = UniqueKey();

  @override
  void initState() {
    super.initState();
    _future = _init();
  }

  @override
  void didUpdateWidget(covariant JMPageImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.id != widget.id || oldWidget.imageName != widget.imageName) {
      _futureKey = UniqueKey();
      _future = _init();
    }
  }

  Future<String> _init() async {
    final id = widget.id;
    final name = widget.imageName;
    final generation = _futureKey;
    final path = await _fetchPage(id, name);
    if (mounted && generation == _futureKey && widget.onTrueSize != null) {
      final size = await methods.imageSize(path);
      if (mounted && generation == _futureKey) {
        widget.onTrueSize?.call(Size(size.w.toDouble(), size.h.toDouble()));
      }
    }
    return path;
  }

  void _reload() {
    if (!mounted) return;
    setState(() {
      _futureKey = UniqueKey();
      _future = _init();
    });
  }

  @override
  Widget build(BuildContext context) => pathFutureImage(
    context,
    _future,
    widget.width,
    widget.height,
    key: _futureKey,
    onReload: _reload,
    page: (widget.id, widget.imageName),
  );
}

Widget pathFutureImage(
  BuildContext context,
  Future<String> future,
  double? width,
  double? height, {
  BoxFit fit = BoxFit.cover,
  List<LongPressMenuItem>? longPressMenuItems,
  Key? key,
  (int, String)? page,
  VoidCallback? onReload,
}) {
  // 使用 key 来确保 FutureBuilder 完全重建
  return FutureBuilder<String>(
    key: key,
    future: future,
    builder: (BuildContext context, AsyncSnapshot<String> snapshot) {
      // 检查是否有错误
      if (snapshot.hasError) {
        debugPrient("${snapshot.error}");
        debugPrient("${snapshot.stackTrace}");
        return buildError(
          context,
          width,
          height,
          longPressMenuItems: longPressMenuItems,
          onReload: onReload,
        );
      }
      // 检查是否完成
      if (snapshot.connectionState == ConnectionState.done) {
        return buildFile(
          context,
          snapshot.data!,
          width,
          height,
          page: page,
          fit: fit,
          onReload: onReload,
          longPressMenuItems: longPressMenuItems,
        );
      }
      // 其他状态（waiting, active, none）都显示加载状态
      return buildLoading(
        context,
        width,
        height,
        longPressMenuItems: longPressMenuItems,
      );
    },
  );
}

// 通用方法

Widget buildSvg(
  String source,
  double? width,
  double? height, {
  Color? color,
  double? margin,
}) {
  var widget = Container(
    width: width,
    height: height,
    padding: margin != null ? const EdgeInsets.all(10) : null,
    child: Center(
      child: SvgPicture.asset(
        source,
        width: width,
        height: height,
        color: color,
      ),
    ),
  );
  return GestureDetector(onLongPress: () {}, child: widget);
}

Widget buildMock(double? width, double? height) {
  var widget = Container(
    width: width,
    height: height,
    padding: const EdgeInsets.all(10),
    child: Center(
      child: SvgPicture.asset(
        'lib/assets/unknown.svg',
        width: width,
        height: height,
        color: Colors.grey.shade600,
      ),
    ),
  );
  return GestureDetector(onLongPress: () {}, child: widget);
}

Widget buildError(
  BuildContext context,
  double? width,
  double? height, {
  List<LongPressMenuItem>? longPressMenuItems,
  VoidCallback? onReload,
}) {
  double? size;
  if (width != null && height != null) {
    size = width < height ? width : height;
  }
  var error = SizedBox(
    width: width,
    height: height,
    child: Center(
      child: Icon(Icons.error_outline, size: size, color: Colors.grey),
    ),
  );
  if (onReload != null ||
      (longPressMenuItems != null && longPressMenuItems.isNotEmpty)) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onLongPress: () async {
        List<String> menuItems = [];
        if (onReload != null) {
          menuItems.add('重新加载');
        }
        if (longPressMenuItems != null && longPressMenuItems.isNotEmpty) {
          menuItems.addAll(longPressMenuItems.map((e) => e.title));
        }
        if (menuItems.isEmpty) return;

        String? choose = await chooseListDialog(
          context,
          title: '请选择',
          values: menuItems,
        );
        if (choose == '重新加载' && onReload != null) {
          onReload();
        } else {
          for (var item in longPressMenuItems ?? []) {
            if (item.title == choose) {
              item.onChoose();
              break;
            }
          }
        }
      },
      child: error,
    );
  }
  return error;
}

Widget buildLoading(
  BuildContext context,
  double? width,
  double? height, {
  List<LongPressMenuItem>? longPressMenuItems,
}) {
  double? size;
  if (width != null && height != null) {
    size = width < height ? width : height;
  }
  var loading = SizedBox(
    width: width,
    height: height,
    child: Center(
      child: Icon(
        Icons.downloading,
        size: size,
        color: Colors.grey.withAlpha(150),
      ),
    ),
  );
  if (longPressMenuItems != null && longPressMenuItems.isNotEmpty) {
    return GestureDetector(
      onLongPress: () async {
        String? choose = await chooseListDialog(
          context,
          title: '请选择',
          values: longPressMenuItems.map((e) => e.title).toList(),
        );
        for (var item in longPressMenuItems) {
          if (item.title == choose) {
            item.onChoose();
            break;
          }
        }
      },
      child: loading,
    );
  }
  return loading;
}

Widget buildFile(
  BuildContext context,
  String file,
  double? width,
  double? height, {
  BoxFit fit = BoxFit.cover,
  List<LongPressMenuItem>? longPressMenuItems,
  (int, String)? page,
  VoidCallback? onReload,
}) {
  Widget error(BuildContext _, Object exception, StackTrace? stack) {
    debugPrient("$exception");
    debugPrient("$stack");
    return buildError(context, width, height, onReload: onReload);
  }

  final image =
      page != null
          ? ReaderPageImage(
            image: PageImageProvider(page.$1, page.$2, path: file),
            fit: fit,
            width: width,
            height: height,
            errorBuilder: error,
          )
          : Image(
            image: FileImage(File(file)),
            width: width,
            height: height,
            errorBuilder: error,
            fit: fit,
          );
  return GestureDetector(
    onLongPress: () async {
      String? choose = await chooseListDialog(
        context,
        title: '请选择',
        values: [
          '预览图片',
          ...Platform.isAndroid || Platform.isIOS ? ['保存图片到相册'] : [],
          ...!Platform.isIOS ? ['保存图片到文件'] : [],
          ...longPressMenuItems?.map((e) => e.title) ?? [],
        ],
      );
      switch (choose) {
        case '预览图片':
          Navigator.of(
            context,
          ).push(AppPageRoute(builder: (context) => FilePhotoViewScreen(file)));
          break;
        case '保存图片到相册':
          saveImageFileToGallery(context, file);
          break;
        case '保存图片到文件':
          saveImageFileToFile(context, file);
          break;
        default:
          for (var item in longPressMenuItems ?? []) {
            if (item.title == choose) {
              item.onChoose();
              break;
            }
          }
          break;
      }
    },
    child: image,
  );
}
