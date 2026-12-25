// Included inside Gpu. Android's producer fence has signalled before bindGpu.
// Import one fresh output, then transfer queue ownership back before publish.
uint32_t family = 0;
PFN_vkGetAndroidHardwareBufferPropertiesANDROID describe = nullptr;
bool supportsShared() {
  uint32_t count = 0;
  VK(vkEnumerateDeviceExtensionProperties(phys, nullptr, &count, nullptr));
  vector<VkExtensionProperties> list(count);
  VK(vkEnumerateDeviceExtensionProperties(phys, nullptr, &count, list.data()));
  bool ahb = false, foreign = false;
  for (auto &ext : list) {
    ahb |= !strcmp(
        ext.extensionName,
        VK_ANDROID_EXTERNAL_MEMORY_ANDROID_HARDWARE_BUFFER_EXTENSION_NAME);
    foreign |=
        !strcmp(ext.extensionName, VK_EXT_QUEUE_FAMILY_FOREIGN_EXTENSION_NAME);
  }
  if (!ahb || !foreign)
    return false;
  VkPhysicalDeviceExternalImageFormatInfo info{
      VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO};
  info.handleType =
      VK_EXTERNAL_MEMORY_HANDLE_TYPE_ANDROID_HARDWARE_BUFFER_BIT_ANDROID;
  VkPhysicalDeviceImageFormatInfo2 spec{
      VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2};
  spec.pNext = &info;
  spec.format = VK_FORMAT_R8G8B8A8_UNORM;
  spec.type = VK_IMAGE_TYPE_2D;
  spec.tiling = VK_IMAGE_TILING_OPTIMAL;
  spec.usage = VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
  VkExternalImageFormatProperties ext{
      VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES};
  VkImageFormatProperties2 fmt{VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2};
  fmt.pNext = &ext;
  auto query = reinterpret_cast<PFN_vkGetPhysicalDeviceImageFormatProperties2>(
      vkGetInstanceProcAddr(instance,
                            "vkGetPhysicalDeviceImageFormatProperties2"));
  return query && query(phys, &spec, &fmt) == VK_SUCCESS &&
         (ext.externalMemoryProperties.externalMemoryFeatures &
          VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT);
}
struct Imported {
  Gpu *g;
  VkImage image{};
  VkDeviceMemory memory{};
  VkImageView view{};
  explicit Imported(Gpu *owner) : g(owner) {}
  Imported(const Imported &) = delete;
  ~Imported() {
    if (view)
      vkDestroyImageView(g->dev, view, nullptr);
    if (image)
      vkDestroyImage(g->dev, image, nullptr);
    if (memory)
      vkFreeMemory(g->dev, memory, nullptr);
  }
  void attach(AHardwareBuffer *buffer, int w, int h) {
    must(g->describe && buffer && w <= g->props.limits.maxImageDimension2D &&
         h <= g->props.limits.maxImageDimension2D);
    AHardwareBuffer_Desc desc{};
    AHardwareBuffer_describe(buffer, &desc);
    must(desc.width == w && desc.height == h);
    VkAndroidHardwareBufferFormatPropertiesANDROID format{
        VK_STRUCTURE_TYPE_ANDROID_HARDWARE_BUFFER_FORMAT_PROPERTIES_ANDROID};
    VkAndroidHardwareBufferPropertiesANDROID props{
        VK_STRUCTURE_TYPE_ANDROID_HARDWARE_BUFFER_PROPERTIES_ANDROID};
    props.pNext = &format;
    VK(g->describe(g->dev, buffer, &props));
    must(format.format == VK_FORMAT_R8G8B8A8_UNORM &&
         (format.formatFeatures & VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT));
    VkExternalMemoryImageCreateInfo external{
        VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO};
    external.handleTypes =
        VK_EXTERNAL_MEMORY_HANDLE_TYPE_ANDROID_HARDWARE_BUFFER_BIT_ANDROID;
    VkImageCreateInfo ci{VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
    ci.pNext = &external;
    ci.format = format.format;
    ci.imageType = VK_IMAGE_TYPE_2D;
    ci.extent = {desc.width, desc.height, 1};
    ci.mipLevels = ci.arrayLayers = 1;
    ci.samples = VK_SAMPLE_COUNT_1_BIT;
    ci.tiling = VK_IMAGE_TILING_OPTIMAL;
    ci.usage = VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
    VK(vkCreateImage(g->dev, &ci, nullptr, &image));
    VkMemoryDedicatedAllocateInfo dedicated{
        VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO};
    dedicated.image = image;
    VkImportAndroidHardwareBufferInfoANDROID imported{
        VK_STRUCTURE_TYPE_IMPORT_ANDROID_HARDWARE_BUFFER_INFO_ANDROID};
    imported.buffer = buffer;
    imported.pNext = &dedicated;
    VkMemoryAllocateInfo alloc{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO};
    alloc.pNext = &imported;
    alloc.allocationSize = props.allocationSize;
    alloc.memoryTypeIndex = g->mt(props.memoryTypeBits, 0);
    VK(vkAllocateMemory(g->dev, &alloc, nullptr, &memory));
    VK(vkBindImageMemory(g->dev, image, memory, 0));
    VkImageViewCreateInfo vi{VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
    vi.image = image;
    vi.format = ci.format;
    vi.viewType = VK_IMAGE_VIEW_TYPE_2D;
    vi.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    VK(vkCreateImageView(g->dev, &vi, nullptr, &view));
  }
  void transfer(bool acquire) {
    VkImageMemoryBarrier b{VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER};
    b.image = image;
    b.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    b.srcQueueFamilyIndex = acquire ? VK_QUEUE_FAMILY_FOREIGN_EXT : g->family;
    b.dstQueueFamilyIndex = acquire ? g->family : VK_QUEUE_FAMILY_FOREIGN_EXT;
    b.oldLayout = acquire ? VK_IMAGE_LAYOUT_UNDEFINED : VK_IMAGE_LAYOUT_GENERAL;
    b.newLayout = VK_IMAGE_LAYOUT_GENERAL;
    if (acquire)
      b.dstAccessMask = VK_ACCESS_SHADER_WRITE_BIT;
    else
      b.srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT;
    vkCmdPipelineBarrier(g->cb,
                         acquire ? VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT
                                 : VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                         acquire ? VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT
                                 : VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT,
                         0, 0, nullptr, 0, nullptr, 1, &b);
  }
};
void storage(int binding, VkImageView view) {
  VkDescriptorImageInfo info{};
  info.imageView = view;
  info.imageLayout = VK_IMAGE_LAYOUT_GENERAL;
  VkWriteDescriptorSet write{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};
  write.dstSet = set;
  write.dstBinding = binding;
  write.descriptorCount = 1;
  write.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
  write.pImageInfo = &info;
  vkUpdateDescriptorSets(dev, 1, &write, 0, nullptr);
}
void replay(Imported &dst, Img &plane) {
  auto op = pipeline(4);
  storage(3, dst.view);
  storage(6, plane.view);
  begin();
  dst.transfer(true);
  plane.to(VK_IMAGE_LAYOUT_GENERAL);
  vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_COMPUTE, op);
  vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_COMPUTE, play, 0, 1, &set,
                          0, nullptr);
  vkCmdDispatch(cb, (plane.w + 15) / 16, (plane.h + 7) / 8, 1);
  dst.transfer(false);
  submit();
}
