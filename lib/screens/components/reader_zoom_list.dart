import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:zoomable_positioned_list/zoomable_positioned_list.dart';

/// The list scrolls in unscaled document coordinates. Its first and last
/// viewports must also pan locally: at 4x only one quarter of either is visible.
class ReaderZoomList extends StatefulWidget {
  const ReaderZoomList({
    super.key,
    required this.scrollOffsetController,
    required this.itemCount,
    required this.itemBuilder,
    required this.maxScale,
    this.itemScrollController,
    this.itemPositionsListener,
    this.initialScrollIndex = 0,
    this.scrollDirection = Axis.vertical,
    this.reverse = false,
    this.padding,
    this.gestureSpeed = 1,
    this.dragRegionLock = true,
    this.minScale = 1,
    this.doubleTapScale = 2,
    this.doubleTapAnimationDuration = const Duration(milliseconds: 200),
    this.enableDoubleTapZoom = true,
  });

  final ScrollOffsetController scrollOffsetController;
  final ItemScrollController? itemScrollController;
  final ItemPositionsListener? itemPositionsListener;
  final int itemCount, initialScrollIndex;
  final IndexedWidgetBuilder itemBuilder;
  final Axis scrollDirection;
  final bool reverse, dragRegionLock, enableDoubleTapZoom;
  final EdgeInsets? padding;
  final double minScale, maxScale, doubleTapScale, gestureSpeed;
  final Duration doubleTapAnimationDuration;

  @override
  State<ReaderZoomList> createState() => _ReaderZoomListState();
}

class _ReaderZoomListState extends State<ReaderZoomList>
    with SingleTickerProviderStateMixin {
  late final AnimationController _zoom;
  double _scale = 1, _base = 1, _target = 1;
  double _main = 0, _cross = 0;
  Offset _tap = Offset.zero;
  Size _viewport = Size.zero;
  Widget? _list;
  bool get _vertical => widget.scrollDirection == Axis.vertical;

  @override
  void initState() {
    super.initState();
    _zoom = AnimationController(vsync: this)..addListener(_tick);
  }

  @override
  void didUpdateWidget(ReaderZoomList oldWidget) {
    super.didUpdateWidget(oldWidget);
    _list = null;
    if (_scale < widget.minScale ||
        _scale > widget.maxScale ||
        oldWidget.scrollDirection != widget.scrollDirection ||
        oldWidget.reverse != widget.reverse) {
      _zoom.stop();
      _scale = 1;
      _main = _cross = 0;
    }
  }

  @override
  void dispose() {
    _zoom.dispose();
    super.dispose();
  }

  // Express both reading directions as distances from the leading edge.
  Offset _axes(Offset point) {
    final main = _vertical ? point.dy : point.dx;
    final length = _vertical ? _viewport.height : _viewport.width;
    return Offset(
      widget.reverse ? length - main : main,
      _vertical ? point.dx : point.dy,
    );
  }

  void _apply(double requested, Offset focus, Offset delta) {
    final scroll = widget.scrollOffsetController;
    if (!scroll.hasClients) return;
    final next = requested.clamp(widget.minScale, widget.maxScale);
    final length = _vertical ? _viewport.height : _viewport.width;
    final width = _vertical ? _viewport.width : _viewport.height;
    final point = _axes(focus);
    final previous = _axes(focus - delta);

    // Preserve the document position under the previous focal point. Consume
    // motion with the list first, carrying the remainder in the transform.
    final origin =
        scroll.offset + (previous.dx - _main) / _scale - point.dx / next;
    final center = length * (1 - next) / 2;
    final offset = (origin + center / next).clamp(
      scroll.minScrollExtent!,
      scroll.maxScrollExtent,
    );
    final main =
        next <= 1 ? center : ((offset - origin) * next).clamp(2 * center, 0.0);
    final lateral = point.dy - (previous.dy - _cross) * next / _scale;
    final middle = width * (1 - next) / 2;
    final limit =
        widget.dragRegionLock
            ? math.max(0.0, -middle)
            : width * (next / 2 + 1 / 6);
    final cross = lateral.clamp(middle - limit, middle + limit);
    if ((_scale > 1) != (next > 1)) _list = null;
    setState(() {
      _scale = next;
      _main = main;
      _cross = cross;
    });
    scroll.jumpTo(offset);
  }

  void _tick() {
    final progress = Curves.easeInOut.transform(_zoom.value);
    _apply(
      _zoom.isCompleted ? _target : _base + (_target - _base) * progress,
      _tap,
      Offset.zero,
    );
  }

  void _doubleTap() {
    _zoom.stop();
    _base = _scale;
    _target = _scale == 1 ? widget.doubleTapScale : 1;
    if (widget.doubleTapAnimationDuration == Duration.zero) {
      _apply(_target, _tap, Offset.zero);
    } else {
      _zoom.duration = widget.doubleTapAnimationDuration;
      _zoom.forward(from: 0);
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      if (_viewport != constraints.biggest && !_viewport.isEmpty) {
        final factorX = constraints.maxWidth / _viewport.width;
        final factorY = constraints.maxHeight / _viewport.height;
        _main *= _vertical ? factorY : factorX;
        _cross *= _vertical ? factorX : factorY;
      }
      _viewport = constraints.biggest;
      final length = _vertical ? _viewport.height : _viewport.width;
      final shift = widget.reverse ? length * (1 - _scale) - _main : _main;
      return ClipRect(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onDoubleTapDown:
              widget.enableDoubleTapZoom
                  ? (details) => _tap = details.localPosition
                  : null,
          onDoubleTap: widget.enableDoubleTapZoom ? _doubleTap : null,
          onScaleStart: (_) {
            _zoom.stop();
            _base = _scale;
          },
          onScaleUpdate: (details) {
            if (_scale == 1 &&
                details.pointerCount == 1 &&
                _base == 1 &&
                details.scale == 1) {
              return;
            }
            final next = _base * math.pow(details.scale, widget.gestureSpeed);
            _apply(
              next,
              details.localFocalPoint,
              details.focalPointDelta * widget.gestureSpeed,
            );
          },
          child: Transform(
            transform:
                Matrix4.identity()
                  ..translate(
                    _vertical ? _cross : shift,
                    _vertical ? shift : _cross,
                  )
                  ..scale(_scale),
            // Reuse the same list for pan frames and retain its State at 1x.
            child:
                _list ??= ZoomablePositionedList.builder(
                  enableZoom: false,
                  physics:
                      _scale > 1 ? const NeverScrollableScrollPhysics() : null,
                  scrollOffsetController: widget.scrollOffsetController,
                  itemScrollController: widget.itemScrollController,
                  itemPositionsListener: widget.itemPositionsListener,
                  itemCount: widget.itemCount,
                  itemBuilder: widget.itemBuilder,
                  initialScrollIndex: widget.initialScrollIndex,
                  scrollDirection: widget.scrollDirection,
                  reverse: widget.reverse,
                  gestureSpeed: widget.gestureSpeed,
                  padding: widget.padding,
                ),
          ),
        ),
      );
    },
  );
}
