import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../configs/surface_appearance.dart';

/// Resolves a shared, screen-space key light into the direction seen by one
/// glass surface. Keeping the light anchored to the window prevents every
/// control from rendering the same centre-symmetric reflection.
@visibleForTesting
Offset glassLightDirectionForRect(Rect globalBounds, Size screenSize) {
  const fallback = Offset(-0.78, -0.62);
  if (globalBounds.isEmpty || screenSize.isEmpty) return fallback;

  final lightAnchor = Offset(screenSize.width * 0.16, screenSize.height * 0.10);
  final delta = lightAnchor - globalBounds.center;
  if (!delta.dx.isFinite || !delta.dy.isFinite || delta.distance < 1) {
    return fallback;
  }
  return delta / delta.distance;
}

/// An opt-in glass surface for UI hotspots, not a replacement for Material 3.
///
/// With Impeller this uses one backdrop shader for the complete child cluster,
/// so adjacent controls share the same refraction and highlight field. Skia and
/// unsupported devices receive a deterministic blur/tint fallback.
class HotGlassCluster extends StatefulWidget {
  const HotGlassCluster({
    super.key,
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(28)),
    this.fallbackColor,
    this.activeTintAlpha,
    this.activeDarkTintAlpha,
    this.interactive = true,
    this.morphStrength = 0.72,
    this.refraction = 12,
    this.dispersion = 2.2,
    this.fresnel = 1.25,
    this.luminanceBias = 0,
  });

  final Widget child;
  final BorderRadius borderRadius;
  final Color? fallbackColor;

  /// Optional tint used while the runtime shader is active. Keep this below
  /// the fallback opacity so the surface stays transparent without allowing
  /// detailed artwork or text behind a control to compete with its content.
  final double? activeTintAlpha;

  /// Dark surfaces need a denser smoke tint over bright artwork so light
  /// Material foreground roles retain contrast. When omitted, the active
  /// light tint is reused before falling back to the theme default.
  final double? activeDarkTintAlpha;
  final bool interactive;

  /// How far a pressed rounded rectangle moves towards a capsule (or circle
  /// when its bounds are square).
  final double morphStrength;
  final double refraction;
  final double dispersion;
  final double fresnel;
  final double luminanceBias;

  @override
  State<HotGlassCluster> createState() => _HotGlassClusterState();
}

