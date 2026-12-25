#include <algorithm>
#include <arm_neon.h>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <list>
#include <memory>
#include <mutex>
#include <shared_mutex>
#include <sys/mman.h>
#include <thread>
#include <unistd.h>
#include <vector>
using namespace std;

extern "C" {
int sr_double(uint64_t, int, const uint8_t *, int, int, uint8_t *, uint64_t *);
int sr_prime(int);
void sr_close_graphs();
}
#define API extern "C" __attribute__((visibility("default")))
#include "window.h"
static atomic<uint64_t> cancelled[8]{};
static atomic<unsigned> cancelIndex{0};
static bool stopped(uint64_t id) {
  if (id)
    for (auto &slot : cancelled)
      if (slot.load(memory_order_relaxed) == id)
        return true;
  return false;
}
extern "C" int sr_cancelled(uint64_t id) { return stopped(id); }
API void sr_cancel(uint64_t id) {
  cancelled[cancelIndex.fetch_add(1, memory_order_relaxed) % 8].store(
      id, memory_order_relaxed);
}
namespace {
struct Failure {};
// A memfd lets ImmutableBuffer.fromFilePath copy on the engine's worker.
// No page data is written to storage. Old Android and small images keep malloc.
struct Surface {
  int fd = -1;
  size_t len;
  uint8_t *ptr = nullptr;
  ANativeWindow *window = nullptr;
  int stride = 0, width = 0, height = 0;
  Surface(size_t size, bool share, uint64_t job, int cols, int rows)
      : len(size), stride(cols), width(cols), height(rows) {
    if (share && job) {
      if (auto w = takeWindow(job)) {
        ANativeWindow_Buffer buf{};
        if (ANativeWindow_lock(w, &buf, nullptr) == 0) {
          if (buf.bits && buf.width == cols && buf.height == rows &&
              buf.stride >= cols && buf.stride <= 32768 &&
              buf.format == WINDOW_FORMAT_RGBA_8888) {
            window = w;
            ptr = static_cast<uint8_t *>(buf.bits);
            stride = buf.stride;
            return;
          }
          ANativeWindow_unlockAndPost(w);
        }
        ANativeWindow_release(w);
      }
    }
    if (share && size >= (16u << 20)) {
      using Create = int (*)(const char *, unsigned);
      static const auto create =
          reinterpret_cast<Create>(dlsym(RTLD_DEFAULT, "memfd_create"));
      if (create && (fd = create("jasmine-page", 1u)) >= 0) {
        if (!ftruncate(fd, len)) {
          auto p =
              mmap(nullptr, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
          if (p != MAP_FAILED) {
            ptr = static_cast<uint8_t *>(p);
            return;
          }
        }
        close(fd);
        fd = -1;
      }
    }
    ptr = static_cast<uint8_t *>(malloc(len));
    if (!ptr)
      throw Failure{};
  }
  Surface(const Surface &) = delete;
  Surface &operator=(const Surface &) = delete;
  ~Surface() {
    if (window) {
      // Android requires a matching unlock even after cancellation. Dart
      // never publishes an image until the caller also confirms success.
      ANativeWindow_unlockAndPost(window);
      ANativeWindow_release(window);
    } else if (fd >= 0) {
      munmap(ptr, len);
      close(fd);
    } else
      free(ptr);
  }
  uint8_t *release(uint64_t *descriptor, const uint8_t *source = nullptr) {
    if (window) {
      unsigned alpha = 0, light = 0, original = 0;
      for (int i = 0; i < 64; i++) {
        int pos = i * ((width * height) / 64);
        const uint8_t *pixel =
            ptr + 4 * ((pos / width) * stride + (pos % width));
        alpha += pixel[3];
        light += pixel[0] + pixel[1] + pixel[2];
        if (source) {
          const auto in = source + 4 * (i * ((width * height / 16) / 64));
          original += in[0] + in[1] + in[2];
        }
      }
      if (alpha < 200 * 64 || (original > 12 * 64 && light < 4 * 64))
        throw Failure{};
      auto posted = ANativeWindow_unlockAndPost(window);
      ANativeWindow_release(window);
      ptr = nullptr;
      window = nullptr;
      if (posted != 0)
        throw Failure{};
      *descriptor = postedWindow;
      return nullptr;
    }
    // MAP_SHARED keeps the pixels in the memfd. Drop the writer's page
    // table entries before Flutter maps it again on the engine worker.
    // The pointer stays readable for validation and the copy fallback.
    if (fd >= 0)
      madvise(ptr, len, MADV_DONTNEED);
    if (descriptor)
      *descriptor = uint64_t(fd + 1);
    fd = -1;
    auto p = ptr;
    ptr = nullptr;
    return p;
  }
};
struct Cancelled {};
int64_t now_us() {
  return chrono::duration_cast<chrono::microseconds>(
             chrono::steady_clock::now().time_since_epoch())
      .count();
}
// classify() rejects non-opaque pages before the first pass. Recreate
// alpha only in a transfer tile or the final Flutter output, never in the LRU.
void expandRGB(const uint8_t *rgb, uint8_t *out, int len) {
  int i = 0;
  for (; i + 16 <= len; i += 16) {
    auto v = vld3q_u8(rgb + 3 * i);
    vst4q_u8(out + 4 * i,
             (uint8x16x4_t{{v.val[0], v.val[1], v.val[2], vdupq_n_u8(255)}}));
  }
  for (; i < len; ++i) {
    memcpy(out + 4 * i, rgb + 3 * i, 3);
    out[4 * i + 3] = 255;
  }
}
void expand(const uint8_t *y, uint8_t *out, int len) {
  int i = 0;
  for (; i + 16 <= len; i += 16) {
    uint8x16_t c = vld1q_u8(y + i);
    vst4q_u8(out + 4 * i, (uint8x16x4_t{{c, c, c, vdupq_n_u8(255)}}));
  }
  for (; i < len; ++i) {
    memset(out + 4 * i, y[i], 3);
    out[4 * i + 3] = 255;
  }
}
} // namespace
#include "gpu.h"
namespace {
constexpr size_t MiB = 1024 * 1024, cacheCap = 144 * MiB;
struct Entry {
  uint64_t key;
  int w, h;
  bool gray, ds;
  vector<uint8_t> pixels;
};
// Lifecycle changes are exclusive. Inference and render have separate
// locks. Cache locks protect only list operations, never QNN or Vulkan.
shared_mutex lifetime;
mutex gate, renderer, cacheLock;
list<shared_ptr<Entry>> cache;
size_t resident = 0;
// A separate R8 working set lets reversals bypass the graph and GPU.
struct GrayPage {
  uint64_t key;
  int w, h;
  // Each tile writes its full interior. No need to clear a full plane
  // before dispatch. A replay retains a reference across LRU eviction.
  shared_ptr<uint8_t[]> data;
  shared_ptr<Gpu::Img> device;
  size_t bytes() const { return size_t(w) * h * 16; }
};
list<GrayPage> grayPages;
size_t grayBytes = 0;
constexpr size_t grayCap = 192 * MiB;
void reserveGray(size_t bytes) {
  while (!grayPages.empty() &&
         (grayPages.size() >= 12 || grayBytes + bytes > grayCap)) {
    grayBytes -= grayPages.back().bytes();
    grayPages.pop_back();
  }
}
shared_ptr<Gpu> gpu[2];
bool disabled[2] = {};
void evict(size_t incoming) {
  while (!cache.empty() &&
         (cache.size() >= 12 || resident + incoming > cacheCap)) {
    resident -= cache.back()->pixels.size();
    cache.pop_back();
  }
}
inline int luma(const uint8_t *p) {
  return (13933 * p[0] + 46871 * p[1] + 4732 * p[2] + 32768) >> 16;
}
struct Choice {
  bool gray, ds;
  int blocks, color;
};
// Never discard a color or transparent pixel. Score compression only on
// small, non-flat gradients; a single dark border must not look like JPEG.
Choice classify(const uint8_t *p, int w, int h) {
  int64_t same = 0, chromatic = 0;
  int i = 0;
  auto opaque = vdupq_n_u8(255), maxSpan = vdupq_n_u8(0);
  uint32x4_t counts = vdupq_n_u32(0);
  for (; i + 16 <= w * h; i += 16) {
    auto v = vld4q_u8(p + 4 * i);
    opaque = vminq_u8(opaque, v.val[3]);
    auto hi = vmaxq_u8(vmaxq_u8(v.val[0], v.val[1]), v.val[2]);
    auto lo = vminq_u8(vminq_u8(v.val[0], v.val[1]), v.val[2]);
    auto span = vsubq_u8(hi, lo);
    maxSpan = vmaxq_u8(maxSpan, span);
    counts = vpadalq_u16(
        counts, vpaddlq_u8(vshrq_n_u8(vcgtq_u8(span, vdupq_n_u8(14)), 7)));
  }
  if (vminvq_u8(opaque) != 255)
    throw Failure{};
  same = vmaxvq_u8(maxSpan) == 0 ? i : 0;
  chromatic = vaddvq_u32(counts);
  for (; i < w * h; ++i) {
    auto a = p + 4 * i;
    if (a[3] != 255)
      throw Failure{};
    int span = max({a[0], a[1], a[2]}) - min({a[0], a[1], a[2]});
    same += span == 0;
    chromatic += span > 14;
  }
  bool mono = (same == w * h);
  int color = chromatic * 1000 / (w * h);
  int64_t sum[2] = {}, num[2] = {};
  for (int y = 4; y < h - 2; y += 3)
    for (int x = 8; x < w - 1; x += 8) {
      const uint8_t *a = p + 4 * (y * w + x);
      for (int d : {0, 4}) {
        if (x + d + 1 >= w)
          continue;
        auto q = a + 4 * d;
        int jump = abs(luma(q) - luma(q - 4));
        if (jump <= 32 && abs(luma(q + 4) - luma(q - 8)) <= 40) {
          sum[d != 0] += jump;
          num[d != 0]++;
        }
      }
    }
  double edge = double(sum[0]) / max<int64_t>(1, num[0]),
         inner = double(sum[1]) / max<int64_t>(1, num[1]);
  int blocks = int(100 * (edge + .2) / (inner + .2));
  bool compressed = num[0] > 100 && blocks >= 128 && edge - inner > .45;
  return {mono, mono || color < 32 || compressed, blocks, color};
}
// DS predicts brightness. Rebuild the original chroma without sharpening it.
// The two horizontal neighbours alternate with the output phase.
// Eight neighbouring pairs. The left and right 2x phases use 3:1 and 1:3
// weights. Intermediate differences fit signed 16 bits (-4080..8160).
static inline int16x8_t vertical(uint8x8_t a, uint8x8_t b) {
  return vreinterpretq_s16_u16(vmlal_u8(vmovl_u8(b), a, vdup_n_u8(3)));
}
static inline int16x8_t hor(int16x8_t a, int16x8_t b) {
  return vmlaq_n_s16(b, a, 3);
}
static inline int16x8_t target(uint8x8_t a) {
  return vreinterpretq_s16_u16(vshll_n_u8(a, 4));
}
void colorize(const uint8_t *src, const uint8_t *y, const uint8_t *scaled,
              uint8_t *dst, int w, int h, uint64_t job) {
  for (int j = 0; j < 2 * h; j++) {
    if (j % 32 == 0 && stopped(job))
      throw Cancelled{};
    int a = j / 2, b = clamp(a + ((j & 1) ? 1 : -1), 0, h - 1);
    auto ya = y + a * w, yb = y + b * w, ra = src + 4 * a * w,
         rb = src + 4 * b * w;
    auto one = [&](int i) {
      int x = i / 2, v = clamp(x + ((i & 1) ? 1 : -1), 0, w - 1);
      int d =
          16 * int(scaled[i]) - 9 * ya[x] - 3 * ya[v] - 3 * yb[x] - yb[v] + 8;
      for (int c = 0; c < 3; c++) {
        int z = 9 * ra[x * 4 + c] + 3 * ra[v * 4 + c] + 3 * rb[x * 4 + c] +
                rb[v * 4 + c];
        dst[3 * i + c] = clamp((z + d) >> 4, 0, 255);
      }
    };
    one(0);
    int x = 0;
    for (; x + 8 < w; x += 8) {
      auto u = vertical(vld1_u8(ya + x), vld1_u8(yb + x));
      auto v = vertical(vld1_u8(ya + x + 1), vld1_u8(yb + x + 1));
      auto t = vld2_u8(scaled + 2 * x + 1);
      auto d0 = vsubq_s16(target(t.val[0]), hor(u, v)),
           d1 = vsubq_s16(target(t.val[1]), hor(v, u));
      auto p = vld4_u8(ra + x * 4), q = vld4_u8(ra + x * 4 + 4);
      auto r = vld4_u8(rb + x * 4), s = vld4_u8(rb + x * 4 + 4);
      uint8x16x3_t result;
      for (int c = 0; c < 3; ++c) {
        auto l = vertical(p.val[c], r.val[c]), z = vertical(q.val[c], s.val[c]);
        auto pair = vzip_u8(vqrshrun_n_s16(vaddq_s16(hor(l, z), d0), 4),
                            vqrshrun_n_s16(vaddq_s16(hor(z, l), d1), 4));
        result.val[c] = vcombine_u8(pair.val[0], pair.val[1]);
      }
      vst3q_u8(dst + 6 * x + 3, result);
    }
    for (int i = x * 2 + 1; i < 2 * w; ++i)
      one(i);
    scaled += 2 * w;
    dst += 6 * w;
  }
}
void compute(Entry &e, const uint8_t *src, uint64_t job, uint64_t *stats) {
  int n = e.w * e.h;
  unique_ptr<uint8_t[]> y, plane;
  if (e.ds) {
    y.reset(new uint8_t[n]);
    int i = 0;
    if (e.gray) {
      for (; i + 16 <= n; i += 16)
        vst1q_u8(y.get() + i, vld4q_u8(src + 4 * i).val[0]);
    } else
      plane.reset(new uint8_t[n * 4]);
    for (; i < n; i++)
      y[i] = luma(src + 4 * i);
  }
  e.pixels.resize(n * (e.gray ? 4 : 12));
  if (stopped(job))
    throw Cancelled{};
  int rc = sr_double(job, !e.ds, e.ds ? y.get() : src, e.w, e.h,
                     plane ? plane.get() : e.pixels.data(), stats);
  if (rc == 1)
    throw Cancelled{};
  if (rc)
    throw Failure{};
  if (plane)
    colorize(src, y.get(), plane.get(), e.pixels.data(), e.w, e.h, job);
}
Gpu &getgpu(bool gray) {
  if (disabled[gray])
    throw Failure{};
  if (!gpu[gray]) {
    auto next = make_shared<Gpu>();
    next->start(gray);
    gpu[gray] = std::move(next);
  }
  return *gpu[gray];
}
} // namespace
API void sr_trim(int release) {
  unique_lock<shared_mutex> lock(lifetime);
  cache.clear();
  resident = 0;
  grayPages.clear();
  grayBytes = 0;
  if (release) {
    gpu[0].reset();
    gpu[1].reset();
    sr_close_graphs();
  }
}
API int sr_warm_gpu() {
  shared_lock<shared_mutex> alive(lifetime);
  lock_guard<mutex> render(renderer);
  int ready = 0;
  for (int gray : {0, 1}) {
    try {
      auto &g = getgpu(gray);
      if (g.describe) {
        try {
          g.pipeline(2);
          g.pipeline(3);
          if (gray)
            g.pipeline(4);
        } catch (...) {
          g.describe = nullptr;
        }
      }
      if (!g.describe) {
        g.pipeline(false);
        g.pipeline(true);
      }
      ready |= 1 << gray;
    } catch (...) {
      gpu[gray].reset();
    }
  }
  return ready;
}
API void sr_release(uint8_t *p) { free(p); }
API int sr_warm(int mask) {
  shared_lock<shared_mutex> alive(lifetime);
  lock_guard<mutex> lock(gate);
  // Independent interpreters, but graph state and trim stay fenced by gate.
  if ((mask & 3) == 3) {
    int gray = 0;
    try {
      thread second([&] { gray = sr_prime(0); });
      int color = sr_prime(1);
      second.join();
      return gray | (color << 1);
    } catch (...) {
      // Fall back to sequential preparation on thread allocation failure.
    }
  }
  int ready = 0;
  for (int i = 0; i < 2; i++)
    if ((mask & (1 << i)) && sr_prime(i))
      ready |= 1 << i;
  return ready;
}
// stats[0..5] match the existing reader. Extra counters are strictly local.
static uint8_t *run(const uint8_t *src, int w, int h, int factor, int nis,
                    uint64_t job, uint64_t key, uint64_t *stats,
                    uint64_t *descriptor, uint64_t *waits = nullptr) {
  if (!stats)
    return nullptr;
  memset(stats, 0, 14 * sizeof(*stats));
  stats[5] = 2;
  if ((!src && (!key || factor != 4)) || w < 128 || h < 128 ||
      (factor != 2 && factor != 4) || w > 16384 / factor ||
      h > 16384 / factor || int64_t(w) * h * factor * factor * 4 > 160 * MiB)
    return nullptr;
  const auto queued = now_us();
  shared_lock<shared_mutex> alive(lifetime);
  unique_lock<mutex> lock(gate, defer_lock);
  // A verified cache-only request does not enter the NPU queue.
  if (src)
    lock.lock();
  auto t = now_us();
  if (waits)
    waits[0] = t - queued;
  try {
    if (stopped(job))
      throw Cancelled{};
    unique_lock<mutex> entries(cacheLock);
    if (factor == 4 && key) {
      auto hit =
          find_if(grayPages.begin(), grayPages.end(), [&](const GrayPage &e) {
            return e.key == key && e.w == w && e.h == h;
          });
      if (hit != grayPages.end() && hit->device) {
        auto buffer = descriptor ? takeBuffer(job) : Hardware{};
        if (buffer) {
          grayPages.splice(grayPages.begin(), grayPages, hit);
          auto image = hit->device;
          stats[10] = resident + grayBytes;
          entries.unlock();
          if (lock.owns_lock())
            lock.unlock();
          auto queuedGPU = now_us();
          unique_lock<mutex> draw(renderer);
          auto launch = now_us();
          if (waits)
            waits[1] = launch - queuedGPU;
          if (stopped(job))
            throw Cancelled{};
          try {
            Gpu::Imported out(image->g);
            out.attach(buffer.get(), 4 * w, 4 * h);
            image->g->replay(out, *image);
            if (stopped(job))
              throw Cancelled{};
            stats[0] = 1;
            stats[1] = now_us() - t - (waits ? waits[1] : 0);
            stats[5] = 0;
            stats[6] = 1;
            stats[7] = 1;
            stats[8] = now_us() - launch;
            stats[9] = 2;
            *descriptor = postedGpu;
            return nullptr;
          } catch (const Cancelled &) {
            throw;
          } catch (...) {
            // A cache-only miss lets the reader retry with source pixels.
            if (!src)
              return nullptr;
            draw.unlock();
            if (src)
              lock.lock();
            entries.lock();
          }
        }
        hit = grayPages.end();
      }
      if (hit != grayPages.end()) {
        grayPages.splice(grayPages.begin(), grayPages, hit);
        auto plane = hit->data;
        stats[10] = resident + grayBytes;
        entries.unlock();
        if (lock.owns_lock())
          lock.unlock();
        Surface replay(size_t(w) * h * 64, descriptor != nullptr, job, 4 * w,
                       4 * h);
        for (int y = 0; y < 4 * h; y += 64) {
          if (stopped(job))
            throw Cancelled{};
          for (int row = y; row < min(y + 64, 4 * h); ++row)
            expand(plane.get() + row * 4 * w,
                   replay.ptr + row * 4 * replay.stride, 4 * w);
        }
        stats[0] = 1;
        stats[1] = now_us() - t;
        stats[5] = 0;
        stats[6] = 1;
        stats[7] = 1;
        stats[9] = 2;
        return replay.release(descriptor);
      }
    }
    auto it =
        find_if(cache.begin(), cache.end(), [&](const shared_ptr<Entry> &e) {
          return key && e->key == key && e->w == w && e->h == h;
        });
    shared_ptr<Entry> page;
    if (it != cache.end()) {
      cache.splice(cache.begin(), cache, it);
      page = cache.front();
      stats[9] = 1;
    } else {
      // A session-scoped cache-only request can restore either a retained
      // grayscale result or a 2x tensor. A miss must never run inference.
      if (!src)
        return nullptr;
      entries.unlock();
      page = make_shared<Entry>();
      auto &fresh = *page;
      auto c = classify(src, w, h);
      stats[11] = c.blocks;
      stats[12] = c.color;
      fresh.key = key;
      fresh.w = w;
      fresh.h = h;
      fresh.gray = c.gray;
      fresh.ds = c.ds;
      entries.lock();
      evict(size_t(w) * h * (c.gray ? 4 : 12));
      entries.unlock();
      auto start = now_us();
      compute(fresh, src, job, stats);
      stats[2] = now_us() - start;
      entries.lock();
      if (key && fresh.pixels.size() <= cacheCap) {
        cache.push_front(page);
        resident += fresh.pixels.size();
      }
    }
    const auto &e = *page;
    stats[6] = e.ds ? 1 : 2;
    stats[7] = e.gray;
    stats[10] = resident + grayBytes;
    entries.unlock();
    if (lock.owns_lock())
      lock.unlock();
    if (stopped(job))
      throw Cancelled{};
    const size_t len = size_t(w) * h * factor * factor * 4;
    if (descriptor && factor == 4 && src && job) {
      awaitProducer(job);
      if (stopped(job))
        throw Cancelled{};
    }
    auto buffer = descriptor && factor == 4 ? takeBuffer(job) : Hardware{};
    unique_ptr<Surface> dst;
    auto fallback = [&] {
      dst = make_unique<Surface>(len, descriptor != nullptr,
                                 factor == 4 ? job : 0, factor * w, factor * h);
    };
    if (!buffer)
      fallback();
    if (factor == 4) {
      auto ready = now_us();
      unique_lock<mutex> render(renderer);
      auto start = now_us();
      if (waits)
        waits[1] = start - ready;
      if (stopped(job))
        throw Cancelled{};
      GrayPage saved{key, w, h, {}};
      if (e.gray && key) {
        entries.lock();
        reserveGray(len / 4);
        entries.unlock();
      }
      if (buffer) {
        try {
          auto &g = getgpu(e.gray);
          Gpu::Imported out(&g);
          out.attach(buffer.get(), 4 * w, 4 * h);
          if (e.gray) {
            // The cached plane owns its device even across a failed import
            // or a renderer reset. No CPU copy is kept for these entries.
            auto owner = gpu[1];
            saved.device =
                shared_ptr<Gpu::Img>(new Gpu::Img{}, [owner](Gpu::Img *p) {
                  p->close();
                  delete p;
                });
            saved.device->g = &g;
            saved.device->init(4 * w, 4 * h);
          }
          g.scale(e.pixels.data(), 2 * w, 2 * h, nullptr, nis != 0, job,
                  nullptr, 0, &out, saved.device.get());
        } catch (const Cancelled &) {
          throw;
        } catch (...) {
          saved.device.reset();
          fallback();
        }
      }
      if (dst && key && e.gray)
        saved.data.reset(new uint8_t[len / 4]);
      try {
        if (dst)
          getgpu(e.gray).scale(e.pixels.data(), 2 * w, 2 * h, dst->ptr,
                               nis != 0, job, saved.data.get(), dst->stride);
      } catch (const Cancelled &) {
        throw;
      } catch (...) {
        gpu[e.gray].reset();
        disabled[e.gray] = true;
        throw;
      }
      if (key && (saved.data || saved.device) && !stopped(job)) {
        entries.lock();
        grayPages.push_front(std::move(saved));
        grayBytes += len / 4;
        auto old = find(cache.begin(), cache.end(), page);
        if (old != cache.end()) {
          resident -= page->pixels.size();
          cache.erase(old);
        }
        stats[10] = resident + grayBytes;
      }
      stats[8] = now_us() - start;
      stats[13] = nis ? 2 : 1;
    } else if (e.gray)
      expand(e.pixels.data(), dst->ptr, 4 * w * h);
    else
      expandRGB(e.pixels.data(), dst->ptr, 4 * w * h);
    if (stopped(job))
      throw Cancelled{};
    stats[0] = 1;
    stats[1] = now_us() - t - (waits ? waits[1] : 0);
    stats[4] = stats[9] ? 0 : 1;
    stats[5] = 0;
    if (!dst) {
      *descriptor = postedGpu;
      return nullptr;
    }
    return dst->release(descriptor, src);
  } catch (const Cancelled &) {
    stats[5] = 1;
  } catch (...) {
    stats[5] = 2;
  }
  return nullptr;
}

// Keep sr_run and sr_release compatible with the original 14-counter ABI.
API uint8_t *sr_run(const uint8_t *src, int w, int h, int factor, int nis,
                    uint64_t job, uint64_t key, uint64_t *stats) {
  return run(src, w, h, factor, nis, job, key, stats, nullptr);
}
API uint8_t *sr_transfer(const uint8_t *src, int w, int h, int factor, int nis,
                         uint64_t job, uint64_t key, uint64_t *stats) {
  if (!stats)
    return nullptr;
  stats[14] = 0;
  return run(src, w, h, factor, nis, job, key, stats, stats + 14);
}
API void sr_unmap(uint8_t *data, size_t len, int fd) {
  if (fd < 0) {
    free(data);
    return;
  }
  munmap(data, len);
  close(fd);
}

// 17 counters: previous ABI plus time queued on each device (microseconds).
API uint8_t *sr_pipeline(const uint8_t *src, int w, int h, int factor, int nis,
                         uint64_t job, uint64_t key, uint64_t *stats) {
  if (!stats)
    return nullptr;
  stats[14] = stats[15] = stats[16] = 0;
  return run(src, w, h, factor, nis, job, key, stats, stats + 14, stats + 15);
}
