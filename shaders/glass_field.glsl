// Coordinates and radii in logical pixels. Corners run clockwise from top left.
// The outer contour is an Lp arc joined tangentially to four straight spans.
// Dividing the implicit distance by |gradient| gives a first-order Euclidean
// SDF at the contour, so the bevel has the same width on a diagonal.
vec3 glassField(vec2 p, vec2 halfSize, vec4 radii, float morph) {
  float cap = min(halfSize.x, halfSize.y);
  float corner = p.y < 0.0 ? (p.x < 0.0 ? radii.x : radii.y)
                           : (p.x < 0.0 ? radii.w : radii.z);
  float radius = mix(clamp(corner, 0.0, cap), cap, morph);
  vec2 d = abs(p) - halfSize;
  vec2 q = d + vec2(radius);
  if (min(q.x, q.y) <= 0.0 || radius < 0.001) {
    vec2 axis = d.x > d.y ? vec2(sign(p.x), 0.0) : vec2(0.0, sign(p.y));
    return vec3(axis, max(d.x, d.y));
  }
  // Scale before exponentiation to keep even subpixel corners well-conditioned.
  float n = mix(4.0, 2.0, morph);
  float scale = max(max(q.x, q.y), 0.0001);
  vec2 unit = q / scale;
  vec2 powers = pow(unit, vec2(n));
  float norm = pow(powers.x + powers.y, 1.0 / n);
  vec2 gradient = pow(unit / norm, vec2(n - 1.0));
  float invLen = 1.0 / max(length(gradient), 0.0001);
  return vec3(sign(p) * gradient * invLen, (scale * norm - radius) * invLen);
}

// Circular bevel cross-section, flat at its inner tangent.
vec3 glassNormal(vec3 field, vec2 halfSize, float press) {
  float width = min(11.0 + 2.0 * press, 0.48 * min(halfSize.x, halfSize.y));
  float slope = clamp(1.0 + field.z / max(width, 0.001), 0.0, 0.999);
  return vec3(field.xy * slope, sqrt(max(1.0 - slope * slope, 0.0)));
}
