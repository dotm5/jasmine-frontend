# 自动测试与 Android 发布

## 触发方式

- 前端 `master` 推送和 PR：Flutter 单元/组件测试、Python 工具测试、静态分析。
- 前端 `master` 推送：测试通过后构建 Android ARM64，自动创建 `ci-<commit>` 预发布。推送的末条提交信息含 `[artifact-only]` 时，仅保留 Actions 产物，跳过公开预发布。
- 前端 `v*` 标签：执行相同检查后创建正式 Release。Actions 的 Android Release 也可手动运行。
- 后端 `main` 推送和 PR：Rust 单元测试、SQLite 冒烟、工具测试和 ARM64 编译。
- 后端 `main` 推送成功：创建私有 `backend-<commit>` 预发布；`backend-v*` 标签创建正式发布。

发布先后顺序为后端提交与推送 → 前端更新 `native/` gitlink → 前端提交与推送。
前端构建严格使用 gitlink 指定的后端提交，不跟随移动的 `main`。已有 Release 不覆盖；
重新发布请使用新提交或新标签。

## 阅读功能检查

在原生后端仓库内运行 `python scripts/ci_android.py --host-only` 会生成
`target/debug/examples/bridge_stdio_fixture` 和同一版本的宿主动态库。前端集成测试
使用 `JASMINE_TEST_BRIDGE_BINARY` 指定该测试程序，并在相邻的 `debug` 目录加载动态库。
Windows 对应 `bridge_stdio_fixture.exe` 和 `rust.dll`，Linux 对应 `librust.so`。

`flutter test tool_tests --no-pub` 会验证 OpenCC 双向词组转换、原图到增强帧的切换、
缓存键、源文件保留和多帧图片。发布时另行检查 APK 中两组读取和释放函数的导出。
完整的背景折射效果和 Android 返回手势仍需在支持相应功能的设备上体验。

## 发布内容

每次发布两份 ARM64 APK，共用包名、签名、版本码和后端提交。安装时二选一，可互相覆盖。
- CPU 版默认关闭图片超分。CI 拒绝打入任何 QNN、LiteRT 或 HTP 适配库。
- Snapdragon 版针对 SM8650 的 Hexagon V75，启用 ArtCNN C4F16 2× 至 5× 加速。
  新配置自动增强低于屏幕短边宽度的静图，保留用户已选的模型和开关。
  在阅读设置中点按“超分硬件加速”查看当前设备、测试耗时、与 CPU 的差异和最近一页耗时。
  画质或速度未达标时，依次检查系统加速器、OpenCL 和 CPU。

CI 用 `scripts/hybrid/prepare.py` 准备校验过的模型及着色器，设置 `JASMINE_HYBRID=true` 后用 `scripts/build_snapdragon.py` 校验上游 AAR 并提取所需组件。Gradle 的环境变量
和 Flutter 的 `--dart-define` 同时设置 `JASMINE_SNAPDRAGON=true` 才能完整启用。
两份包分别通过 `scripts/verify_local_apk.py` 校验，骁龙版增加 `--snapdragon`。
Hexagon 对象使用固定 SHA-256 校验，ARM64 库检查 ELF 段对齐。发布同时附带
`SHA256SUMS.txt`、`build-manifest.json`、`snapdragon-manifest.json` 和 `licenses.zip`。
清单记录前后端提交、库摘要、签名证书、测试覆盖及 Actions 运行地址。
私有后端 Release 附带独立二进制 bundle 和 SHA-256 校验。

当前固定 Flutter 3.29.3、Rust 1.97.1、NDK 26.3.11579264、Android SDK 35、JDK 21。
CI runner 是临时 Linux 环境；现有 Windows 本地构建入口不变。

## 逐页超分诊断

打开「阅读设置 → 逐页超分耗时」查看本章最近 100 条任务。骁龙版在 SM8650 上使用[混合方案](../scripts/hybrid/README.md)，4× 采用 2× 模型和 2× 空域放大。若不可用则回退到两次 2×。
3× 和 5× 分别从 4×、8× 做面积缩小。选择更高倍数会增加计算和内存消耗。
单页最终像素上限为硬件 2× 和 3× 为 25,165,824、硬件 4× 为 41,943,040、硬件 5× 为 37,748,736、CPU 6,291,456。高倍硬件任务无法安全回退时保留原图。
CPU 的中间图也受同样的 CPU 上限约束。动图保持原样。

