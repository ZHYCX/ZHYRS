# ZHYRS · 本地 AI 视频超分 / 补帧与图片超分

ZHYRS 是一款**完全在本地运行、不联网不上传**的多端 AI 画质增强工具，覆盖 **iOS、Android、macOS** 三个平台。支持视频超分辨率、1–4 倍 / 24–240fps 光流补帧、图片超分（无损 PNG），以及导入自定义模型。

- **显示名与彩蛋**：三端桌面显示名均为 **ZHYRsPro**（macOS 未解锁彩蛋时窗口标题显示 ZHYRS，点击「解锁 Pro」后窗口标题与软件内品牌字立即变为 ZHYRsPro）。Pro 不是付费功能，只是一个趣味彩蛋（见下文）
- **三端统一四菜单 UI**：iOS、Android、macOS 统一为底部四栏液态玻璃菜单：`超分辨率` / `补帧` / `图片超分` / `设置`，菜单透镜与参数分段器支持弹性滑动与横向拖动切换
- **液态水滴形变动画（v1.3.0 / v1.2.8 新增）**：点击或拖动切换分段器 / 底部菜单时，选中玻璃胶囊像水滴一样**拉长成不对称水滴形吸附过去再回弹收缩**（iOS / macOS 26 使用原生 `glassEffectID` 液态形变，Android 使用前后缘非对称弹簧 + 速度横向拉伸模拟），文字始终清晰显示在最上层
- **液态玻璃滑块全面回归**：参数 chips 采用「磨砂胶囊底托 + 液态玻璃水滴透镜」，所有数值微调均使用「玻璃轨道 + 玻璃球拇指滑块」
- **隐私零上传**：全部解码、AI 推理、编码均在设备本地完成，成品直接写入相册或桌面

## 📦 当前版本与安装方式

| 平台 | 当前版本 | 安装包形态 | 安装说明 |
| :--- | :--- | :--- | :--- |
| **iOS** | **1.3.0**（build 13） | 未签名 `.ipa`（`com.videosr.ios`，显示名 ZHYRsPro） | 用 **小白签 / Sideloadly / AltStore** 自签安装；自签时保持默认设置让工具一并签名内嵌的灵动岛 `.appex` 扩展 |
| **Android** | **1.2.8**（versionCode 11） | 已签名 `.apk`（`com.videosr.app`，显示名 ZHYRsPro） | 签名与历史版本一致，可直接覆盖安装，最低 Android 8.0（API 26） |
| **macOS** | **1.3.0**（build 7，Apple Silicon） | `.dmg`（`arm64`，显示名 ZHYRsPro） | 拖入「应用程序」即可；首次打开若提示未验证开发者，右键「打开」即可 |

---

## 界面预览

| iOS · 超分辨率 | iOS · 补帧 | iOS · 图片超分 | iOS · 设置 |
| :---: | :---: | :---: | :---: |
| ![iOS SR](screenshots/ios-sr-tab.png) | ![iOS Interp](screenshots/ios-interp-tab.png) | ![iOS Image](screenshots/ios-image-tab.png) | ![iOS Settings](screenshots/ios-settings-tab.png) |

| Android · 超分辨率 | Android · 图片超分 |
| :---: | :---: |
| ![Android SR](screenshots/android-sr-tab.png) | ![Android Image](screenshots/android-image-tab.png) |

---

## ✨ 核心功能

### 1. 超分辨率（iOS / Android / macOS）
- 模型可选（内置轻量高清、极速 2×、动漫、极致精修 x4plus 大模型等）+ **下拉选择**不占满屏；自定义模型在「管理 / 模型库」弹窗内导入与删除。
- **分辨率与倍率**：720P / 1080P / 2K / 4K / 模型原生档位 + **360–2160P 玻璃球滑块**微调输出短边，设置项全部使用玻璃透镜分段器。
- **可交互分屏拉杆**：左边原图、右边超分图，拖动滑块即可对比；超分运行过程中支持**双指捏合 / 滚轮缩放（1×～8×）**、放大后拖动平移、双击放大/还原。
- 720P / 1080P / 2K / 4K / 模型原生输出，可选处理范围（3s / 5s / 10s / 完整），原音轨无损封装。
- **锐度三档（v1.2 新增）**：`自然` / `均衡`（默认）/ `高锐`（模型原始输出）。通过原生层可分离高斯去边缘光晕 + 原图双线性参考回混抑制 Real-ESRGAN 的锐化白边与颗粒感；iOS / Android（超分与图片放大）/ macOS 均支持并记忆选择。
- iOS 支持**灵动岛实时活动（Live Activities）与持续后台长任务**：iOS 26+ 优先通过 `BGContinuedProcessingTask`（通配符标识 `com.videosr.ios.continued.*`，按次生成 UUID 后缀）在用户切到后台后继续执行 CoreML 超分/补帧/图片放大数分钟以上，由系统显示进度灵动岛，点击灵动岛只回到原进程当前界面，不重开任务；iOS 17–25 或模拟器自动回退到普通后台任务 + 自定义 ActivityKit 灵动岛（深链 `zhyrs://task/sr|interp|image` 仅切回对应标签页）。