class _HotGlassClusterState extends State<HotGlassCluster>
    with TickerProviderStateMixin {
  static Future<List<ui.FragmentProgram>>? _cachedProgram;

  final _surfaceKey = GlobalKey();
  late final AnimationController _press;
  Future<List<ui.FragmentProgram>>? _program;
  ui.FragmentShader? _shader;
  ui.FragmentShader? _backdropShader;
  late final AnimationController _motion;
  Offset _pointer = const Offset(0.5, 0.5);
  double get _velocity => _motion.value;

  bool get _shaderFilterSupported => ui.ImageFilter.isShaderFilterSupported;

  @override
  void initState() {
    super.initState();
    _motion = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 320),
    );
    _press = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 145),
      reverseDuration: const Duration(milliseconds: 270),
    );
  }

  Future<List<ui.FragmentProgram>> _ensureProgram() {
    return _program ??=
        _cachedProgram ??= Future.wait([
          ui.FragmentProgram.fromAsset('shaders/hot_glass.frag'),
          if (_shaderFilterSupported)
            ui.FragmentProgram.fromAsset('shaders/hot_glass_backdrop.frag'),
        ]);
  }

  @override
  void dispose() {
    _shader?.dispose();
    _backdropShader?.dispose();
    _motion.dispose();
    _press.dispose();
    super.dispose();
  }

  void _setPressed(bool pressed) {
    if (!widget.interactive) return;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    if (reduceMotion) {
      _press.value = 0;
      return;
    }
    if (pressed) {
      _press.forward();
    } else {
      _press.reverse();
    }
  }

  void _trackPointer(PointerEvent event, {bool includeVelocity = true}) {
    if (!widget.interactive || MediaQuery.disableAnimationsOf(context)) return;
    final renderObject =
        _surfaceKey.currentContext?.findRenderObject() as RenderBox?;
    if (renderObject == null || !renderObject.hasSize) return;
    final size = renderObject.size;
    if (size.isEmpty) return;
    final next = Offset(
      (event.localPosition.dx / size.width).clamp(0.0, 1.0),
      (event.localPosition.dy / size.height).clamp(0.0, 1.0),
    );
    final nextVelocity =
        includeVelocity
            ? (event.delta.distance / math.max(size.shortestSide * 0.12, 1))
                .clamp(0.0, 1.0)
            : _velocity * 0.72;
    if (mounted) {
      setState(() {
        _pointer = next;
        _setMotion(nextVelocity);
      });
    }
  }

  void _trackSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !widget.interactive) return;
    _trackPointer(event, includeVelocity: false);
    final speed = (event.scrollDelta.distance / 72).clamp(0.0, 1.0);
    if (mounted) _setMotion(speed);
  }

  double get _morph => (_press.value * widget.morphStrength).clamp(0.0, 1.0);

  void _setRadii(ui.FragmentShader shader, int first) {
    final r = widget.borderRadius;
    shader
      ..setFloat(first, r.topLeft.x)
      ..setFloat(first + 1, r.topRight.x)
      ..setFloat(first + 2, r.bottomRight.x)
      ..setFloat(first + 3, r.bottomLeft.x);
  }

  void _setMotion(double velocity) {
    _motion.stop();
    if (MediaQuery.disableAnimationsOf(context)) {
      _motion.value = 0;
      return;
    }
    _motion.value = velocity;
    _motion.animateTo(0, curve: Curves.easeOutCubic);
  }

  void _configureShader(
    ui.FragmentShader shader,
    Size size,
    Size screen,
    bool dark,
  ) {
    final box = _surfaceKey.currentContext?.findRenderObject() as RenderBox?;
    final light =
        box != null && box.hasSize
            ? glassLightDirectionForRect(
              box.localToGlobal(Offset.zero) & size,
              screen,
            )
            : const Offset(-.78, -.62);
    shader
      ..setFloat(0, size.width)
      ..setFloat(1, size.height)
      ..setFloat(2, _press.value)
      ..setFloat(3, _pointer.dx)
      ..setFloat(4, _pointer.dy)
      ..setFloat(5, _morph);
    _setRadii(shader, 6);
    shader
      ..setFloat(10, widget.fresnel)
      ..setFloat(11, dark ? 1 : 0)
      ..setFloat(12, _velocity)
      ..setFloat(13, light.dx)
      ..setFloat(14, light.dy);
  }

  void _configureBackdrop(ui.FragmentShader shader, bool dark, double density) {
    // Slots 0–1 are supplied by Impeller and 2–5 by the render box at paint time.
    _setRadii(shader, 6);
    shader
      ..setFloat(10, _morph)
      ..setFloat(12, widget.refraction)
      ..setFloat(13, widget.dispersion)
      ..setFloat(14, _press.value)
      ..setFloat(15, _pointer.dx)
      ..setFloat(16, _pointer.dy)
      ..setFloat(17, _velocity)
      ..setFloat(18, dark ? 1 : 0)
      ..setFloat(19, density);
  }

  Widget _materialSurface() {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      key: _surfaceKey,
      color: widget.fallbackColor ?? scheme.surfaceContainer,
      elevation: 2,
      shadowColor: scheme.shadow.withValues(alpha: .22),
      shape: RoundedRectangleBorder(
        borderRadius: widget.borderRadius,
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: .52)),
      ),
      clipBehavior: Clip.antiAlias,
      child: widget.child,
    );
  }

  Widget _surface(SurfaceAppearance appearance, {ui.FragmentShader? shader}) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final highContrast = MediaQuery.maybeOf(context)?.highContrast ?? false;
    final backdrop = _backdropShader;
    final active = backdrop != null;
    final shape = GlassClipper(widget.borderRadius, _morph);
    final dark = theme.brightness == Brightness.dark;
    final screen = MediaQuery.sizeOf(context);
    final baseColor = widget.fallbackColor ?? scheme.surface;
    final componentBaseAlpha =
        theme.brightness == Brightness.dark
            ? widget.activeDarkTintAlpha ?? widget.activeTintAlpha ?? 0.11
            : widget.activeTintAlpha ?? 0.07;
    final activeAlpha = appearance.resolveActiveTintAlpha(
      componentBaseAlpha + widget.luminanceBias,
      highContrast: highContrast,
    );
    final overlay = baseColor.withValues(
      alpha:
          active
              ? activeAlpha
              : appearance.resolveFallbackTintAlpha(highContrast: highContrast),
    );
    final content = ColoredBox(
      color: overlay,
      child: CustomPaint(
        painter:
            shader == null
                ? null
                : _GlassOpticsPainter(
                  shader,
                  (program, size) =>
                      _configureShader(program, size, screen, dark),
                ),
        child: widget.child,
      ),
    );
    if (backdrop != null) {
      _configureBackdrop(backdrop, dark, 1 - appearance.glassTransmission);
    }

    return Listener(
      key: _surfaceKey,
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) {
        _trackPointer(event);
        _setPressed(true);
      },
      onPointerMove: _trackPointer,
      onPointerHover: _trackPointer,
      onPointerUp: (event) {
        _trackPointer(event);
        _setPressed(false);
      },
      onPointerCancel: (_) => _setPressed(false),
      onPointerSignal: _trackSignal,
      child: CustomPaint(
        painter: _GlassShadow(shape, dark),
        child: ClipPath(
          clipper: shape,
          child:
              backdrop == null
                  ? BackdropFilter(
                    filter: ui.ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                    child: content,
                  )
                  : _GlassBackdrop(
                    shader: backdrop,
                    pixelRatio: View.of(context).devicePixelRatio,
                    child: content,
                  ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<SurfaceAppearance>(
        valueListenable: surfaceAppearance,
        builder: (context, appearance, _) {
          if (!appearance.isLiquidGlass || MediaQuery.highContrastOf(context)) {
            return _materialSurface();
          }
          final program = _ensureProgram();
          return AnimatedBuilder(
            animation: Listenable.merge([_press, _motion]),
            builder: (context, _) {
              return FutureBuilder<List<ui.FragmentProgram>>(
                future: program,
                builder: (context, snapshot) {
                  if (!snapshot.hasData) return _surface(appearance);
                  _shader ??= snapshot.requireData[0].fragmentShader();
                  if (_shaderFilterSupported) {
                    _backdropShader ??=
                        snapshot.requireData[1].fragmentShader();
                  }
                  return _surface(appearance, shader: _shader);
                },
              );
            },
          );
        },
      );
}

// Geometry is evaluated in the local paint coordinate system, independently of
// the backdrop texture's size, pixel density or parent render-pass origin.
class _GlassOpticsPainter extends CustomPainter {
  _GlassOpticsPainter(this.shader, this.configure);
  final ui.FragmentShader shader;
  final void Function(ui.FragmentShader, Size) configure;
  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    configure(shader, size);
    canvas.drawRect(Offset.zero & size, Paint()..shader = shader);
  }

  @override
  bool shouldRepaint(covariant _GlassOpticsPainter oldDelegate) => true;
}

// Match glassField() on the CPU for hit testing, clipping and shadows.
// Sampling a quadrant once also keeps square bottom corners on top-only sheets.
class GlassClipper extends CustomClipper<Path> {
  GlassClipper(this.radii, this.morph);
  final BorderRadius radii;
  final double morph;

  late final List<Offset> _arc = List.generate(17, (i) {
    final n = 4.0 - 2.0 * morph;
    final t = i / 16.0;
    final norm = math.pow(math.pow(1 - t, n) + math.pow(t, n), 1 / n);
    return Offset((1 - t) / norm, t / norm);
  });

  @override
  Path getClip(Size size) {
    final cap = size.shortestSide / 2;
    final path = Path();
    void corner(Offset point, Radius radius, Offset start, Offset end) {
      final r = ui.lerpDouble(radius.x.clamp(0.0, cap), cap, morph)!;
      final center = point - (start + end) * r;
      path.lineTo(point.dx - end.dx * r, point.dy - end.dy * r);
      if (r == 0) return;
      for (var i = 1; i < _arc.length; i++) {
        final unit = _arc[i];
        final pos = center + (start * unit.dx + end * unit.dy) * r;
        path.lineTo(pos.dx, pos.dy);
      }
    }

    const up = Offset(0, -1), right = Offset(1, 0);
    const down = Offset(0, 1), left = Offset(-1, 0);
    path.moveTo(size.width / 2, 0);
    corner(Offset(size.width, 0), radii.topRight, up, right);
    corner(Offset(size.width, size.height), radii.bottomRight, right, down);
    corner(Offset(0, size.height), radii.bottomLeft, down, left);
    corner(Offset.zero, radii.topLeft, left, up);
    return path..close();
  }

  @override
  bool shouldReclip(GlassClipper oldClipper) =>
      oldClipper.radii != radii || oldClipper.morph != morph;
}

class _GlassShadow extends CustomPainter {
  const _GlassShadow(this.shape, this.dark);
  final GlassClipper shape;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final path = shape.getClip(size);
    canvas.save();
    canvas.clipPath(
      Path()
        ..fillType = PathFillType.evenOdd
        ..addRect((Offset.zero & size).inflate(36))
        ..addPath(path, Offset.zero),
    );
    canvas.drawShadow(
      path,
      Colors.black.withValues(alpha: dark ? .42 : .21),
      6,
      true,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_GlassShadow oldDelegate) =>
      oldDelegate.dark != dark || shape.shouldReclip(oldDelegate.shape);
}

// A backdrop can cover the entire window even when the glass is a small chip.
// Resolve its actual position after layout, before snapshotting filter uniforms.
class _GlassBackdrop extends SingleChildRenderObjectWidget {
  const _GlassBackdrop({
    required this.shader,
    required this.pixelRatio,
    required super.child,
  });
  final ui.FragmentShader shader;
  final double pixelRatio;

  @override
  _RenderGlassBackdrop createRenderObject(BuildContext context) =>
      _RenderGlassBackdrop(shader, pixelRatio);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderGlassBackdrop renderObject,
  ) {
    renderObject
      ..shader = shader
      ..pixelRatio = pixelRatio
      ..markNeedsPaint();
  }
}

class _RenderGlassBackdrop extends RenderProxyBox {
  _RenderGlassBackdrop(this.shader, this.pixelRatio);
  ui.FragmentShader shader;
  double pixelRatio;

  @override
  bool get alwaysNeedsCompositing => child != null;

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child == null || size.isEmpty) {
      layer = null;
      return;
    }
    final rect = MatrixUtils.transformRect(
      getTransformTo(null),
      Offset.zero & size,
    );
    if (!rect.isFinite || rect.isEmpty) return;
    shader
      ..setFloat(2, rect.left * pixelRatio)
      ..setFloat(3, rect.top * pixelRatio)
      ..setFloat(4, rect.width * pixelRatio)
      ..setFloat(5, rect.height * pixelRatio)
      ..setFloat(11, pixelRatio * rect.width / size.width);
    final backdrop = (layer as BackdropFilterLayer?) ?? BackdropFilterLayer();
    backdrop.filter = ui.ImageFilter.shader(shader);
    layer = backdrop;
    context.pushLayer(backdrop, super.paint, offset);
  }
}
