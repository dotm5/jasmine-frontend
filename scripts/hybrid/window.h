#pragma once
#include <android/native_window_jni.h>
#include <condition_variable>

// Keep a surface alive independently of the Android channel until the worker
// has finished its final write. Only our in-process JNI bridge can register it.
namespace {
struct PendingWindow {
  uint64_t job = 0;
  ANativeWindow *window = nullptr;
};
mutex windowLock;
PendingWindow pendingWindows[4];
ANativeWindow *takeWindow(uint64_t id) {
  lock_guard<mutex> guard(windowLock);
  for (auto &entry : pendingWindows) {
    if (entry.window && entry.job == id) {
      auto w = entry.window;
      entry = {};
      return w;
    }
  }
  return nullptr;
}
constexpr uint64_t postedWindow = 0x7fffffff;
} // namespace
extern "C" JNIEXPORT jboolean JNICALL
Java_opensource_jmtt2mic_PageTextures_bind(JNIEnv *env, jclass, jlong id,
                                           jobject surface) {
  if (id <= 0)
    return JNI_FALSE;
  if (!surface) {
    if (auto old = takeWindow(id))
      ANativeWindow_release(old);
    return JNI_TRUE;
  }
  auto w = ANativeWindow_fromSurface(env, surface);
  if (!w)
    return JNI_FALSE;
  {
    lock_guard<mutex> guard(windowLock);
    for (auto &entry : pendingWindows) {
      if (!entry.window) {
        entry = {static_cast<uint64_t>(id), w};
        return JNI_TRUE;
      }
    }
  }
  ANativeWindow_release(w);
  return JNI_FALSE;
}

// The Java writer retains the dequeued Image until publish or cancellation.
// The worker owns an extra AHB reference for the duration of the Vulkan import.
#include <android/hardware_buffer_jni.h>
namespace {
using Hardware = shared_ptr<AHardwareBuffer>;
struct PendingBuffer {
  uint64_t job = 0;
  Hardware buffer;
};
PendingBuffer pendingBuffers[4];
// The UI starts an async allocation before the worker reads its input.
// Only fresh 4x requests announce a ticket. A timeout falls back to memfd.
condition_variable allocationDone;
uint64_t allocating[4]{};
void awaitProducer(uint64_t job) {
  unique_lock<mutex> guard(windowLock);
  allocationDone.wait_for(guard, chrono::milliseconds(80), [=] {
    return find(begin(allocating), end(allocating), job) == end(allocating);
  });
}
constexpr uint64_t postedGpu = 0x7ffffffe;
Hardware takeBuffer(uint64_t job) {
  lock_guard<mutex> guard(windowLock);
  for (auto &entry : pendingBuffers)
    if (entry.job == job && entry.buffer) {
      entry.job = 0;
      return std::move(entry.buffer);
    }
  return {};
}
bool attachBuffer(uint64_t job, AHardwareBuffer *buffer) {
  if (!buffer || !job)
    return false;
  AHardwareBuffer_Desc d{};
  AHardwareBuffer_describe(buffer, &d);
  const uint64_t needs = AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE |
                         AHARDWAREBUFFER_USAGE_GPU_DATA_BUFFER;
  if (d.format != AHARDWAREBUFFER_FORMAT_R8G8B8A8_UNORM || d.layers != 1 ||
      (d.usage & needs) != needs)
    return false;
  lock_guard<mutex> guard(windowLock);
  for (auto &entry : pendingBuffers)
    if (!entry.buffer) {
      AHardwareBuffer_acquire(buffer);
      entry = {job, Hardware(buffer, AHardwareBuffer_release)};
      return true;
    }
  return false;
}
} // namespace
extern "C" JNIEXPORT jboolean JNICALL
Java_opensource_jmtt2mic_PageTextures_bindGpu(JNIEnv *env, jclass, jlong id,
                                              jobject buffer) {
  if (id <= 0)
    return JNI_FALSE;
  if (!buffer) {
    takeBuffer(id);
    return JNI_TRUE;
  }
  try {
    return attachBuffer(id, AHardwareBuffer_fromHardwareBuffer(env, buffer));
  } catch (...) {
    return JNI_FALSE;
  }
}

API int sr_preparing(uint64_t job, int beginRequest) {
  if (!job)
    return 0;
  lock_guard<mutex> guard(windowLock);
  for (auto &id : allocating) {
    if (beginRequest ? id == 0 : id == job) {
      id = beginRequest ? job : 0;
      if (!beginRequest)
        allocationDone.notify_all();
      return 1;
    }
  }
  return 0;
}