### 2. 补帧（1×–4× 倍率 / 24–240fps 定帧率）
- **三端同步补帧页**（iOS / Android / macOS）：macOS 1.3.0 起新增独立「补帧」菜单，由 `sr_worker.py --mode interp` 驱动 ffmpeg `minterpolate` 光流运动补偿 + VideoToolbox 硬件编码 + 内置便携 ffmpeg 无损直封原 AAC 音轨，支持 `按倍率`（1–4×）/ `定帧率`（24–240fps）、运动补偿百分比（0% 纯叠化～150% 强化）、精度三档（极速 / 均衡 / 精细）、画质短边档（原生 / 720P / 1080P）与处理范围（完整 / 3 / 5 / 10 秒）。`按倍率`（1× / 2× / 3× / 4×）或 `定帧率`（60 / 90 / 120 / 144 / 240 快捷档 + **24–240fps 微调滑块**）。定帧率按目标时间戳逐帧插值，支持 **30 → 80fps** 等非整数帧率，成片时长与动作节奏保持不变。
- **输出画质档**：可选 `原生` / `1080P` / `720P`（Android 单趟 YUV→目标尺寸转换，省掉全尺寸中间缓冲；高分辨率素材选 720P 更轻快）。
- **智能跳算与直通**：1× 或目标帧率接近源帧率时直接走**原帧直通不空算**；近似重复帧自动跳过运动矢量计算（传纯叠化），降低功耗与卡顿风险。
- **无损原音轨**：视频轨与音轨分开处理，最后用无损封装把原 AAC 音轨合回成片并**截齐到画面时长**（Android 补帧由此彻底告别无音轨问题；iOS 同时根治了“先写满视频再补音轨”导致的复用器窗口卡死）。
- **防卡死与超时回退**：编码器就绪等待、输出缓冲等待、AVAssetWriter 写入与 ANE 推理均设有超时保护；iOS CoreML 推理若 ANE 通道超时未返回，自动切换到独立加载的 GPU / CPU 备用通道继续完成，不再卡在 22% 或 98%。
- iOS 使用 **Vision 硬件光流**（最长边 960 小图估算 + 多核并行补偿）；Android 使用亮度块匹配运动估计 + 双向补偿 + `MediaCodec` 硬件编码。

### 3. 图片超分（iOS / Android / macOS 全端支持）
- **严格只接受图片**（JPG / PNG / HEIC / WebP 等）：选择器与解码双重校验，放入视频直接拒绝并给出明确提示。
- **参数全开放**：倍率 `2×` / `4×` / `自定义` / `原生`，拖动 **1.0–4.0× 玻璃球微调滑块**自动切入自定义倍率；`画质` 行提供 `原生 / 720P / 1080P / 2K / 4K` 短边画质档（与倍率互斥）；`锐度` 提供 `自然 / 均衡 / 高锐` 三档玻璃透镜切换。
- **模型可选**：iOS / macOS 默认照片纹理专属 **SwinIR-M**，也支持所有内置模型与导入的外部模型；Android 使用 NCNN 模型推理。
- **低内存输入规划**：图片超分复用视频超分的模型输入规划与分瓦片推理（macOS/iOS `SRTiler` 分块、Android `processVideoFrame` 输入尺寸规划），大幅压低峰值内存避免大图 OOM 被系统回收。
- **只提示、不偷改尺寸**：预计输出超过像素参考阈值（12–16MP）时，仅在界面脚注或日志给出非阻断提示（如「输出尺寸较大，耗时较长，建议保持前台」），**绝不自动缩小输出尺寸，也不因像素上限抛错**，严格按用户设定输出。
- **无损 PNG 与对比**：输出无损 PNG（iOS 保存相册或文件、Android 存入相册并支持分享、macOS 自动复制到桌面），支持前后拉杆对比与局部细节放大预览。

