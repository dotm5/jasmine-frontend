#version 460 core
#include <flutter/runtime_effect.glsl>
precision highp float;
#include "glass_field.glsl"
out vec4 fragColor;
uniform vec2 u_size;
uniform float u_press;
uniform vec2 u_pointer;
uniform float u_morph;
uniform vec4 u_radii;
uniform float u_fresnel;
uniform float u_dark;
uniform float u_velocity;
uniform vec2 u_light;

void main() {
  vec2 halfSize = max(u_size * 0.5, vec2(0.5));
  vec2 p = FlutterFragCoord().xy - halfSize;
  vec3 field = glassField(p, halfSize, u_radii, u_morph);
  vec3 normal = glassNormal(field, halfSize, u_press);
  vec2 tilt = (u_pointer - vec2(0.5)) * (0.42 * u_press + 0.14 * u_velocity);
  vec2 light = (u_light + tilt) / max(length(u_light + tilt), 0.0001);
  float facing = dot(field.xy, light);
  float key = smoothstep(-0.22, 0.92, facing);
  float bounce = smoothstep(0.4, 1.0, -facing);
  float bevel = length(normal.xy);
  // Schlick approximation for a dielectric with index of refraction 1.50.
  float fresnel = 0.04 + 0.96 * pow(1.0 - normal.z, 5.0);
  vec3 halfLight = normalize(normalize(vec3(light, 0.55)) + vec3(0.0, 0.0, 1.0));
  // Broad key reflected from the room and a narrow, cooler return light.
  vec3 returnLight = normalize(vec3(-light, 0.94));
  float gloss = mix(76.0, 36.0, u_velocity);
  float glint = pow(max(dot(normal, halfLight), 0.0), gloss) * bevel;
  float echo = pow(max(dot(normal, returnLight), 0.0), 96.0) * bevel;
  float caustic = exp(-pow(abs(field.z + 2.8 + 0.7 * u_press) / 1.4, 2.0));
  float rim = 1.0 - smoothstep(0.0, 1.55, abs(field.z));
  vec2 delta = (p - (u_pointer - vec2(0.5)) * u_size) / max(halfSize.y, 36.0);
  float touch = exp(-dot(delta, delta) * 1.6) * u_press;
  float lightEnergy = (0.14 * bevel + 0.27 * rim) * (key + bounce * 0.37)
                    + fresnel * bevel * (0.62 + 0.38 * key)
                    + glint * 0.48 + echo * 0.21 + caustic * bounce * 0.085
                    + touch * (0.24 * bevel + 0.055);
  float highlight = clamp(lightEnergy * u_fresnel * (1.0 + u_velocity * 0.10), 0.0, 0.86);
  float shade = bevel * (1.0 - key) * mix(0.055, 0.09, u_dark);
  float coverage = 1.0 - smoothstep(-0.5, 0.5, field.z);
  vec3 tint = mix(vec3(0.83, 0.91, 1.0), vec3(1.0, 0.99, 0.96), key);
  tint = mix(tint, vec3(0.75, 0.88, 1.0), echo);
  fragColor = vec4(tint * highlight, min(highlight + shade, 1.0)) * coverage;
}
