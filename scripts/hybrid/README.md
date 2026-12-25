# Android 骁龙混合超分

这个选项只在 JASMINE_SNAPDRAGON 和 JASMINE_HYBRID 同时设为 true 时打包。CI 仅在骁龙版启用，CPU 版不携带混合库。设备范围为已验证的 SM8650 / Hexagon V75，支持 2×、4×，要求原图不透明且宽高均至少 128。读图失败、透明、设备不兼容或加速不可用时走原有 Rust 路径，失败时继续显示原图。

### 本地复现

前提是已按仓库说明准备好 ARM64 原生后端、Flutter 工具链、Android NDK 26.3.11579264 和本地 Python 环境。模型转换用到 numpy 2.5.5、onnx 1.24.0、flatbuffers 26.12.11、tflite 2.18.0。下面的路径对应本工作区。其他环境可用带这些依赖的 Python 替换转换命令。

```powershell
. ./.toolchains/activate-arm64.ps1
$env:PYTHONPATH=(Resolve-Path .toolchains/sr-onnx).Path
$env:JASMINE_SNAPDRAGON="true"
$env:JASMINE_HYBRID="true"
.tmp/cal/Scripts/python.exe scripts/hybrid/prepare.py
python scripts/build_snapdragon.py
```

首条 Python 命令校验上游源文件，按固定图转换 TFLite 并用 NDK glslc 编译 9 个着色器。第二条命令校验生成物 SHA-256，编译可选库并写入 .tmp/hybrid/package。已准备好转换结果的机器只需第二条命令。沿用仓库现有 Android 构建流程，保持上述两个环境变量，并为 Flutter 传入 `--dart-define=JASMINE_SNAPDRAGON=true`。Gradle 会增加独立的 jniLibs 和许可证目录。校验 APK 时用 `scripts/verify_local_apk.py --snapdragon`。关闭本地开关时不要把额外库复制到原骁龙目录。

### 选择与预算

- 在阅读设置中使用硬件自动加速、ArtCNN C4F16、始终开启、4×。超分倍数与手势缩放独立。2× 只执行第一段。
- ArtCNN C4F16_DS 处理灰度、低彩度或检测到明显 8 像素块边界的页面，其余交给 CuNNy 4×24 NVL。两者均输出 2×。第二段由 Vulkan 完成。当前页和快节奏预取用 SGSR 边缘方向版，节奏未知或平均翻页间隔至少 900 ms 的预取用 NIS，锐化参数 0.25。回翻直接复用已有 4× R8 结果，不因预取策略切换而重复锐化。
- 前台硬件混合 4× 的预算为 2 GiB。896 MiB 用于已显示、回翻和预取的 RGBA 图，144 MiB 用于 2× RGB888 缓存，192 MiB 用于 4× 灰度 R8 缓存。另留 320 MiB 给转换缓冲区、496 MiB 给应用和渲染开销。只按需分配，单页仍限 160 MiB。设备内存不足、应用进入后台或离开章节时回收缓存。RSS 和设备可用内存仍参与判断，进程总内存会随系统和驱动变化。
- 对通过不透明检查的彩页，2× 缓存每像素只存 RGB 三字节。与 192 MiB RGBA 缓存可容纳相同的像素数，在生成 2× 输出或上传 GPU 分块时才恢复全不透明通道。日志中的 RGBA 指交付格式。4× 灰度命中时在锁内只取共享引用，锁外在 GPU 或兼容路径上展开到 RGBA。
- 进入漫画详情页时异步预热两张 NPU 推理图和 Vulkan 的两种像素格式、两组着色器。直开阅读器、恢复前台和设置变化也会检查预热状态。同一批请求复用准备过程。最后一个阅读器退出时清空页面数据，模型保留 30 秒再释放，进入后台和内存压力可提前结束。只尝试在应用私有缓存里留存编译结果。缓存按权重标识区分，不写入阅读像素。常规滑动和跳页停稳后优先处理视口中心，顺序阅读保留紧邻的上一页。最多同时推进两页。NPU 和 GPU 分别串行访问，下一页首段可与前一页的 GPU 放大和上传重叠。稳定阅读时允许两张预取页一起处理。预取和中心页可提前复制，创建 Flutter 纹理前等待上一页交付。可见的非中心页先等待再复制，给中心页留出带宽。Vulkan 交替使用两块暂存区，让 CPU 准备下一块或回收上一块时 GPU 继续工作。彩色、灰度均启用双缓冲时，增加约 20 MiB。
- 在 Android 13 以上的 SM8650 设备上，混合 4× 且输出至少 16 MiB 的页面优先使用外部纹理。PageTextures 在工作线程通过 ImageWriter 取得 RGBA8888 硬件缓冲，检查写入栅栏。Vulkan 用专用分配导入该缓冲，SGSR 或 NIS 直接写入有效区域。每块输入最多 1008 × 1008，四周各取 8 像素邻域，输出裁去 16 像素边界。灰度页同时写 GPU R8 图，回翻用计算着色器展开。所有块完成并移交队列所有权后才从 ImageReader 发布，核对两侧 HardwareBuffer ID 一致。原图继续保留布局和输入处理，成功交付后跳过底层原图绘制。
- 新页并行启动 Android 缓冲申请、原图回读和 NPU 第一段。到 Vulkan 输出阶段仍未就绪时，原生工作线程额外等待最多 80 ms。并行申请失败、缺少扩展或设备不支持时按可用性退回 ANativeWindow 或 memfd 路径。R8 命中时无需推理，优先保证输出可用。后台、离屏回收、取消和销毁都会释放纹理。图形缓冲区存在行对齐，计算窗口按逻辑像素大小计，使用 dumpsys 同时监视图形内存。
- 外部纹理安装依赖 Android 端注册 jasmine/page_texture 通道和 JNI 绑定。只替换 Flutter AOT 和原生库时，旧外壳缺少通道，将自动保留兼容路径。安卓标准构建包含 Java 通道类，只有选用混合组件和满足设备条件时才申请图像。普通包不新增原生依赖。
- 兼容路径的大图使用 memfd 共享内存，在 Flutter 工作线程上复制。读取失败自动回退。转交前使用 MADV_DONTNEED 释放原生写入映射的驻留页，原图保留到增强图完成。严格灰度才使用 R8。复用本章的 4× 灰度页或 2× 中间张量时跳过原图回读。
- `python scripts/watch_reader.py --seconds 90 --csv .tmp/reader.csv` 记录当前设备的阅读事件。选用尚不存在的文件名。首段、GPU、排队、就绪分列，单位为微秒。direct=1 表示已交给 Flutter 外部纹理，gpu_shared=1 另表示 Vulkan 直接写入已核对 ID 的显示缓冲。surface_us 统计申请纹理的时间，可与 worker_us 重叠，不应累加。外部纹理路径的 upload_us 统计发布到引擎的时间，copy_us 为零。上游仍有原图回读、推理输入与 GPU 分块上传。origin 和 device 区分预热入口及设备。另有 warm_us（初始化）、read_us（原图回读）、copy_us（转交缓冲区）、upload_us（Flutter 生成图像）、shared（共享内存路径）和 focused（调度时是否为中心页）。paired=1 表示该任务与前一页在途阶段重叠。queue_us 含等待 NPU、GPU、按序发布的时间，三个分量分别记录为 npu_wait_us、gpu_wait_us、order_us，不要重复相加。冷启动可能包含图初始化等待。只有 `event=cache_hit` 说明进入视口时已有增强图。原生层 `hit2=1` 表示复用第一段，`hit4=1` 表示直接复用黑白页的最终灰度像素。命中后仍需展开和交付。
- 8 张离线图片循环的自动化入口仅用于本机基准，正常应用没有测试入口。在线数据和发布签名不参与本地验证。

