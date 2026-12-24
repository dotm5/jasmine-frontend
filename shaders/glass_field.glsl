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
  // Project once along the implicit normal and re-evaluate the residual.
  // This keeps the bevel width even through the shoulder of a quartic corner.
  vec2 outward = gradient * invLen;
  float distance = (scale * norm - radius) * invLen;
  if (distance > -16.0 && distance < 1.0) {
    vec2 hit = max((q - distance * outward) / radius, vec2(0.0));
    vec2 slope = pow(hit, vec2(n - 1.0));
    distance += (dot(hit, slope) - 1.0) * radius / max(n * dot(slope, outward), 0.001);
    outward = slope / max(length(slope), 0.001);
  }
  return vec3(sign(p) * outward, distance);
}

// Elliptical shoulder. Pressure broadens the tangent, lowering the crown.
vec3 glassNormal(vec3 field, vec2 halfSize, float press) {
  float width = min(12.0 + 2.5 * press, 0.48 * min(halfSize.x, halfSize.y));
  float s = clamp(1.0 + field.z / max(width, 0.001), 0.0, 0.999);
  vec2 slope = normalize(vec2(s * (0.90 - 0.22 * press), sqrt(1.0 - s * s)));
  return vec3(field.xy * slope.x, slope.y);
}