骁龙版使用可见范围和翻页间隔决定是否提前处理后续页，单页、双页和连续滚动均支持。
缓慢连续阅读时沿当前方向多准备 1–3 页，5× 至多准备 1 页。常规预取预算为 96 MiB。
骁龙 ArtCNN C4F16 的 4× 档允许单页输出 160 MiB。阅读器按 RGBA 原始字节计算可见与预取图，常规骁龙版合计上限 448 MiB。混合版允许 896 MiB，包含回翻保留页，另为 2× RGB888 和 4× R8 缓存分别预留 144 和 192 MiB，整体按前台 2 GiB 预算调度。仅骁龙包携带该组件。
常规骁龙版超过 96 MiB 的单页、混合版全部 4× 任务在回读前检查 Android 内存余量。可见页需在低内存阈值以上预留三份输出加 512 MiB，预取页额外多留 256 MiB。预取余量不足时暂停预取 15 秒，用户翻到该页时仍可立即重新判断。收到系统内存警告或可见页余量不足时，保持已显示图片，暂停新大图和预取 15 秒。退到后台时释放 4× 图。
在「始终开启」模式使用自动硬件加速、ArtCNN C4F16 和 4×，可保持超分偏好，手势初始比例仍为适屏。
拖动进度条或快速跳跃时停止预处理，活动硬件任务可在分块之间取消。停稳后先处理当前页。
内存紧张时本章会停止预处理。关闭超分可保留原始显示。

使用 Python 3 和 ADB 运行以下命令，连接多台设备时增加 `--serial 设备号`。

```powershell
python scripts/watch_reader.py --seconds 90 --csv .tmp/reader.csv
```

脚本暂时开启 `log.tag.JasmineSR` 的 DEBUG 级别，按 Ctrl+C 或计时结束后自动还原。
只读 JasmineSR 标签，不清除其他系统日志。记录章内页序、输入尺寸、倍率、加速器和耗时，无书名、路径或 URL。
`engine=HTP` 表示使用高通 NPU。`compute_us` 是分块推理调用之和（含委托接口开销），
`native_us` 是整页原生处理，`ready_us` 还包含排队、像素回读和生成增强图片。
三者均以微秒计，排除下载、原图解码和屏幕刷新。
混合方案中，`compute_us` 是整个首段耗时，含分块、推理、拼接与必要的色度重建。`gpu_us` 包含传输与回读。
`engine=Cache` 配合 `hit2` 或 `hit4` 表示原生层复用。前者仍可能执行 GPU 放大。Flutter 的 `event=frame` 只标识下一次帧回调。并行版的 `queue_us` 包含设备锁和按序交付等待，`native_us` 不包含这些排队时间。

混合 4× 方案在漫画详情页预热 NPU 与 Vulkan，独立打开阅读器也支持按需启动。Android 13 及以上的 SM8650 额外支持将有效分块写入 Android 图形缓冲，再通过 Flutter 外部纹理呈现。逐页事件 `direct=1` 表示纹理已提交，`surface_us` 表示申请耗时。若同时记录 `gpu_shared=1`，表示 Vulkan 已将 4× 结果写入与 Flutter 端 ID 一致的 Android 硬件缓冲，省去最终像素回读与分块搬运。申请和 NPU 推理可能重叠。原图与 NPU 中间结果仍有复制。内存和帧开销需连同图形分配一起实测。CPU 包不携带混合库。
`mode=prefetch` 指提前处理，`event=cache_hit` 指进入可见范围时已有增强图。
自由放大滚动的双指缩放上限默认 8×，可以单独调至 30×。双击默认 2×。手势倍率不改变超分输出尺寸。
放大后可平移至首尾两端。双指缩放时保留已显示图片，跨过 1× 不会替换列表视口，手势结束后恢复调度。
跳页查看 `event=pace` 和 `status=cancel`。缓存命中不重复计入模型耗时。

## 密钥与公开范围

- `BACKEND_DEPLOY_KEY`：专属于后端仓库的只读 SSH 部署密钥，仅受信任的发布任务检出后端时使用。
- `ANDROID_SIGNING_KEY_BASE64`、`ANDROID_SIGNING_STORE_PASSWORD`、`ANDROID_SIGNING_KEY_PASSWORD`：稳定签名材料。
- 公共 `ci/android-signing.sha256` 固定证书摘要，校验不一致即停止发布。当前签名与既有 Local APK 相同，支持保留数据覆盖安装；与上游原版签名不同。
- PR 测试不读取私有后端，不接触部署或签名密钥。发布仅允许本仓库的 `master` 或 `v*` 标签。
- 私有后端源码与构建缓存不上传公开 artifact。公开发布任务的 Rust 编译及跨语言测试日志不输出，避免错误诊断包含私有源码；失败可在私有后端 CI 或本地复现。
- 上传产物使用明确白名单，发布权限仅授予独立 publish job；不保存个人 gh 令牌到仓库 secrets。
- 如需轮换密钥，在仓库设置更新 secrets，并同步证书摘要。更换签名会影响旧安装的直接升级，请先规划数据迁移。

原有 OHOS 工作流保留但禁用，本轮不承诺尚未验证的多平台产物。

## 验收范围

CI 的 API 覆盖使用 loopback HTTP、合成账号/页图和新建 SQLite，包含真实 Dart → Rust 路径。
签名、JNI 库一致性、16 KiB 对齐和 Android 自适应 manifest 均在发布前核验。
这些检查不代表真实账号、远端 API/CDN 或实机阅读已验收。

参考：[GitHub 部署密钥](https://docs.github.com/en/authentication/connecting-to-github-with-ssh/managing-deploy-keys)、
[工作流权限](https://docs.github.com/en/actions/concepts/security/github_token)。
