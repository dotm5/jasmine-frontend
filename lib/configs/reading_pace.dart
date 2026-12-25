/// Page numbers are always chapter order, even for right-to-left readers.
/// An injected monotonic time makes the same policy usable for scroll and taps.
class ReadingPace {
  ReadingPace(
    this.first,
    this.last, {
    required this.step,
    required this.scrolling,
  });
  final int step;
  final bool scrolling;
  int first, last;
  int direction = 1;
  int? _focus;
  int get focus => (_focus ?? first).clamp(first, last);
  void focusOn(int page) => _focus = page.clamp(first, last);

  // Start at the viewport centre. Break ties in the direction of travel.
  Iterable<int> get priority sync* {
    final center = focus;
    yield center;
    for (int n = 1; n <= last - first; n++) {
      final next = center + direction * n, prev = center - direction * n;
      if (visible(next)) yield next;
      if (visible(prev)) yield prev;
    }
  }

  int? _lastTurn;
  int _good = 0;
  int _fast = 0;
  int _delayUntil = 0;
  int _idleUntil = 680;
  int _pauseUntil = 0;
  int? _interval;
  bool get allowDetail => !dragging && (_interval == null || _interval! >= 900);
  bool dragging = false;
  bool paused(int ms) => dragging || ms < _pauseUntil;
  int wait(int ms) => dragging ? -1 : (_delayUntil - ms).clamp(0, 1000);
  int idleWait(int ms) => (_idleUntil - ms).clamp(0, 1500);
  int lookAhead(int ms) {
    if (paused(ms) || ms < _idleUntil) return 0;
    if (_good < 1) return 1;
    return _good >= 2 && (_interval ?? 0) >= 520 ? 3 : 2;
  }

  bool trailing(int i) => i == (direction > 0 ? first - 1 : last + 1);
  bool visible(int i) => i >= first && i <= last;
  int distance(int i) =>
      visible(i) ? 0 : (direction > 0 ? i - last : first - i);
  Iterable<int> ahead(int ms, int length) sync* {
    final n = lookAhead(ms);
    for (int j = 1; j <= n; j++) {
      final i = direction > 0 ? last + j : first - j;
      if (i >= 0 && i < length) yield i;
    }
  }

  void scrub(int ms, bool active) {
    dragging = active;
    _pause(ms);
    _lastTurn = null;
  }

  void _pause(int ms) {
    _good = _fast = 0;
    _interval = null;
    _delayUntil = _pauseUntil = ms + (scrolling ? 380 : 320);
    _idleUntil = ms + 900;
  }

  void move(int lo, int hi, int ms) {
    final delta = lo - first;
    first = lo;
    last = hi;
    if (delta == 0) return;
    final old = _lastTurn;
    _lastTurn = ms;
    final dt = old == null ? null : ms - old;
    final reverse = direction != delta.sign;
    direction = delta.sign;
    if (reverse) {
      _interval = null;
      _good = _fast = 0;
    }
    if (dt != null && dt < (scrolling ? 270 : 240)) {
      _fast++;
    } else {
      _fast = 0;
    }
    if (dragging ||
        delta.abs() > step ||
        _fast >= 2 ||
        (dt != null && dt < 115) ||
        ms < _pauseUntil) {
      _pause(ms);
      return;
    }
    if (!reverse && dt != null && dt >= 300 && dt <= 12000) {
      final recent = _interval;
      _good =
          (recent == null || (dt - recent).abs() * 2 <= recent) ? _good + 1 : 1;
      _interval = recent == null ? dt : (recent * 2 + dt) ~/ 3;
    } else {
      _good = 0;
      _interval = null;
    }
    _delayUntil = ms + (scrolling ? 85 : 45);
    _idleUntil = ms + (_good > 0 ? 135 : 480);
  }
}