### 上游

[CuNNy](https://github.com/funnyplanter/CuNNy/tree/906031bb00c15dd6a6bbbaa21c0eb0b724ca8437)、[ArtCNN](https://github.com/Artoriuz/ArtCNN/tree/0837e5326e710f49e2ab0a8d995da0708047442e)、[SGSR](https://github.com/SnapdragonGameStudios/snapdragon-gsr/tree/d926f074bcb9d714e179f1ce0fcb9ee2eeb5074e)、[NIS](https://github.com/NVIDIAGameWorks/NVIDIAImageScaling/tree/35e13ba316c98eeecf16f37eae70ce88019911f6) 使用固定提交。转换只读取固定权重数组，不执行 pickle 对象。脚本随可选组件放入四份上游许可文件。CuNNy 采用 [LGPL v3](https://github.com/funnyplanter/CuNNy/blob/906031bb00c15dd6a6bbbaa21c0eb0b724ca8437/LICENSE)。改动摘要见 HYBRID-NOTICE.txt。发布产物 licenses.zip 包含原始权重、使用的转换与构建源码以及许可文件。

### 独立重建与替换

在空目录解压 licenses.zip，设置 ANDROID_NDK_HOME 指向 NDK 26.3.11579264。在 Linux x86_64 使用 Python 3.12 执行以下命令，无需私有后端。首次构建会拉取固定版本的着色器、通知文件和运行库。

```sh
python -m venv .venv
.venv/bin/python -m pip install -r scripts/hybrid/requirements.txt
.venv/bin/python scripts/hybrid/prepare.py
.venv/bin/python scripts/build_snapdragon.py --hybrid-only
```

修改权重或着色器后，按自己的输入更新 models.py、fetch.py 或 build.py 中相应的校验值。保留库名和 JNI、FFI 接口。将产出的 .tmp/hybrid/libjasmine_sr.so 替换到骁龙 APK 的 lib/arm64-v8a/libjasmine_sr.so，重新 zipalign 并使用自己的密钥通过 apksigner 签名。在单独测试设备或模拟器上安装。不同签名不能直接覆盖原应用。
