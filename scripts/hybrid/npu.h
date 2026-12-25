#include "weights.inc"
#include <arm_neon.h>
// All calls into this bridge are serialized by the hybrid worker.
enum { N = 256, halo = 8 };
extern int sr_cancelled(uint64_t job);
static Session *sessions[2];
static bool failed[2];

void sr_close_graphs(void) {
  for (int i = 0; i < 2; i++) {
    jasmine_htp_close(sessions[i]);
    sessions[i] = NULL;
  }
}
static Session *graph(int rgb) {
  if (!sessions[rgb] && !failed[rgb]) {
    sessions[rgb] =
        rgb ? open_graph(nv24, sizeof(nv24),
                         "v75_234_81ec8bbbef60f09f267e434d03151ba6")
            : open_graph(ds, sizeof(ds),
                         "v75_234_8006c526e95840943dfb140f727f944c");
    failed[rgb] = !sessions[rgb];
  }
  return sessions[rgb];
}
int sr_prime(int rgb) { return graph(rgb) != NULL; }
static inline uint8x16_t to8(float32x4_t a, float32x4_t b, float32x4_t c,
                             float32x4_t d) {
#define RED(x)                                                                 \
  vqmovn_u32(vcvtq_u32_f32(vmlaq_n_f32(vdupq_n_f32(.5f), x, 255.f)))
  return vcombine_u8(vqmovn_u16(vcombine_u16(RED(a), RED(b))),
                     vqmovn_u16(vcombine_u16(RED(c), RED(d))));
}
static inline void send16(uint8x16_t x, float *p) {
  uint16x8_t a = vmovl_u8(vget_low_u8(x)), b = vmovl_u8(vget_high_u8(x));
#define PUT4(v) vmulq_n_f32(vcvtq_f32_u32(vmovl_u16(v)), 1.f / 255.f)
  vst1q_f32(p, PUT4(vget_low_u16(a)));
  vst1q_f32(p + 4, PUT4(vget_high_u16(a)));
  vst1q_f32(p + 8, PUT4(vget_low_u16(b)));
  vst1q_f32(p + 12, PUT4(vget_high_u16(b)));
}
static void upload(const uint8_t *src, float *dst, int C) {
  if (C == 1) {
    for (int i = 0; i < N; i += 16)
      send16(vld1q_u8(src + i), dst + i);
  } else {
    for (int i = 0; i < N; i += 16) {
      uint8x16x4_t px = vld4q_u8(src + 4 * i);
      for (int k = 0; k < 4; k++) {
        float32x4x3_t x;
        for (int c = 0; c < 3; c++) {
          uint16x8_t buf = vmovl_u8(k < 2 ? vget_low_u8(px.val[c])
                                          : vget_high_u8(px.val[c]));
          x.val[c] = PUT4(k % 2 ? vget_high_u16(buf) : vget_low_u16(buf));
        }
        vst3q_f32(dst + i * 3 + 12 * k, x);
      }
    }
  }
}
static void decode(const float *z, uint8_t *a, uint8_t *b, int cols, int C) {
  const uint8x16_t seq = {0, 1, 4, 5, 8, 9, 12, 13, 2, 3, 6, 7, 10, 11, 14, 15};
  int bulk = cols - cols % 4;
  for (int i = 0; i < bulk; i += 4) {
    if (C == 1) {
      uint8x16_t p = vqtbl1q_u8(to8(vld1q_f32(z), vld1q_f32(z + 4),
                                    vld1q_f32(z + 8), vld1q_f32(z + 12)),
                                seq);
      vst1_u8(a + 2 * i, vget_low_u8(p));
      vst1_u8(b + 2 * i, vget_high_u8(p));
      z += 16;
    } else {
      float32x4x3_t r = vld3q_f32(z), s = vld3q_f32(z + 12),
                    t = vld3q_f32(z + 24), u = vld3q_f32(z + 36);
      uint8x8x3_t m, n;
      for (int k = 0; k < 3; k++) {
        uint8x16_t p =
            vqtbl1q_u8(to8(r.val[k], s.val[k], t.val[k], u.val[k]), seq);
        m.val[k] = vget_low_u8(p);
        n.val[k] = vget_high_u8(p);
      }
      vst3_u8(a + i * 6, m);
      vst3_u8(b + i * 6, n);
      z += 48;
    }
  }
  for (int i = bulk; i < cols; i++) {
    for (int r = 0; r < 2; r++)
      for (int s = 0; s < 2; s++) {
        uint8_t *q = (r ? b : a) + (2 * i + s) * C;
        for (int k = 0; k < C; k++)
          q[k] = (uint8_t)fminf(255, fmaxf(0, 255 * (*z++) + .5f));
      }
  }
}
static int bound(int x, int w) {
  if (w < N)
    return 0;
  int l = x - halo;
  return l < 0 ? 0 : (l > w - N ? w - N : l);
}
static int last(int x, int w) { return x + N >= w ? w : x + N - halo; }