### 3.5 液态玻璃水滴形变与玻璃球滑块（三端统一实现）
- **单水滴液态形变分段器（macOS / iOS 26）**：`GlassEffectContainer` + 仅选中项 `.glassEffect(...).glassEffectID(..., in: namespace)`，未选中项为磨砂底托上的纯文字。这样点击或拖动切换时，原生液态玻璃渲染器会把胶囊形变拉成「尖长尾 + 圆鼓头」的水滴吸附到目标项再回弹，且因为玻璃直接包裹选中按钮自身的 label，文字永远在玻璃上层清晰可读（不会遮挡文字，也不会出现一排灰胶囊）。macOS 回退分支 `fallbackBody` 使用精确像素坐标 `GlassCapsuleLens`（`.ultraThinMaterial` + 折射渐变），避免首次布局缓存旧尺寸导致窄栏偏移。
- **Android 水滴拉伸弹簧**：`GlassWidgets.GlassSegBar` 前缘弹簧（`k=560, c=25`）与后缘弹簧（`k=360, c=19`）非对称追踪，先走的边缘把胶囊拉长、后走的边缘回弹收缩，再叠加随速度变化的横向拉伸（最大 +48%）与纵向微缩补偿（-16%）；底部四菜单透镜同步加入 `ValueAnimator` + `sin(πt)` 包络的拉伸形变。
- **玻璃球数值滑块**：iOS / macOS `GlassRangeSlider`、Android `GlassWidgets.styleSeekBar`（玻璃轨道 + `ClipDrawable` 进度层 + 高光大玻璃球拇指），统一替换原生细线 Slider。
- **底部四菜单玻璃栏**：三端底栏选中项均为液态玻璃水滴透镜，macOS 底部四菜单外壳 `MacRootShell.swift` 让四个页面同层保活切换不丢任务状态。

### 3.6 「解锁 Pro」趣味彩蛋（Android / iOS / macOS）
- 位置：「设置」页的 **ZHYRS Pro** 卡片 → 点击 **解锁 Pro**（macOS 在设置页点击后打开彩蛋弹窗）。
- 流程：一本正经的 ¥648 报价（划掉变 ¥0）→ 假收银台动画（余额 ¥0 → 刷老板的脸 → 老板开会中）→ 揭晓「😜 哈哈，骗你的！」并**自动解锁 Pro**，永久记住；解锁后也可「重播彩蛋」给朋友看。
- 解锁后软件内品牌标题实时变为 **ZHYRsPro**（macOS 连窗口标题也一并变为 `ZHYRsPro`），状态持久化保存；全程不收取任何费用，软件所有功能本就免费开放。

### 4. 外部模型导入（≤ 2GB）与记忆恢复
- **iOS / macOS**：支持 CoreML 模型（`.mlpackage` / `.mlmodelc` / `.mlmodel` / 含模型文件的 `.zip`），自动识别输入输出张量名、瓦片尺寸与放大倍率；模型文件保存在本机，不打进安装包。
- **Android**：支持 NCNN 模型包（zip 内含同名 `.param` 与 `.bin`），导入时自动试跑一块小瓦片验证算子兼容性并探测倍率。
- **防闪退加固与记忆恢复**：
  - iOS 内置 Objective-C `NSException` 拦截桥包裹 CoreML 与编码器调用、逐帧自动释放池、小图采样预览、HEVC 自动回退编码、稳定 CPU 兜底开关（保留用户选择的推理模式）；仅当进程被极端内存压力回收时，下次启动恢复素材与最近进度快照并提示手动继续，绝不自动从 0 重跑，也不残留上一进程遗留的假进度灵动岛卡片。
  - Android JNI C++ 异常全拦截、开启 `largeHeap`、异常哨兵自动恢复；运行中禁用自动熄屏并申请后台任务。
  - 三端均持久化上次素材与参数：退出或任务中断后重进 App 自动恢复素材和设置，无需重新选文件。

---

## 📂 仓库目录结构

