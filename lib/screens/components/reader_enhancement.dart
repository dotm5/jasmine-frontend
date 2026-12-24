part of 'images.dart';

class _Pin {
  final ImageStream stream;
  final ImageStreamListener listener;
  int bytes = 0;
  bool enhanced = false;
  _Pin(this.stream, this.listener);
  void release() => stream.removeListener(listener);
}

/// One queue per reader. The normal ImageProvider key shares work between the
/// scroll list, gallery and look-ahead. Pins hold live completers, not copies.
class ReaderEnhancement with WidgetsBindingObserver {
  ReaderEnhancement(
    this.chapter,
    this.images,
    int start, {
    required bool scrolling,
    required bool spread,
  }) : pace = ReadingPace(
         spread ? start ~/ 2 * 2 : start,
         spread ? start ~/ 2 * 2 + 1 : start,
         step: spread ? 2 : 1,
         scrolling: scrolling,
       ),
       indices = {for (var i = 0; i < images.length; i++) images[i]: i} {
    _current = this;
    PageTrace.history.clear();
    WidgetsBinding.instance.addObserver(this);
    upscaleRevision.addListener(_reset);
    _wake();
  }
  final int chapter;
  final List<String> images;
  final Map<String, int> indices;
  final ReadingPace pace;
  final token = Object();
  final _time = Stopwatch()..start();
  final Map<int, _Pin> _pins = {};
  final Set<_EnhancedFrames> _waiting = {};
  final Map<_EnhancedFrames, int> _eligible = {};
  static ReaderEnhancement? _current;
  static ReaderEnhancement? forChapter(int id) =>
      _current?.chapter == id ? _current : null;
  static const budget = 96 * 1024 * 1024;
  bool _pinching = false;
  (int, int)? _pendingView;
  final Map<_EnhancedFrames, ImageInfo> _originals = {};

  void pinch(bool active) {
    if (_disposed || active == _pinching) return;
    _pinching = active;
    PageTrace.log('event=pace mode=${active ? "pinch" : "resume"}');
    if (active) {
      _timer?.cancel();
      _cancel();
    } else {
      final pending = _pendingView;
      _pendingView = null;
      if (pending != null) view(pending.$1, pending.$2);
      _wake(40);
    }
  }

  void _retainSource(_EnhancedFrames frame, ImageInfo image) {
    if (_disposed ||
        image.image.width *
                image.image.height *
                frame.page.config!.factor *
                frame.page.config!.factor <
            6291456) {
      return;
    }
    _originals.remove(frame)?.dispose();
    _originals[frame] = image.clone();
  }

  void _dropSources() {
    for (final image in _originals.values) {
      image.dispose();
    }
    _originals.clear();
  }

  // Flutter can keep several list children alive beyond the viewport. Restore
  // their small original frames once they leave both visible and prefetch sets.
  void _trimOffscreen() {
    for (final frame in _originals.keys.toList()) {
      final i = _index(frame);
      if (i == null || pace.visible(i) || _pins.containsKey(i)) continue;
      final image = _originals.remove(frame);
      if (image != null) frame.restore(image);
    }
  }

  int get now => _time.elapsedMilliseconds;
  Timer? _timer;
  _EnhancedFrames? _running;
  PageTrace? _task;
  bool _background = false,
      _disposed = false,
      _cancelled = false,
      _lowMemory = false,
      _fallback = false;
  int? _blockedDistance;
  int? _index(_EnhancedFrames f) => indices[f.page.imageName];
  void _cancel() {
    if (_task != null && !_cancelled) {
      _cancelled = true;
      cancelEnhancement(_task!.id);
    }
  }

  void _unpin(int index) => _pins.remove(index)?.release();
  void _flush() {
    for (final i in _pins.keys.toList()) {
      _unpin(i);
    }
  }

  void _reset() {
    _dropSources();
    _cancel();
    _flush();
    _blockedDistance = null;
    _fallback = false;
    _waiting.removeWhere((f) => f.page.config != currentUpscale);
    _eligible.clear();
    _wake();
  }

  @override
  void didHaveMemoryPressure() {
    _lowMemory = true;
    if (_task?.ahead == true) _cancel();
    _flush();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _background = state != AppLifecycleState.resumed;
    if (_background) {
      _cancel();
      _flush();
    }
    _wake();
  }

  void dispose() {
    _disposed = true;
    _dropSources();
    _timer?.cancel();
    _cancel();
    _flush();
    _waiting.clear();
    _eligible.clear();
    WidgetsBinding.instance.removeObserver(this);
    upscaleRevision.removeListener(_reset);
    if (_current == this) _current = null;
  }

  void scrub(bool active) {
    if (_disposed || pace.dragging == active) return;
    pace.scrub(now, active);
    _cancel();
    _flush();
    PageTrace.log('event=pace mode=${active ? "scrub" : "settle"}');
    _wake();
  }

  void view(int first, int last) {
    if (_disposed || first < 0 || first >= images.length) return;
    last = last.clamp(first, images.length - 1);
    if (_pinching) {
      _pendingView = (first, last);
      return;
    }
    if (first == pace.first && last == pace.last) return;
    final before = pace.first, end = pace.last;
    final wasPaused = pace.paused(now);
    pace.move(first, last, now);
    _blockedDistance = null;
    final paused = pace.paused(now);
    for (final frame in _waiting) {
      if (!paused && pace.visible(_index(frame) ?? -1)) {
        _eligible.putIfAbsent(frame, () => _time.elapsedMicroseconds);
      } else {
        _eligible.remove(frame);
      }
    }
    if (!wasPaused && paused) {
      PageTrace.log('event=pace mode=skip page=${first + 1}');
    }
    for (final i in _pins.keys.toList()) {
      if (paused || pace.distance(i) < 0 || pace.distance(i) > 3) {
        _unpin(i);
      } else if (pace.visible(i) &&
          (i < before || i > end) &&
          _pins[i]!.enhanced) {
        PageTrace.log('event=cache_hit page=${i + 1}');
      }
    }
    if (_running != null) {
      final i = _index(_running!);
      if (paused || i == null || (!pace.visible(i) && !_pins.containsKey(i))) {
        _cancel();
      }
    }
    _wake();
  }

