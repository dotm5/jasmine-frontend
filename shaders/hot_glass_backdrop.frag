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
uniform float u_dark;
uniform float u_density;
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
  float shoulder = length(normal.xy);
  depth *= (0.78 + 0.22 * normal.z) * (1.0 - 0.12 * u_press);
  vec2 texel = vec2(u_pixel_ratio) / u_size;
  vec2 tilt = (u_pointer - vec2(0.5)) * u_press * 0.18;
  vec2 base = pixel / u_size + texel * depth * tilt;
  // Snell refraction, with the shorter wavelengths bending further inwards.
  vec2 green = base + texel * depth * raySlope(normal, 1.50);
  // Preserve refraction at the edge, diffuse high-frequency artwork under
  // labels. Two rotated crosses approximate a soft disc in logical pixels.
  float interior = smoothstep(0.16, 0.98, normal.z);
  vec2 blur = texel * (0.7 + interior * (1.3 + u_density * 3.8 + u_velocity));
  vec2 a = vec2(blur.x, 0.0);
  vec2 b = vec2(0.0, blur.y);
  vec2 c = blur * 1.16;
  vec2 d = vec2(c.x, -c.y);
  vec4 color = sampleAt(green) * 0.20;
  color += (sampleAt(green+a) + sampleAt(green-a) + sampleAt(green+b) + sampleAt(green-b)) * 0.13;
  color += (sampleAt(green+c) + sampleAt(green-c) + sampleAt(green+d) + sampleAt(green-d)) * 0.07;
  if (normal.z < 0.9999 && u_dispersion > 0.0 && depth > 0.0) {
    float spread = min(u_dispersion * 0.026, 0.10);
    vec2 red = base + texel * depth * raySlope(normal, 1.50 - spread);
    vec2 blue = base + texel * depth * raySlope(normal, 1.50 + spread);
    vec3 split = vec3(sampleAt(red).r, color.g, sampleAt(blue).b);
    color.rgb = mix(color.rgb, split, 0.68 * (1.0 - smoothstep(0.75, 1.0, normal.z)));
  }
  // Adapt the material locally, without switching foreground roles while
  // scrolling. Work in straight colour and restore premultiplied alpha.
  vec3 rgb = color.rgb / max(color.a, 0.0001);
  float luma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
  float risk = mix(1.0 - luma, luma, u_dark);
  float adapt = smoothstep(0.18, 0.95, risk) * (0.34 + 0.24 * u_density);
  rgb = mix(vec3(luma), rgb, 1.0 + 0.22 * interior);
  rgb = mix(rgb, vec3(1.0 - u_dark), adapt * (1.0 - 0.64 * shoulder));
  fragColor = vec4(clamp(rgb, vec3(0.0), vec3(1.0)) * color.a, color.a);
}
