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
  static int _nextKey = DateTime.now().microsecondsSinceEpoch;
  final Map<int, int> _keys = {};
  final Set<int> _readyKeys = {};
  _EnhancedFrames? _uploading;
  int _uploadBytes = 0;
  PageTrace? _firstJob;
  bool _firstCancelled = false;
  void _cancelFirst() {
    if (_firstJob != null && !_firstCancelled) {
      _firstCancelled = true;
      cancelEnhancement(_firstJob!.id);
    }
  }

  Completer<void>? _transferDone;
  int _generation = 0;
  int? _focusWait;
  void _invalidate() {
    _cancelFirst();
    _generation++;
    _focusWait = null;
    _cancel();
  }

  void _clearHybrid({bool release = false}) {
    _keys.clear();
    _readyKeys.clear();
    unawaited(HybridReader.trim(release: release));
  }

  final _time = Stopwatch()..start();
  final Map<int, _Pin> _pins = {};
  final Set<_EnhancedFrames> _waiting = {};
  final Map<_EnhancedFrames, int> _eligible = {};
  static ReaderEnhancement? _current;
  static ReaderEnhancement? forChapter(int id) =>
      _current?.chapter == id ? _current : null;
  final _memory = ReaderMemory();
  bool _pinching = false;
  (int, int)? _pendingView;
  final Map<_EnhancedFrames, ImageInfo> _originals = {};
  final _textures = <int, ValueNotifier<PageTexture?>>{};
  final _owners = <int, _EnhancedFrames>{};

  ValueNotifier<PageTexture?> _slot(int i) =>
      _textures.putIfAbsent(i, () => ValueNotifier<PageTexture?>(null));

  void _present(_EnhancedFrames frame, PageTexture texture) {
    final i = _index(frame);
    if (i == null || _disposed) {
      unawaited(texture.close());
      return;
    }
    final slot = _slot(i);
    final old = slot.value;
    _owners[i] = frame;
    slot.value = texture;
    if (old != null) _retire(old);
  }

  void _retire(PageTexture texture) {
    if (_background &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused) {
      unawaited(texture.close());
      return;
    }
    // Wait for the layer referring to this ID to leave the widget tree.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(texture.close());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _discard(_EnhancedFrames frame) {
    final i = _index(frame);
    if (i == null || _owners[i] != frame) return;
    _owners.remove(i);
    final slot = _textures[i]!;
    final texture = slot.value;
    if (texture == null) return;
    frame._finished = false;
    // Listener removal can run during widget unmount.
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (identical(slot.value, texture)) slot.value = null;
      });
    } else {
      slot.value = null;
    }
    _retire(texture);
  }

  // A pin and a visible widget may listen to the same frame. Count it once.
  int get _residentFourBytes {
    var bytes = 0;
    for (final entry in _originals.entries) {
      if (ReaderMemory.extended(entry.key.page.config!)) {
        bytes += entry.value.sizeBytes * 16;
      }
    }
    return bytes;
  }

  void pinch(bool active) {
    if (_disposed || active == _pinching) return;
    _pinching = active;
    PageTrace.log('event=pace mode=${active ? "pinch" : "resume"}');
    if (active) {
      _timer?.cancel();
      _invalidate();
    } else {
      final pending = _pendingView;
      _pendingView = null;
      if (pending != null) view(pending.$1, pending.$2);
      _wake(40);
    }
  }

  void _retainSource(_EnhancedFrames frame, ImageInfo image) {
    final config = frame.page.config!;
    if (_disposed ||
        (!ReaderMemory.extended(config) &&
            image.image.width *
                    image.image.height *
                    config.factor *
                    config.factor <
                6291456)) {
      return;
    }
    _originals.remove(frame)?.dispose();
    _originals[frame] = image.clone();
  }

  void _dropSources() {
    for (final frame in _owners.values.toList()) {
      _discard(frame);
    }
    for (final image in _originals.values) {
      image.dispose();
    }
    _originals.clear();
  }

  // Flutter can keep several list children alive beyond the viewport. Restore
  // their small original frames once they leave both visible and prefetch sets.
  void _trimOffscreen({bool background = false}) {
    for (final frame in _originals.keys.toList()) {
      final i = _index(frame);
      if (i == null || _pins.containsKey(i)) continue;
      if (pace.visible(i) &&
          !(background && ReaderMemory.extended(frame.page.config!))) {
        continue;
      }
      final image = _originals.remove(frame);
      if (image != null) {
        _discard(frame);
        frame.restore(image);
      }
    }
  }

  int get now => _time.elapsedMilliseconds;
  Timer? _timer;
  _EnhancedFrames? _running;
  PageTrace? _task;
  bool _background = false,
      _disposed = false,
      _cancelled = false,
      _fallback = false;
  int? _blockedDistance;
  int? _index(_EnhancedFrames f) => indices[f.page.imageName];
  void _cancel() {
    if (_task != null && !_cancelled) {
      _cancelled = true;
      cancelEnhancement(_task!.id);
    }
  }

  bool _keepBehind(int i) {
    final config = currentUpscale;
    return config != null &&
        ReaderMemory.extended(config) &&
        HybridReader.available &&
        pace.trailing(i) &&
        _pins[i]?.enhanced == true &&
        _memory.prefetchDelay(now) == 0 &&
        !_background &&
        !_pinching;
  }

  void _unpin(int index) => _pins.remove(index)?.release();
  void _flush() {
    for (final i in _pins.keys.toList()) {
      _unpin(i);
    }
  }

  void _reset() {
    _clearHybrid();
    _dropSources();
    _invalidate();
    _flush();
    _blockedDistance = null;
    _fallback = false;
    _waiting.removeWhere((f) => f.page.config != currentUpscale);
    _eligible.clear();
    _wake();
  }

  @override
  void didHaveMemoryPressure() {
    _clearHybrid(release: true);
    _memory.pressure(now, ahead: false);
    _cancelFirst();
    _generation++;
    if (_task?.ahead == true || _task?.factor == 4) _cancel();
    _flush();
    _trimOffscreen();
    _wake();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _background = state != AppLifecycleState.resumed;
    if (!_background) warmReader('resume');
    if (_background) {
      if (state == AppLifecycleState.paused) _clearHybrid(release: true);
      _invalidate();
      _flush();
      _trimOffscreen(
        background:
            state == AppLifecycleState.paused ||
            state == AppLifecycleState.hidden,
      );
    }
    _wake();
  }

  void dispose() {
    _disposed = true;
    _cancelFirst();
    _clearHybrid();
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
    _invalidate();
    _flush();
    PageTrace.log('event=pace mode=${active ? "scrub" : "settle"}');
    _wake();
  }

  void view(int first, int last, {int? focus}) {
    if (_disposed || first < 0 || first >= images.length) return;
    last = last.clamp(first, images.length - 1);
    if (_pinching) {
      _pendingView = (first, last);
      return;
    }
    if (first == pace.first && last == pace.last) {
      if (focus != null && pace.focus != focus) {
        pace.focusOn(focus);
        _wake();
      }
      return;
    }
    final before = pace.first, end = pace.last;
    final wasPaused = pace.paused(now);
    pace.move(first, last, now);
    pace.focusOn(focus ?? (first + last) ~/ 2);
    _focusWait = null;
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
      _generation++;
      PageTrace.log('event=pace mode=skip page=${first + 1}');
    }
    for (final i in _pins.keys.toList()) {
      if (paused ||
          (pace.distance(i) < 0 && !_keepBehind(i)) ||
          pace.distance(i) > 3) {
        _unpin(i);
      } else if (pace.visible(i) &&
          (i < before || i > end) &&
          _pins[i]!.enhanced) {
        PageTrace.log('event=cache_hit page=${i + 1}');
      }
    }
    if (_uploading != null) {
      final i = _index(_uploading!);
      if (paused || i == null || (!pace.visible(i) && !_pins.containsKey(i))) {
        _cancelFirst();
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
    _discard(frame);
    _originals.remove(frame)?.dispose();
    _waiting.remove(frame);
    _eligible.remove(frame);
    if (_running == frame) _cancel();
    if (_uploading == frame) _cancelFirst();
  }

  void _wake([int delay = 0]) {
    _timer?.cancel();
    if (!_disposed && !_background && !_pinching && delay >= 0) {
      _timer = Timer(Duration(milliseconds: delay), _pump);
    }
  }

  void _pin(int index, {_EnhancedFrames? existing}) {
    final provider = PageImageProvider(chapter, images[index]);
    final stream =
        existing == null
            ? provider.resolve(ImageConfiguration.empty)
            : (ImageStream()..setCompleter(existing));
    final listener = ImageStreamListener(
      (info, _) {
        final pin = _pins[index];
        final direct = _textures[index]?.value;
        if (pin != null && direct != null) {
          pin.bytes = direct.width * direct.height * 4;
          pin.enhanced = true;
        } else if (pin != null && info.scale > provider.scale) {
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

    final extended = ReaderMemory.extended(config);
    final pipeline = extended && HybridReader.available;
    final budget =
        !extended
            ? ReaderMemory.normal
            : pipeline
            ? ReaderMemory.fourWindow
            : ReaderMemory.legacyWindow;
    // When a skip settles, timestamp every eligible page together, even
    // if a second viewport update never arrives.
    final tick = _time.elapsedMicroseconds;
    for (final frame in _waiting) {
      if (pace.visible(_index(frame) ?? -1)) {
        _eligible.putIfAbsent(frame, () => tick);
      }
    }
    for (final i in pace.priority) {
      final frame = find(i);
      if (frame == null) {
        // A large cover can finish decoding just after the neighbouring
        // page. Give it one frame, without waiting for network I/O.
        if (pipeline &&
            i == pace.focus &&
            _uploading == null &&
            _keys[i] == null &&
            _waiting.isNotEmpty) {
          final left = 36 - (time - (_focusWait ??= time));
          if (left > 0) {
            _wake(left);
            return;
          }
        }
        continue;
      }
      if (_uploading != null &&
          (!pipeline ||
              !ReaderMemory.canOverlap(
                _residentFourBytes,
                _uploadBytes,
                frame.targetBytes,
                ProcessInfo.currentRss,
              ))) {
        return;
      }
      if (extended) {
        final bytes = frame.targetBytes;
        if (_memory.deferVisible(time, bytes, hybrid: pipeline)) continue;
        if (!ReaderMemory.fitsWindow(
          _residentFourBytes,
          bytes,
          budget: budget,
        )) {
          // Reclaim speculative frames before deferring a visible one.
          for (final j in _pins.keys.toList()) {
            if (!pace.visible(j)) _unpin(j);
          }
          _trimOffscreen();
          if (!ReaderMemory.fitsWindow(
            _residentFourBytes,
            bytes,
            budget: budget,
          )) {
            return;
          }
        }
      }
      _run(frame, i, false);
      return;
    }
    // A second speculative page is allowed only during stable reading.
    // Never hold up a visible frame to feed the second lane.
    if (_uploading != null &&
        (_firstCancelled ||
            !pipeline ||
            _firstJob?.ahead != true ||
            pace.lookAhead(time) < 2)) {
      return;
    }
    final retry = _memory.prefetchDelay(time);
    if (retry > 0) {
      _wake(retry);
      return;
    }
    if (!config.hardware || _fallback) return;
    final idle = pace.idleWait(time);
    if (idle > 0) {
      _wake(idle);
      return;
    }
    final wanted =
        pace
            .ahead(time, images.length)
            .take(config.factor >= 4 && !extended ? 1 : 3)
            .toSet();
    for (final i in _pins.keys.toList()) {
      if (!pace.visible(i) && !wanted.contains(i) && !_keepBehind(i)) _unpin(i);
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
      if (_uploading != null && _index(_uploading!) == i) {
        used += _uploadBytes;
        continue;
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
      if (_uploading != null &&
          !ReaderMemory.canOverlap(
            _residentFourBytes,
            _uploadBytes,
            size,
            ProcessInfo.currentRss,
          )) {
        return;
      }
      if (size == 0 ||
          used + size > budget ||
          (extended &&
              !ReaderMemory.fitsWindow(
                _residentFourBytes,
                size,
                budget: budget,
              ))) {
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
    if (frame.page.config?.hardware == true) warmReader('recovery');
    final canRun = frame.largeEnough;
    final since = _eligible.remove(frame);
    final trace = PageTrace(
      index + 1,
      frame.page.config!.factor,
      ahead,
      cacheKey: _keys.putIfAbsent(index, () => ++_nextKey),
      preferNis: ahead && pace.allowDetail,
      replay: _readyKeys.contains(index),
      focused: !ahead && index == pace.focus,
      backlogUs: since == null ? 0 : _time.elapsedMicroseconds - since,
    );
    final generation = _generation;
    trace.previousUpload = _transferDone?.future;
    trace.paired = trace.previousUpload != null;
    if ((!ahead || pace.lookAhead(now) >= 2) &&
        HybridReader.available &&
        ReaderMemory.extended(frame.page.config!)) {
      trace.onUpload = () {
        if (_uploading != null ||
            _running != frame ||
            _cancelled ||
            _disposed ||
            _background ||
            _pinching ||
            generation != _generation ||
            (!pace.visible(index) && !(ahead && _pins.containsKey(index)))) {
          return;
        }
        _firstJob = trace;
        _firstCancelled = false;
        _uploading = frame;
        _transferDone = Completer<void>();
        _uploadBytes = frame.targetBytes;
        _task = null;
        _running = null;
        _wake();
      };
    }
    _task = trace;
    try {
      await frame.process(
        trace,
        () =>
            !_disposed &&
            !_background &&
            !_pinching &&
            generation == _generation &&
            (_uploading == frame
                ? !_firstCancelled &&
                    (pace.visible(index) || (ahead && _pins.containsKey(index)))
                : !_cancelled),
        () => !_disposed,
      );
      if (!_disposed && frame.page.config == currentUpscale) {
        if (trace.result == 'ok' &&
            trace.factor == 4 &&
            trace.model != 'base' &&
            generation == _generation) {
          // A visible frame may have been decoded without a speculative pin.
          // Reuse the existing completer to keep one adjacent page for reversals.
          if (!ahead &&
              pace.visible(index) &&
              !_pins.containsKey(index) &&
              _originals.containsKey(frame) &&
              _memory.prefetchDelay(now) == 0) {
            _pin(index, existing: frame);
          }
          _readyKeys.add(index);
        }
        if (trace.result == 'pressure') {
          _memory.pressure(now, ahead: ahead);
          _flush();
          _trimOffscreen();
          if (frame.ready) _waiting.add(frame);
          return;
        }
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
      if (_uploading == frame) {
        _uploading = null;
        _firstJob = null;
        _transferDone?.complete();
        _transferDone = null;
        _uploadBytes = 0;
      } else if (_running == frame) {
        _task = null;
        _running = null;
      }
      _wake();
    }
  }
}