  void enqueue(_EnhancedFrames frame) {
    if (_disposed || !_waiting.add(frame)) return;
    final index = _index(frame);
    if (index != null && pace.visible(index) && !pace.paused(now)) {
      _eligible[frame] = _time.elapsedMicroseconds;
    }
    if (index != null &&
        pace.visible(index) &&
        _running != null &&
        !pace.visible(_index(_running!) ?? -1)) {
      _cancel();
    }
    _wake();
  }

  void detach(_EnhancedFrames frame) {
    _originals.remove(frame)?.dispose();
    _waiting.remove(frame);
    _eligible.remove(frame);
    if (_running == frame) _cancel();
  }

  void _wake([int delay = 0]) {
    _timer?.cancel();
    if (!_disposed && !_background && !_pinching && delay >= 0) {
      _timer = Timer(Duration(milliseconds: delay), _pump);
    }
  }

  void _pin(int index) {
    final provider = PageImageProvider(chapter, images[index]);
    final stream = provider.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (info, _) {
        final pin = _pins[index];
        if (pin != null && info.scale > provider.scale) {
          pin.bytes = info.image.width * info.image.height * 4;
          pin.enhanced = true;
        } else if (stream.completer case final _EnhancedFrames frame) {
          if (frame._finished) {
            scheduleMicrotask(() {
              if (_pins[index]?.stream == stream) {
                _unpin(index);
                _blockedDistance = pace.distance(index);
              }
            });
          }
        }
        _wake();
        info.dispose();
      },
      onError: (Object error, StackTrace? stack) {
        scheduleMicrotask(() {
          if (_pins[index]?.stream != stream) return;
          _unpin(index);
          _blockedDistance = pace.distance(index);
          _wake();
        });
      },
    );
    _pins[index] = _Pin(stream, listener);
    stream.addListener(listener);
  }

  // Only one speculative decode at a time; account for actual output sizes.
  void _pump() {
    final config = currentUpscale;
    if (_disposed ||
        _background ||
        _pinching ||
        config == null ||
        _running != null) {
      return;
    }
    _trimOffscreen();
    final time = now;
    final wait = pace.wait(time);
    if (wait != 0) {
      _wake(wait);
      return;
    }
    _waiting.removeWhere((f) => !f.ready);
    _eligible.removeWhere((f, _) => !_waiting.contains(f));
    _EnhancedFrames? find(int index) {
      for (final f in _waiting) {
        if (_index(f) == index) return f;
      }
      return null;
    }

    for (var i = pace.first; i <= pace.last; i++) {
      final frame = find(i);
      if (frame != null) {
        _run(frame, i, false);
        return;
      }
    }
    if (!config.hardware || _lowMemory || _fallback) return;
    final idle = pace.idleWait(time);
    if (idle > 0) {
      _wake(idle);
      return;
    }
    final wanted =
        pace
            .ahead(time, images.length)
            .take(config.factor >= 4 ? 1 : 3)
            .toSet();
    for (final i in _pins.keys.toList()) {
      if (!pace.visible(i) && !wanted.contains(i)) _unpin(i);
    }
    var used = 0;
    for (final i in wanted) {
      if (pace.distance(i) >= (_blockedDistance ?? 4)) break;
      final pin = _pins[i];
      if (pin == null) {
        if (used >= budget) break;
        _pin(i);
        return;
      }
      if (pin.enhanced) {
        if (used + pin.bytes > budget) {
          _blockedDistance = pace.distance(i);
          _unpin(i);
          continue;
        }
        used += pin.bytes;
        continue;
      }
      final frame = find(i);
      if (frame == null) return;
      final size = frame.targetBytes;
      if (size == 0 || used + size > budget) {
        _blockedDistance = pace.distance(i);
        _unpin(i);
        break;
      }
      pin.bytes = size;
      _run(frame, i, true);
      return;
    }
  }

  Future<void> _run(_EnhancedFrames frame, int index, bool ahead) async {
    _waiting.remove(frame);
    _running = frame;
    _cancelled = false;
    final canRun = frame.largeEnough;
    final since = _eligible.remove(frame);
    final trace = PageTrace(
      index + 1,
      frame.page.config!.factor,
      ahead,
      backlogUs: since == null ? 0 : _time.elapsedMicroseconds - since,
    );
    _task = trace;
    try {
      await frame.process(
        trace,
        () => !_cancelled && !_disposed && !_background,
        () => !_disposed,
      );
      if (!_disposed && frame.page.config == currentUpscale) {
        if (trace.result == 'ok' &&
            trace.engine == 'CPU' &&
            frame.page.config!.hardware &&
            trace.nativeUs > 0 &&
            trace.tiles == 0 &&
            canRun) {
          _fallback = true;
        }
        if (trace.result == 'ok' && _pins.containsKey(index)) {
          _pins[index]!.enhanced = true;
        } else if (trace.result != 'cancel' &&
            trace.result != 'ok' &&
            _pins.containsKey(index)) {
          _blockedDistance = pace.distance(index);
          _unpin(index);
        }
        if (trace.result == 'cancel' && frame.ready) _waiting.add(frame);
      }
    } finally {
      _task = null;
      _running = null;
      _wake();
    }
  }
}
