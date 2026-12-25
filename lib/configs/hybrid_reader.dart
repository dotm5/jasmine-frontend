import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/widgets.dart';

import 'page_acceleration.dart';
import 'page_trace.dart';

typedef _Run =
    Pointer<Uint8> Function(
      Pointer<Uint8>,
      Int32,
      Int32,
      Int32,
      Int32,
      Uint64,
      Uint64,
      Pointer<Uint64>,
    );
typedef _Unmap = Void Function(Pointer<Uint8>, UintPtr, Int32);
typedef _Cache = Int32 Function(Pointer<Utf8>);
typedef _Trim = Void Function(Int32);
typedef _Cancel = Void Function(Uint64);
typedef _Warm = Int32 Function(Int32);

/// Optional arm64 library. The standard build and older Snapdragon APKs
/// continue to use the existing native backend.
final class HybridReader {
  static final DynamicLibrary? _library = _open();
  static DynamicLibrary? _open() {
    if (!snapdragonEdition || !Platform.isAndroid) return null;
    try {
      final lib = DynamicLibrary.open('libjasmine_sr.so');
      final supported = lib.lookupFunction<Int32 Function(), int Function()>(
        'jasmine_htp_supported',
      );
      if (supported() != 1) return null;
      return [
            'sr_run',
            'sr_pipeline',
            'sr_unmap',
            'jasmine_htp_cache',
            'sr_cancel',
            'sr_warm',
            'sr_trim',
          ].every(lib.providesSymbol)
          ? lib
          : null;
    } catch (_) {
      return null;
    }
  }

  static bool get available => _library != null;
  static final _preparing =
      _library?.providesSymbol('sr_preparing') == true
          ? _library!.lookupFunction<
            Int32 Function(Uint64, Int32),
            int Function(int, int)
          >('sr_preparing')
          : null;

  static bool preparing(int job, bool active) =>
      _preparing?.call(job, active ? 1 : 0) == 1;
  static void cancel(int id) =>
      _library?.lookupFunction<_Cancel, void Function(int)>('sr_cancel')(id);
  static void free(Pointer<Uint8> p, int length, int descriptor) =>
      _library!.lookupFunction<_Unmap, void Function(Pointer<Uint8>, int, int)>(
        'sr_unmap',
      )(p, length, descriptor - 1);
  static final lease = ReaderWarmup(_prepare, () => _trim(true));

  static Future<void> trim({bool release = false}) =>
      release ? lease.release() : _trim(false);

  static Future<void> _trim(bool release) async {
    if (available) {
      await Isolate.run(() {
        _library?.lookupFunction<_Trim, void Function(int)>('sr_trim')(
          release ? 1 : 0,
        );
      });
    }
  }

  static Future<void> _prepare(String origin) async {
    if (available) {
      await Future.wait([
        Isolate.run(() {
          final lib = _library!;
          if (!lib.providesSymbol('sr_warm_gpu')) return;
          final watch = Stopwatch()..start();
          final mask =
              lib.lookupFunction<Int32 Function(), int Function()>(
                'sr_warm_gpu',
              )();
          PageTrace.log(
            'event=warm origin=$origin device=gpu mask=$mask warm_us=${watch.elapsedMicroseconds}',
          );
        }),
        Isolate.run(() {
          final watch = Stopwatch()..start();
          var cached = false;
          try {
            final path =
                '${Directory.systemTemp.path}/jasmine-v75-234'.toNativeUtf8();
            try {
              final base = DynamicLibrary.open('libjasmine_htp.so');
              bool configure(DynamicLibrary lib) =>
                  lib.lookupFunction<_Cache, int Function(Pointer<Utf8>)>(
                    'jasmine_htp_cache',
                  )(path) ==
                  1;
              cached = configure(base) && configure(_library!);
            } finally {
              malloc.free(path);
            }
          } catch (_) {
            // Graph caching is optional on older packages.
          }
          final mask = _library!.lookupFunction<_Warm, int Function(int)>(
            'sr_warm',
          )(3);
          PageTrace.log(
            'event=warm origin=$origin device=npu mask=$mask disk=${cached ? 1 : 0} warm_us=${watch.elapsedMicroseconds}',
          );
        }),
      ]);
    }
  }

  static (Pointer<Uint8>, List<int>) run(
    Pointer<Uint8> input,
    int w,
    int h,
    int factor,
    bool nis,
    int job,
    int key,
  ) {
    final stats = calloc<Uint64>(17);
    try {
      final p = _library!.lookupFunction<
        _Run,
        Pointer<Uint8> Function(
          Pointer<Uint8>,
          int,
          int,
          int,
          int,
          int,
          int,
          Pointer<Uint64>,
        )
      >('sr_pipeline')(input, w, h, factor, nis ? 1 : 0, job, key, stats);
      return (p, stats.asTypedList(17).toList());
    } finally {
      calloc.free(stats);
    }
  }
}

/// Serialise graph creation and destruction, never block route transitions.
/// Detail pages are speculative. Keep the graphs only for a short hand-off.
class ReaderWarmup with WidgetsBindingObserver {
  ReaderWarmup(this._prepare, this._close);
  final Future<void> Function(String) _prepare;
  final Future<void> Function() _close;
  Future<void> _tail = Future.value();
  bool _requested = false;
  bool _observing = false;
  int _readers = 0;
  Timer? _expiry;

  Future<void> _schedule(Future<void> Function() run) {
    _tail = _tail.then((_) => run()).catchError((Object error) {
      PageTrace.log('event=warm_error');
    });
    return _tail;
  }

  void _idle() {
    _expiry?.cancel();
    if (_readers == 0 && _requested) {
      _expiry = Timer(const Duration(seconds: 30), release);
    }
  }

  void enter() {
    _readers++;
    _expiry?.cancel();
  }

  void leave() {
    assert(_readers > 0);
    _readers--;
    _idle();
  }

  Future<void> request(String origin) {
    final binding = WidgetsBinding.instance;
    if (binding.lifecycleState == AppLifecycleState.paused ||
        binding.lifecycleState == AppLifecycleState.hidden) {
      return _tail;
    }
    if (!_observing) {
      binding.addObserver(this);
      _observing = true;
    }
    if (_requested && _readers > 0) return _tail;
    final already = _requested;
    _requested = true;
    _idle();
    if (already) return _tail;
    return _schedule(() => _prepare(origin));
  }

  Future<void> release() {
    _expiry?.cancel();
    if (_observing) {
      WidgetsBinding.instance.removeObserver(this);
      _observing = false;
    }
    if (!_requested) return _tail;
    _requested = false;
    return _schedule(_close);
  }

  @override
  void didHaveMemoryPressure() => unawaited(release());
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(release());
    }
  }
}
