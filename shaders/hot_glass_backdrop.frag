#version 460 core
#include <flutter/runtime_effect.glsl>
precision highp float;
#include "glass_field.glsl"
out vec4 fragColor;
// The engine owns u_size and u_texture. u_bounds is the surface in device pixels.
uniform vec2 u_size;
uniform vec4 u_bounds;
uniform vec4 u_radii;
uniform float u_morph;
uniform float u_pixel_ratio;
uniform float u_refraction;
uniform float u_dispersion;
uniform float u_press;
uniform vec2 u_pointer;
uniform float u_velocity;
uniform sampler2D u_texture;

vec4 sampleAt(vec2 uv) {
  vec2 inset = vec2(0.5) / u_size;
  return texture(u_texture, clamp(uv, inset, vec2(1.0) - inset));
}

vec2 raySlope(vec3 normal, float indexOfRefraction) {
  vec3 ray = refract(vec3(0.0, 0.0, -1.0), normal, 1.0 / indexOfRefraction);
  return ray.xy / max(-ray.z, 0.25);
}

void main() {
  vec2 pixel = FlutterFragCoord().xy;
  vec2 origin = u_bounds.xy;
  // Some compositing passes supply a tightly cropped texture.
  if (all(lessThanEqual(abs(u_size - u_bounds.zw), vec2(2.0)))) {
    origin = vec2(0.0);
  }
  vec2 halfSize = max(u_bounds.zw * 0.5 / u_pixel_ratio, vec2(0.5));
  vec2 p = (pixel - origin) / u_pixel_ratio - halfSize;
  vec3 field = glassField(p, halfSize, u_radii, u_morph);
  vec3 normal = glassNormal(field, halfSize, u_press);
  float depth = min(u_refraction, 0.42 * min(halfSize.x, halfSize.y));
  depth *= 0.78 + 0.18 * u_press + 0.04 * u_velocity;
  vec2 texel = vec2(u_pixel_ratio) / u_size;
  vec2 tilt = (u_pointer - vec2(0.5)) * u_press * 0.18;
  vec2 base = pixel / u_size + texel * depth * tilt;
  // Snell refraction, with the shorter wavelengths bending further inwards.
  vec2 green = base + texel * depth * raySlope(normal, 1.50);
  vec2 blur = texel * (1.05 + u_velocity * 0.30);
  vec4 color = sampleAt(green) * 0.56;
  color += sampleAt(green + vec2(blur.x, 0.0)) * 0.11;
  color += sampleAt(green - vec2(blur.x, 0.0)) * 0.11;
  color += sampleAt(green + vec2(0.0, blur.y)) * 0.11;
  color += sampleAt(green - vec2(0.0, blur.y)) * 0.11;
  if (normal.z < 0.9999 && u_dispersion > 0.0 && depth > 0.0) {
    float spread = min(u_dispersion * 0.026, 0.10);
    vec2 red = base + texel * depth * raySlope(normal, 1.50 - spread);
    vec2 blue = base + texel * depth * raySlope(normal, 1.50 + spread);
    vec3 split = vec3(sampleAt(red).r, color.g, sampleAt(blue).b);
    color.rgb = mix(color.rgb, split, 0.68 * (1.0 - smoothstep(0.75, 1.0, normal.z)));
  }
  fragColor = vec4(clamp(color.rgb, vec3(0.0), vec3(color.a)), color.a);
}
