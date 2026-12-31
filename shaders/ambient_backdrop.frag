#version 460 core

#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform vec4 uSurface;
uniform vec4 uPrimary;
uniform vec4 uTertiary;
uniform float uTopMix;
uniform float uBottomMix;
uniform float uGlowAlpha;

out vec4 fragColor;

float ign(vec2 p) {
  return fract(52.9829189 * fract(dot(p, vec2(0.06711056, 0.00583715))));
}

void main() {
  vec2 px = FlutterFragCoord().xy;
  vec2 uv = px / max(uSize, vec2(1.0));

  // Diagonal ambient wash computed strictly in float32 (no intermediate 8-bit
  // quantization).
  float diag = clamp((uv.x + uv.y) * 0.5, 0.0, 1.0);
  float topW = smoothstep(0.58, 0.0, diag) * uTopMix;
  float botW = smoothstep(0.42, 1.0, diag) * uBottomMix;
  vec3 col = mix(uSurface.rgb, uPrimary.rgb, topW);
  col = mix(col, uTertiary.rgb, botW);

  // Soft upper radial hero glow in float32.
  if (uGlowAlpha > 0.0001) {
    vec2 aspect = vec2(uSize.x / max(uSize.y, 1.0), 1.0);
    vec2 delta = (uv - vec2(0.5, 0.24)) * aspect;
    float d = clamp(length(delta) / 0.95, 0.0, 1.0);
    float glow = smoothstep(1.0, 0.0, d);
    glow = glow * glow * uGlowAlpha;
    col = mix(col, uPrimary.rgb, glow);
  }

  // Triangular-PDF Interleaved Gradient Noise dithering applied BEFORE 8-bit
  // framebuffer quantization so quantization error is decorrelated (zero bands).
  float n1 = ign(px);
  float n2 = ign(px + vec2(47.0, 17.0));
  float tpdf = (n1 + n2 - 1.0) / 255.0;

  fragColor = vec4(clamp(col + vec3(tpdf), 0.0, 1.0), 1.0);
}