// Read R8 or opaque RGBA and write packed R8 or RGB. Stitch directly
// into the cache, excluding the overlap. Replicate the last source pixel
// on short rows and avoid requesting extra channels from the caller.
int sr_double(uint64_t job, int rgb, const uint8_t *src, int w, int h,
              uint8_t *dst, uint64_t *stats) {
  Session *s = graph(rgb);
  if (!s)
    return -1;
  const int C = rgb ? 3 : 1, d = rgb ? 4 : 1;
  TfLiteTensor *in = TfLiteInterpreterGetInputTensor(s->engine, 0);
  const TfLiteTensor *out = TfLiteInterpreterGetOutputTensor(s->engine, 0);
  if (!in || !out || TfLiteTensorByteSize(in) != N * N * C * 4 ||
      TfLiteTensorByteSize(out) != N * N * C * 16)
    return -1;
  uint8_t temp[N * 4];
  int rc = 0;
  jasmine_htp_vote(s, 1);
  for (int y = 0; y < h;) {
    int ty = bound(y, h), ey = last(ty, h);
    for (int x = 0; x < w;) {
      if (sr_cancelled(job)) {
        rc = 1;
        goto done;
      }
      int tx = bound(x, w), ex = last(tx, w);
      float *p = TfLiteTensorData(in);
      if (!p) {
        rc = -1;
        goto done;
      }
      for (int row = 0; row < N; row++) {
        const uint8_t *line =
            src + ((ty + row < h ? ty + row : h - 1) * w + tx) * d;
        if (w < N) {
          memcpy(temp, line, w * d);
          for (int i = w; i < N; ++i)
            memcpy(temp + i * d, line + (w - 1) * d, d);
          line = temp;
        }
        upload(line, p + row * N * C, C);
      }
      if (TfLiteInterpreterInvoke(s->engine)) {
        rc = -1;
        goto done;
      }
      if (!s->measured) {
        TfLiteQnnDelegateProfilingResult pr =
            TfLiteQnnDelegateGetProfilingResult(s->delegate);
        if (!pr.buffer || !pr.buffer_length) {
          rc = -1;
          goto done;
        }
        s->measured = true;
      }
      TfLiteQnnDelegateClearProfilingResult(s->delegate);
      stats[3]++;
      const float *z = TfLiteTensorData(out);
      if (!z || !isfinite(z[0]) || !isfinite(z[N * N * C * 2])) {
        rc = -1;
        goto done;
      }
      for (int j = y; j < ey; j++) {
        uint8_t *upper = dst + (4 * j * w + 2 * x) * C;
        decode(z + ((j - ty) * N + x - tx) * 4 * C, upper, upper + 2 * w * C,
               ex - x, C);
      }
      x = ex;
    }
    y = ey;
  }
done:
  jasmine_htp_vote(s, 0);
  if (rc < 0) {
    jasmine_htp_close(s);
    sessions[rgb] = NULL;
    failed[rgb] = true;
  }
  return rc;
}