```text
ZHYRS/
├── ios/                      # iOS 原生 SwiftUI App（CoreML + Liquid Glass + 灵动岛）
│   ├── Sources/              # 主程序、四菜单 UI、GlassControls（玻璃透镜与滑块）、超分/补帧/图片超分引擎、ProPrankViews（Pro彩蛋）
│   ├── ActivityExtension/    # 灵动岛/锁屏实时活动小组件扩展 (.appex)
│   └── build_ios.sh          # 一键编译模拟器版或真机未签名 IPA（自动编译内嵌扩展与 ObjC 守卫）
├── android/                  # Android 原生 App（Java + JNI NCNN C++）
│   ├── app/java/com/videosr/app/  # 四菜单同构 UI、GlassWidgets（玻璃透镜/滑块）、超分/补帧/图片超分管线、NCNN 自定义模型库
│   ├── app/jni/              # C++ 超分推理与 JNI（带异常防护）
│   ├── build_apk.sh          # 一键 aapt2 / clang / javac / d8 / apksigner 打包签名 APK
│   └── prepare_x4plus_model.py
├── macos/                    # macOS SwiftUI App（内置 Python CoreML 子进程，界面液态玻璃）
│   ├── Sources/              # VideoSRApp（视频超分）、MacRootShell（四菜单玻璃底栏）、MacTasksViews（补帧/图片超分/设置/彩蛋）、MacGlassControls（玻璃控件与通用子进程运行器）
│   ├── Resources/engine/     # sr_worker.py 推理工作进程（--mode video / image / interp 三模式合一）
│   └── build_app.sh          # 打包独立 Python 运行时、CoreML 模型与便携 ffmpeg，显示名 ZHYRsPro
├── tools/                    # PyTorch / RealESRGAN → CoreML / NCNN 模型转换脚本
├── screenshots/              # 各端界面截图
└── README.md
```

---

## 🛠 从源码构建

### iOS
需要 macOS + Xcode（含 iOS SDK），脚本直接调用 `xcrun swiftc` 编译（无 Xcode 工程文件依赖）：

```bash
cd ios
# 1. 模拟器版（编译主 App + 灵动岛扩展 + ObjC 异常守卫，安装并启动到 iPhone 17 模拟器）
./build_ios.sh

# 2. 真机未签名 IPA（输出 dist/VideoSR-unsigned.ipa，用 Sideloadly / AltStore 自签安装）
./build_ios.sh --device
```

> 模型权重需放入上级 `VideoSR/models_hd/` 目录，或用 `tools/convert_models.py` 生成。自签安装时请保持 Sideloadly 默认勾选项让它自动签署内嵌的灵动岛扩展。

### Android
需要 JDK 17、Android SDK（platforms;android-36、build-tools 36）、NDK r28c。脚本内默认路径可通过环境变量或修改脚本开头变量调整：

```bash
# 准备 x4plus 大模型（可选内置第 4 模型，需要先 pip install realesrgan-ncnn-py）
python3 android/prepare_x4plus_model.py

# 构建签名 APK（keystore 默认使用仓库根目录 keystore 配置或本地生成 videosr.keystore）
cd android
./build_apk.sh
# 输出 build/VideoSR.apk
```

Android 外部模型 zip 准备脚本说明：只要 zip 里放一对同名 `xxx.param` 与 `xxx.bin`（NCNN 格式）即可通过「管理 → 导入外部模型」导入。

### macOS
```bash
cd macos
./build_app.sh
# 自动打包内置 Python 3.12 + coremltools 运行时，并安装到 /Applications/ZHYRS.app
```

### 模型格式转换（tools）
`tools/convert_models.py` 与 `tools/convert_custom_model.py` 用于把 PyTorch `.pth` 模型转换为 CoreML `.mlpackage`（支持多尺寸瓦片）或 NCNN `.param/.bin`（可用 pnnx）。内置打包模型有 `realesr-general-x4v3`（256 瓦片）等。注意转换参数尺寸与客户端推理 tile 保持一致，模型权重未包含在 Git 仓库中（避免仓库体积过大，遵循 GitHub 单文件限制）。

---

## 运行环境与技术栈
- **iOS**：SwiftUI、Liquid Glass（iOS 26+ 原生，低版本自动降级毛玻璃）、CoreML（FP16）、Vision 光流、ActivityKit / WidgetKit 实时活动、AVFoundation H.264 / HEVC 硬件编解码、Objective-C 异常桥接。
- **Android**：纯 Java View（无重型第三方框架依赖）、自定义 `GlassDrawable` 拟态玻璃（无实时模糊高性能实现）、NCNN C++（CPU / Vulkan GPU）、MediaCodec + OpenGL EGL 编码、MediaMuxer、MediaStore。
- **macOS**：SwiftUI + 内嵌 Python 3.12 `coremltools` 子进程（`_MLModelProxy` 支持 `.mlmodelc`），VideoToolbox 硬件编码。

## License
本项目基于仓库根目录 `LICENSE` 文件开源。
