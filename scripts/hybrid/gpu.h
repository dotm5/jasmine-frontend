#pragma once
#include "NIS_Config.h"
#include "shaders.inc"
#define VK_USE_PLATFORM_ANDROID_KHR
#include <vulkan/vulkan.h>
#define VK(expr)                                                               \
  do {                                                                         \
    if ((expr) != VK_SUCCESS)                                                  \
      throw Failure{};                                                         \
  } while (0)
#define must(x)                                                                \
  do {                                                                         \
    if (!(x))                                                                  \
      throw Failure{};                                                         \
  } while (0)
struct Gpu {
  static constexpr int W = 1024, H = 1024, pad = 8;
  VkInstance instance;
  VkPhysicalDevice phys;
  VkDevice dev;
  VkPhysicalDeviceMemoryProperties mem;
  VkPhysicalDeviceProperties props;
  VkQueue queue;
  VkCommandPool pool;
  VkCommandBuffer cb;
  VkSampler sampler;
  VkDescriptorSetLayout layout;
  VkDescriptorPool dpool;
  VkPipelineLayout play;
  VkDescriptorSet set;
  bool gray;
  uint32_t mt(uint32_t allowed, VkMemoryPropertyFlags want) {
    // On a unified-memory phone the first coherent heap need not be cached.
    if (want & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) {
      const auto cached = want | VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
      for (uint32_t i = 0; i < mem.memoryTypeCount; i++)
        if ((allowed >> i & 1) &&
            ((mem.memoryTypes[i].propertyFlags & cached) == cached))
          return i;
    }
    for (uint32_t i = 0; i < mem.memoryTypeCount; i++)
      if ((allowed >> i & 1) &&
          ((mem.memoryTypes[i].propertyFlags & want) == want))
        return i;
    throw Failure{};
  }
  VkDeviceMemory allocate(VkMemoryRequirements r, bool shared) {
    VkMemoryAllocateInfo a{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO};
    a.allocationSize = r.size;
    a.memoryTypeIndex =
        mt(r.memoryTypeBits, shared ? VK_MEMORY_PROPERTY_HOST_COHERENT_BIT |
                                          VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT
                                    : VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    VkDeviceMemory m;
    VK(vkAllocateMemory(dev, &a, 0, &m));
    return m;
  }
  struct Buffer {
    Gpu *g;
    VkBuffer b;
    VkDeviceMemory m;
    void *data;
    void init(size_t sz, VkBufferUsageFlags usage) {
      VkBufferCreateInfo i{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
      i.size = sz;
      i.usage = usage;
      VK(vkCreateBuffer(g->dev, &i, 0, &b));
      VkMemoryRequirements r;
      vkGetBufferMemoryRequirements(g->dev, b, &r);
      m = g->allocate(r, true);
      VK(vkBindBufferMemory(g->dev, b, m, 0));
      VK(vkMapMemory(g->dev, m, 0, VK_WHOLE_SIZE, 0, &data));
    }
    void close() {
      if (data)
        vkUnmapMemory(g->dev, m);
      vkDestroyBuffer(g->dev, b, 0);
      vkFreeMemory(g->dev, m, 0);
    }
  };
  Buffer stage{}, spare{}, uni{};
  void begin() {
    VK(vkResetCommandBuffer(cb, 0));
    VkCommandBufferBeginInfo bi{VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
    bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    VK(vkBeginCommandBuffer(cb, &bi));
  }
  void submit(bool wait = true) {
    VK(vkEndCommandBuffer(cb));
    VkSubmitInfo si{VK_STRUCTURE_TYPE_SUBMIT_INFO};
    si.commandBufferCount = 1;
    si.pCommandBuffers = &cb;
    VK(vkQueueSubmit(queue, 1, &si, 0));
    if (wait)
      VK(vkQueueWaitIdle(queue));
  }
  struct Img {
    Gpu *g;
    uint32_t w, h;
    VkImage im;
    VkImageView view, readview;
    VkDeviceMemory m;
    VkImageLayout state = VK_IMAGE_LAYOUT_UNDEFINED;
    void to(VkImageLayout next) {
      VkImageMemoryBarrier b{VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER};
      b.oldLayout = state;
      b.newLayout = next;
      b.srcQueueFamilyIndex = b.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
      b.image = im;
      b.srcAccessMask =
          state == VK_IMAGE_LAYOUT_UNDEFINED
              ? 0
              : (VK_ACCESS_MEMORY_WRITE_BIT | VK_ACCESS_MEMORY_READ_BIT);
      b.dstAccessMask = VK_ACCESS_MEMORY_WRITE_BIT | VK_ACCESS_MEMORY_READ_BIT;
      b.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
      vkCmdPipelineBarrier(g->cb, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                           VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 0, 0, 0, 0, 1,
                           &b);
      state = next;
    }
    void init(unsigned W, unsigned H, bool coef = false) {
      w = W;
      h = H;
      VkImageCreateInfo i{VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
      i.imageType = VK_IMAGE_TYPE_2D;
      i.format =
          coef ? VK_FORMAT_R16G16B16A16_SFLOAT
               : (g->gray ? VK_FORMAT_R8_UNORM : VK_FORMAT_R8G8B8A8_UNORM);
      i.extent = {w, h, 1};
      i.mipLevels = i.arrayLayers = 1;
      i.samples = VK_SAMPLE_COUNT_1_BIT;
      i.tiling = VK_IMAGE_TILING_OPTIMAL;
      i.usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
      if (!coef)
        i.usage |= VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
      VK(vkCreateImage(g->dev, &i, 0, &im));
      VkMemoryRequirements r;
      vkGetImageMemoryRequirements(g->dev, im, &r);

      m = g->allocate(r, false);
      VK(vkBindImageMemory(g->dev, im, m, 0));
      VkImageViewCreateInfo vi{VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
      vi.image = im;
      vi.viewType = VK_IMAGE_VIEW_TYPE_2D;
      vi.format = i.format;
      vi.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
      VK(vkCreateImageView(g->dev, &vi, 0, &view));
      readview = view;
      if (!coef && g->gray) {
        vi.components = {VK_COMPONENT_SWIZZLE_R, VK_COMPONENT_SWIZZLE_R,
                         VK_COMPONENT_SWIZZLE_R, VK_COMPONENT_SWIZZLE_ONE};
        VK(vkCreateImageView(g->dev, &vi, 0, &readview));
      }
    }
    void copy(bool upload, int cols = 0, int rows = 0) {
      VkBufferImageCopy q{};
      q.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
      q.imageExtent = {w, h, 1};
      if (cols) {
        q.bufferRowLength = w;
        q.imageExtent = {uint32_t(cols), uint32_t(rows), 1};
        if (!upload)
          q.imageOffset = {2 * pad, 2 * pad, 0};
      }
      if (upload) {
        to(VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
        vkCmdCopyBufferToImage(g->cb, g->stage.b, im, state, 1, &q);
        to(VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
      } else {
        to(VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
        vkCmdCopyImageToBuffer(g->cb, im, state, g->stage.b, 1, &q);
        VkMemoryBarrier barrier{VK_STRUCTURE_TYPE_MEMORY_BARRIER};
        barrier.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
        barrier.dstAccessMask = VK_ACCESS_HOST_READ_BIT;
        vkCmdPipelineBarrier(g->cb, VK_PIPELINE_STAGE_TRANSFER_BIT,
                             VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &barrier, 0,
                             nullptr, 0, nullptr);
      }
    }
    void send(const void *p, bool coef = false) {
      memcpy(g->stage.data, p, size_t(w) * h * (coef ? 8 : 4));
      g->begin();
      copy(true);
      g->submit();
    }

    void close() {
      if (view != readview)
        vkDestroyImageView(g->dev, readview, 0);
      vkDestroyImageView(g->dev, view, 0);
      vkDestroyImage(g->dev, im, 0);
      vkFreeMemory(g->dev, m, 0);
    }
  };
  Img mid{}, finaltex{}, sc{}, usm{};
#include "shared.h"
  void start(bool r8) {
    gray = r8;
    stage.g = spare.g = uni.g = mid.g = finaltex.g = sc.g = usm.g = this;
    VkApplicationInfo app{VK_STRUCTURE_TYPE_APPLICATION_INFO};
    app.apiVersion = VK_API_VERSION_1_2;
    VkInstanceCreateInfo ci{VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO};
    ci.pApplicationInfo = &app;
    VK(vkCreateInstance(&ci, 0, &instance));
    uint32_t count = 1;
    VK(vkEnumeratePhysicalDevices(instance, &count, &phys));
    vkGetPhysicalDeviceProperties(phys, &props);
    vkGetPhysicalDeviceMemoryProperties(phys, &mem);
    vkGetPhysicalDeviceQueueFamilyProperties(phys, &count, 0);
    vector<VkQueueFamilyProperties> q(count);
    vkGetPhysicalDeviceQueueFamilyProperties(phys, &count, q.data());
    unsigned fam = 0;
    while (fam < count && !(q[fam].queueFlags & VK_QUEUE_COMPUTE_BIT))
      fam++;
    must(fam < count);

    VkPhysicalDeviceFeatures features{};
    vkGetPhysicalDeviceFeatures(phys, &features);
    must(props.apiVersion >= VK_API_VERSION_1_2);
    float priority = 1;
    VkDeviceQueueCreateInfo qi{VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO};
    qi.queueFamilyIndex = fam;
    qi.queueCount = 1;
    qi.pQueuePriorities = &priority;
    VkDeviceCreateInfo di{VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO};
    VkPhysicalDeviceFeatures enabled{};
    if (gray) {
      VkFormatProperties p{};
      vkGetPhysicalDeviceFormatProperties(phys, VK_FORMAT_R8_UNORM, &p);
      VkFormatFeatureFlags req =
          VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT |
          VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT |
          VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT |
          VK_FORMAT_FEATURE_TRANSFER_SRC_BIT |
          VK_FORMAT_FEATURE_TRANSFER_DST_BIT;
      must((p.optimalTilingFeatures & req) == req &&
           features.shaderStorageImageExtendedFormats);
      enabled.shaderStorageImageExtendedFormats = VK_TRUE;
      di.pEnabledFeatures = &enabled;
    }
    di.queueCreateInfoCount = 1;
    di.pQueueCreateInfos = &qi;
    const char *names[] = {
        VK_ANDROID_EXTERNAL_MEMORY_ANDROID_HARDWARE_BUFFER_EXTENSION_NAME,
        VK_EXT_QUEUE_FAMILY_FOREIGN_EXTENSION_NAME};
    family = fam;
    if (supportsShared()) {
      di.enabledExtensionCount = 2;
      di.ppEnabledExtensionNames = names;
    }
    VK(vkCreateDevice(phys, &di, 0, &dev));
    if (di.enabledExtensionCount)
      describe =
          reinterpret_cast<PFN_vkGetAndroidHardwareBufferPropertiesANDROID>(
              vkGetDeviceProcAddr(
                  dev, "vkGetAndroidHardwareBufferPropertiesANDROID"));
    vkGetDeviceQueue(dev, fam, 0, &queue);
    VkCommandPoolCreateInfo pi{VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
    pi.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
    pi.queueFamilyIndex = fam;
    VK(vkCreateCommandPool(dev, &pi, 0, &pool));
    VkCommandBufferAllocateInfo bi{
        VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO};
    bi.commandPool = pool;
    bi.commandBufferCount = 1;
    VK(vkAllocateCommandBuffers(dev, &bi, &cb));
    VkSamplerCreateInfo si{VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};
    si.magFilter = si.minFilter = VK_FILTER_LINEAR;
    si.addressModeU = si.addressModeV = si.addressModeW =
        VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    VK(vkCreateSampler(dev, &si, 0, &sampler));
    VkDescriptorSetLayoutBinding binds[7] = {};
    VkDescriptorType types[] = {
        VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, VK_DESCRIPTOR_TYPE_SAMPLER,
        VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,
        VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE};
    for (int i = 0; i < 6; i++)
      binds[i] = {unsigned(i), types[i], 1, VK_SHADER_STAGE_COMPUTE_BIT,
                  nullptr};
    VkDescriptorSetLayoutCreateInfo li{
        VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO};
    binds[6] = {6, VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, 1,
                VK_SHADER_STAGE_COMPUTE_BIT, nullptr};
    li.bindingCount = 7;
    li.pBindings = binds;
    VK(vkCreateDescriptorSetLayout(dev, &li, 0, &layout));
    VkPipelineLayoutCreateInfo pli{
        VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO};
    VkPushConstantRange range{VK_SHADER_STAGE_COMPUTE_BIT, 0, 16};
    pli.pushConstantRangeCount = 1;
    pli.pPushConstantRanges = &range;
    pli.setLayoutCount = 1;
    pli.pSetLayouts = &layout;
    VK(vkCreatePipelineLayout(dev, &pli, 0, &play));
    VkDescriptorPoolSize sizes[] = {
        {types[0], 3}, {types[1], 3}, {types[2], 9}, {types[3], 3}};
    VkDescriptorPoolCreateInfo dpi{
        VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO};
    dpi.poolSizeCount = 4;
    dpi.pPoolSizes = sizes;
    dpi.maxSets = 3;
    VK(vkCreateDescriptorPool(dev, &dpi, 0, &dpool));
    stage.init(size_t(W) * H * (gray ? 4 : 16),
               VK_BUFFER_USAGE_TRANSFER_SRC_BIT |
                   VK_BUFFER_USAGE_TRANSFER_DST_BIT);
    spare.init(size_t(W) * H * (gray ? 4 : 16),
               VK_BUFFER_USAGE_TRANSFER_SRC_BIT |
                   VK_BUFFER_USAGE_TRANSFER_DST_BIT);
    mid.init(W, H);
    finaltex.init(W * 2, H * 2);
    sc.init(2, 64, true);
    usm.init(2, 64, true);
    sc.send(coef_scale_fp16, true);
    usm.send(coef_usm_fp16, true);
    {
      auto &from = mid;
      auto &to = finaltex;
      VkDescriptorSetAllocateInfo ai{
          VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO};
      ai.descriptorPool = dpool;
      ai.pSetLayouts = &layout;
      ai.descriptorSetCount = 1;
      VK(vkAllocateDescriptorSets(dev, &ai, &set));
      uni.init(sizeof(NISConfig), VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT);
      VkDescriptorBufferInfo u{uni.b, 0, sizeof(NISConfig)};
      VkDescriptorImageInfo infos[6] = {};
      infos[1].sampler = sampler;
      infos[2].imageView = from.readview;
      infos[3].imageView = to.view;
      infos[4].imageView = sc.view;
      infos[5].imageView = usm.view;
      VkWriteDescriptorSet writes[6] = {};
      for (int i = 0; i < 6; i++) {
        infos[i].imageLayout = i == 3
                                   ? VK_IMAGE_LAYOUT_GENERAL
                                   : VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        auto &wr = writes[i];
        wr.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        wr.dstSet = set;
        wr.dstBinding = i;
        wr.descriptorType = types[i];
        wr.descriptorCount = 1;
        wr.pImageInfo = infos + i;
        wr.pBufferInfo = &u;
      }
      vkUpdateDescriptorSets(dev, 6, writes, 0, nullptr);
    }
  }
  VkPipeline pipes[5]{};

  VkPipeline pipeline(int variant) {
    if (pipes[variant])
      return pipes[variant];
    const bool nis = variant == 1 || variant == 3;
    auto src = nis ? (gray ? nis16_r8 : nis16) : (gray ? sgedge_r8 : sgedge);
    size_t len = nis ? (gray ? sizeof(nis16_r8) : sizeof(nis16))
                     : (gray ? sizeof(sgedge_r8) : sizeof(sgedge));
    if (variant == 4) {
      src = replay_gray;
      len = sizeof(replay_gray);
    } else if (variant >= 2) {
      if (nis) {
        src = gray ? nis16_shared_gray : nis16_shared;
        len = gray ? sizeof(nis16_shared_gray) : sizeof(nis16_shared);
      } else {
        src = gray ? sgedge_shared_gray : sgedge_shared;
        len = gray ? sizeof(sgedge_shared_gray) : sizeof(sgedge_shared);
      }
    }
    VkShaderModuleCreateInfo mi{VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO};
    mi.codeSize = len;
    mi.pCode = reinterpret_cast<const uint32_t *>(src);
    VkShaderModule module{};
    VK(vkCreateShaderModule(dev, &mi, nullptr, &module));
    VkComputePipelineCreateInfo pi{
        VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO};
    pi.layout = play;
    pi.stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    pi.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
    pi.stage.module = module;
    pi.stage.pName = "main";
    auto r = vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &pi, nullptr,
                                      &pipes[variant]);
    vkDestroyShaderModule(dev, module, nullptr);
    VK(r);
    if (nis) {
      NISConfig cfg{};
      must(NVScalerUpdateConfig(cfg, .25f, 0, 0, W, H, W, H, 0, 0, W * 2, H * 2,
                                W * 2, H * 2));
      memcpy(uni.data, &cfg, sizeof(cfg));
    }
    return pipes[variant];
  }
  // Each tile has real neighbours in an 8-pixel halo. Only write the interior.
  // Ping-pong the staging buffers. Pack tile n+1 and resolve n-1 on
  // the CPU while the Vulkan queue processes tile n. The command buffer
  // and device-local images are only reused after the previous submit.
  void scale(const uint8_t *in, int w, int h, uint8_t *dst, bool nis,
             uint64_t job, uint8_t *retained, int stridePixels,
             Imported *direct = nullptr, Img *plane = nullptr) {
    auto op = pipeline((direct ? 2 : 0) + int(nis));
    storage(3, direct ? direct->view : finaltex.view);
    if (plane)
      storage(6, plane->view);
    bool first = true;
    int c = gray ? 1 : 4;
    int px = 0, py = 0, pcols = 0, prows = 0;
    bool pending = false;
    auto consume = [&](void *data, int x, int y, int cols, int rows) {
      for (int j = 0; j < 2 * rows; ++j) {
        auto p = static_cast<uint8_t *>(data) + (j * 2 * W) * c;
        auto target = dst + ((y * 2 + j) * stridePixels + x * 2) * 4;
        if (gray) {
          if (retained)
            memcpy(retained + (y * 2 + j) * 2 * w + x * 2, p, cols * 2);
          expand(p, target, cols * 2);
        } else
          memcpy(target, p, cols * 8);
      }
    };
    for (int y = 0; y < h; y += H - 2 * pad) {
      int rows = min(H - 2 * pad, h - y);
      for (int x = 0; x < w; x += W - 2 * pad) {
        if (stopped(job)) {
          if (pending)
            VK(vkQueueWaitIdle(queue));
          throw Cancelled{};
        }
        int cols = min(W - 2 * pad, w - x);
        int xi = cols + pad * 2, yi = rows + pad * 2;
        int lo = max(0, pad - x), hi = min(xi, w - x + pad);
        for (int r = 0; r < yi; ++r) {
          auto line = static_cast<uint8_t *>(stage.data) + r * W * c;
          const auto stride = gray ? 1 : 3;
          auto p =
              in + (clamp(y + r - pad, 0, h - 1) * w + x + lo - pad) * stride;
          if (gray)
            memcpy(line + lo, p, hi - lo);
          else
            expandRGB(p, line + lo * c, hi - lo);
          for (int k = 0; k < lo; ++k)
            memcpy(line + k * c, line + lo * c, c);
          for (int k = hi; k < xi; ++k)
            memcpy(line + k * c, line + (hi - 1) * c, c);
        }
        if (pending)
          VK(vkQueueWaitIdle(queue));
        begin();
        mid.copy(true, xi, yi);
        if (direct) {
          if (first) {
            direct->transfer(true);
            if (plane)
              plane->to(VK_IMAGE_LAYOUT_GENERAL);
            first = false;
          }
          int32_t crop[] = {2 * x, 2 * y, 2 * cols, 2 * rows};
          vkCmdPushConstants(cb, play, VK_SHADER_STAGE_COMPUTE_BIT, 0,
                             sizeof(crop), crop);
        } else
          finaltex.to(VK_IMAGE_LAYOUT_GENERAL);
        vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_COMPUTE, op);
        vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_COMPUTE, play, 0, 1,
                                &set, 0, nullptr);
        vkCmdDispatch(cb, ((cols + pad) * 2 + 15) / 16,
                      ((rows + pad) * 2 + 7) / 8, 1);
        if (direct) {
          if (x + cols == w && y + rows == h)
            direct->transfer(false);
        } else
          finaltex.copy(false, cols * 2, rows * 2);
        submit(false);
        std::swap(stage, spare);
        if (pending && !direct)
          consume(stage.data, px, py, pcols, prows);
        px = x;
        py = y;
        pcols = cols;
        prows = rows;
        pending = true;
      }
    }
    if (pending) {
      VK(vkQueueWaitIdle(queue));
      if (!direct)
        consume(spare.data, px, py, pcols, prows);
    }
  }
  ~Gpu() {
    if (dev) {
      vkDeviceWaitIdle(dev);
      for (auto pipe : pipes)
        vkDestroyPipeline(dev, pipe, nullptr);
      vkDestroyDescriptorPool(dev, dpool, nullptr);
      vkDestroyPipelineLayout(dev, play, nullptr);
      vkDestroyDescriptorSetLayout(dev, layout, nullptr);
      vkDestroySampler(dev, sampler, nullptr);
      vkDestroyCommandPool(dev, pool, nullptr);
      uni.close();
      stage.close();
      spare.close();
      mid.close();
      finaltex.close();
      sc.close();
      usm.close();
      vkDestroyDevice(dev, nullptr);
    }
    if (instance)
      vkDestroyInstance(instance, nullptr);
  }
};

#undef VK
#undef must
