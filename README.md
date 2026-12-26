# VideoSR · 本地 AI 视频超分辨率（macOS / iOS / Android）

把视频拖进去，用 **完全运行在本地的 AI 小模型** 做超分辨率放大：有实时进度条、能**边跑边看 AI 处理前后的画面对比**和**实时推理日志**，全程不联网、不上传云端。三端同源：macOS 原生 SwiftUI App、iOS 原生 App（CoreML）、Android 原生 App（NCNN Vulkan）。

> 所有模型权重都远小于 500 MB，推理跑在 Apple 神经网络引擎（ANE）或手机 GPU 上。

![macOS](screenshots/macos.jpg)

| iOS | Android |
| --- | --- |
| ![iOS](screenshots/ios-done.jpg) | ![Android](screenshots/android-done.jpg) |

## ✨ 特性

- **拖拽即用**：macOS 支持把视频拖进窗口 / 拖到 App 图标 / 右键「打开方式」；iOS 支持相册与文件选择；Android 支持从相册选或从其他 App 直接「分享」视频过来。
- **实时进度**：进度条、百分比、已处理帧数 / 总帧数、实时帧率、单帧耗时、预计剩余时间、输出分辨率。
- **实时看 AI 在干什么**：
  - 整帧对比：左边原始帧、右边 AI 实时超分帧；
  - 1:1 细节对比：裁切局部、原图最近邻放大 vs AI 超分重建，一眼看出 AI 补出来的细节；
  - 实时日志：模型加载、解码 / 推理 / 硬件编码管道、每 N 帧的处理统计。
- **先试跑再跑全片**：默认只跑前 3 秒（可选 5s / 10s / 完整视频），方便快速确认倍率和模型效果。
- **保留原音轨**：音频不重新编码，直接无损封装进成品。
- **本地小模型 + 硬件加速**：
  - macOS / iOS：PyTorch → **CoreML**（FP16，256×256 瓦片，Apple 神经网络引擎 ANE / GPU）；
  - Android：**NCNN Vulkan**（真机 GPU；模拟器自动回退 CPU 多线程）。
- **成品自动落盘**：macOS 自动复制到桌面；iOS 保存到 App 文档目录并可一键存入相册 / 分享；Android 保存到相册 `Movies/VideoSR`。

## 🧠 模型（全部 < 500 MB）

| 模型 | 倍率 | 权重 | 推理后端 | 特点 |
| --- | --- | --- | --- | --- |
| **RealESR-general-x4v3**（默认推荐） | 4× | 4.9 MB | CoreML ANE / NCNN Vulkan | 专为真实世界画面降噪锐化训练，速度最快、综合性价比最高 |
| **RealESRGAN_x2plus** | 2× | 67 MB | CoreML ANE | 官方完整 23 层 RRDB 残差网络（PixelUnshuffle 12 通道输入），细节自然、速度均衡 |
| **RealESRGAN_x4plus** | 4× | 67 MB | CoreML ANE | 官方完整版 4× 模型，细节最强，耗时最长 |
| realesr-animevideov3 (x2/x3/x4) | 2/3/4× | 1.2 MB | NCNN Vulkan（Android） | 超轻量视频模型，极速 |
| realesrgan-x4plus-anime | 4× | 8.9 MB | NCNN Vulkan（Android） | 动漫 / 插画风格专用 |

> 为什么不用更大的扩散超分模型？500 MB 预算内，Real-ESRGAN 系列的完整 RRDB 网络已经是画质上限；更大的扩散类视频超分模型通常 2 GB 起步，且需要高端独显，不适合本地实时处理。

实测速度（Apple M5，CoreML ANE，640×360 输入）：`general-x4v3` 约 6 帧/秒，`x2plus` 约 4 帧/秒，`x4plus` 约 1 帧/秒；Android 真机走 Vulkan GPU 通常可达数帧每秒（模拟器 CPU 约 2~3 帧/秒）。

## 📦 直接使用（构建产物）

| 平台 | 产物 | 说明 |
| --- | --- | --- |
| macOS 14+ | `VideoSR.app`（已安装到 `/Applications/VideoSR.app`，桌面有快捷方式） | 双击即用，自带 Python 3.12 运行时与 CoreML 模型，无需安装任何依赖 |
| Android 8.0+ | `VideoSR.apk`（约 25 MB，arm64-v8a / armeabi-v7a，自签名） | `adb install VideoSR.apk` 或传到手机点击安装 |
| iOS 17+ | `VideoSR.app`（模拟器版，已在 iPhone 17 模拟器实测通过）；`VideoSR-unsigned.ipa`（真机 arm64 未签名包） | 模拟器版可直接 `xcrun simctl install`；真机 ipa 需用 **Sideloadly / AltStore / Xcode** 以你自己的 Apple ID 免费自签后安装（苹果限制：任何 iOS 应用上真机都必须用开发者证书签名） |

### macOS 使用

1. 打开 `VideoSR.app`，把视频拖进虚线框（或点「选择视频文件」）。
2. 选模型（默认「通用高画质增强 · 4 倍」）和试跑时长（默认前 3 秒）。
3. 点「开始 AI 超分」：进度条、实时帧率、剩余时间、左右画面实时对比、1:1 细节对比、AI 实时日志都会同步刷新。
4. 完成后自动复制到桌面：`<原文件名>_AI超分_<倍数>.mp4`，可一键「在访达中显示」或「播放视频」。

### Android 使用

1. 安装 `VideoSR.apk`。
2. 点「点击添加素材」选择视频（或从相册 / 文件管理器把视频「分享」到 VideoSR）。
3. 选择模型（默认「通用高画质增强 · 4 倍」）和试跑范围，点「开始 AI 超分」。
4. 完成后自动保存到相册 `Movies/VideoSR/`，App 内可直接播放成品。

### iOS 使用

- **模拟器**：用 Xcode 打开模拟器后 `xcrun simctl install booted VideoSR.app && xcrun simctl launch booted com.videosr.ios`。
- **真机**：
  1. 安装 [Sideloadly](https://sideloadly.io/)（或 AltStore / 爱思助手），把 `VideoSR-unsigned.ipa` 拖进去；
  2. 输入你的 Apple ID，工具会用免费开发者证书自动签名并安装到连接的 iPhone（免费证书有效期 7 天，到期重签即可）；
  3. 首次运行需在「设置 → 通用 → VPN与设备管理」里信任该开发者证书。
- App 内：从相册或文件选择视频 → 选模型 / 试跑时长 → 开始 → 实时看对比和日志 → 完成后可「保存到相册」或「分享/导出」。

## 🗂 目录结构

```
.
├── macos/                       # macOS 原生 App（SwiftUI + CoreML 引擎）
│   ├── Sources/VideoSRApp.swift # 界面、ViewModel、进程与事件处理
│   ├── Resources/engine/sr_worker.py  # Python 推理引擎（CoreML 瓦片拼贴 + ffmpeg 管道）
│   └── build_app.sh             # 一键打包为独立 .app
├── ios/                         # iOS 原生 App（SwiftUI + CoreML + AVFoundation）
│   ├── Sources/
│   │   ├── VideoSRApp.swift     # 界面与 ViewModel
│   │   ├── VideoEngine.swift    # AVAssetReader → CoreML → AVAssetWriter（音频透传）
│   │   └── SRTiler.swift        # CoreML 瓦片超分与羽化拼贴
│   ├── Resources/               # 应用图标
│   └── build_ios.sh             # 模拟器 / 真机未签名 ipa 构建脚本
├── android/                     # Android 原生 App（Java + JNI + NCNN Vulkan）
│   ├── app/java/...             # 界面、MediaCodec 编解码管线、OpenGL 编码输入、JNI 封装
│   ├── app/jni/sr_jni.cpp       # NCNN 推理桥接
│   └── build_apk.sh             # 命令行构建 + 签名 APK（无需 Gradle）
├── tools/convert_models.py      # 权重下载与 CoreML / NCNN 模型转换脚本
└── screenshots/                 # 界面截图
```

## 🔧 从源码构建

### 通用准备

```bash
# 1) 下载并转换模型（需要 Python 3.10+，建议 torch==2.7.1 + coremltools + pillow）
pip install torch==2.7.1 coremltools pillow numpy
# 可选：Android 模型转换需要 pnnx（https://github.com/pnnx/pnnx/releases ，版本与 ncnn 对齐）
python tools/convert_models.py --workdir ./models_hd \
    --out-coreml ./macos/models_hd --out-android ./android/app/assets/models
```

Android 端还需要 4 个轻量 NCNN 模型：从 pip 包 `realesrgan-ncnn-py` 的 `models/` 目录把
`realesr-animevideov3-x2/x3/x4`、`realesrgan-x4plus-anime` 的 `.param` / `.bin` 复制到 `android/app/assets/models/`。

### macOS

```bash
cd macos
# 纯 CoreML 运行依赖（不含 PyTorch）
uv venv /tmp/sr_coreml_env && VIRTUAL_ENV=/tmp/sr_coreml_env uv pip install coremltools pillow
./build_app.sh     # 生成 build/VideoSR.app 并安装到 /Applications/VideoSR.app
```

需要 Xcode Command Line Tools（`swiftc`）、`uv` 管理的 Python 3.12 运行时、以及 `ffmpeg`（默认取 `/Users/zhy/.local/bin/ffmpeg` 或 PATH，可用环境变量 `VIDEOSR_FFMPEG` 覆盖）。

### Android

```bash
cd android
# 下载 NCNN Android Vulkan 预编译库到 ncnn_pkg/
curl -L -o ncnn.zip https://github.com/Tencent/ncnn/releases/download/20261020/ncnn-20261020-android-vulkan-shared.zip
unzip -q ncnn.zip -d ncnn_pkg
./build_apk.sh     # 产物：build/VideoSR.apk
```

依赖：Android SDK（build-tools、platform 34+）、NDK（含 clang++ 与 `libc++_shared.so`）、JDK 17+。脚本默认自动探测本机 SDK 路径，也可用 `ANDROID_SDK` / `ANDROID_NDK` / `JAVA_HOME` 覆盖。

### iOS

```bash
cd ios
./build_ios.sh            # 构建模拟器版并安装启动到 iPhone 17 模拟器
./build_ios.sh --device   # 构建真机 arm64 版，输出 dist/VideoSR-unsigned.ipa
```

依赖：Xcode 15+（iOS 17 SDK）。`build_ios.sh` 会用 `coremlcompiler` 把 `mlpackage` 编译进 App 包。

## ⚙️ 技术原理

1. **瓦片超分 + 羽化拼贴**：任意分辨率帧切成 256×256 瓦片（步长 224，重叠 32 像素），逐块送入 CoreML / NCNN 推理，再用余弦 / 线性羽化权重加权累加拼回整帧，消除块间接缝。输出分辨率超限时给出明确提示。
2. **CoreML ANE 加速**：把 PyTorch 网络（SRVGG / RRDBNet / PixelUnshuffle 版 RRDBNet2x）导出为 FP16 CoreML mlprogram，部署目标 iOS 16+，直接跑在 Apple 神经网络引擎上；同一份模型在 macOS 与 iOS 复用，App 里无需打包 PyTorch。
3. **视频管线**：
   - macOS：`ffmpeg` 解码 RGB 原始帧 → Python 推理 → 管道送入 `h264_videotoolbox` 硬件编码，原音轨直接 AAC 封装；
   - iOS：`AVAssetReader`（BGRA）→ Swift 推理 → `AVAssetWriter` H.264 硬件编码，音轨透传；
   - Android：`MediaExtractor` + `MediaCodec` 硬解 → JNI 调 NCNN（Vulkan GPU）→ OpenGL 离屏 Surface 送入 `MediaCodec` 硬编 → `MediaMuxer` 写入 H.264 + 原音轨。
4. **实时可视化**：推理循环每 N 帧生成原图 / 超分缩略图与中心区域 1:1 细节裁剪，通过回调 / JSON 事件实时刷新界面。

## ❓ 常见问题

- **为什么 iOS 真机要自己签名？** 苹果要求所有安装到真机的 App 必须由开发者证书签名，免费 Apple ID 通过 Sideloadly / AltStore / Xcode 即可自签（有效期 7 天，可续签）。
- **Android 模拟器很慢？** 模拟器没有真实 GPU，会自动回退 CPU 多线程；真机会启用 Vulkan GPU。
- **长视频跑很久？** 建议先用「前 3 秒」试跑确认模型与倍率；4× 输出的像素量是原来的 16 倍，计算量最大，2× 或 3× 更适合长视频。
- **输出太大 / 内存不足？** iOS 端限制输出不超过约 3600 万像素，超过请改用 2× 模型或先裁剪视频。

## 📄 License

本项目代码基于 [MIT License](LICENSE) 开源。

模型权重与部分算法来自 [Real-ESRGAN](https://github.com/xinntao/Real-ESRGAN)（BSD-3-Clause）、[NCNN](https://github.com/Tencent/ncnn)（BSD-3-Clause）与 [coremltools](https://github.com/apple/coremltools)（BSD-3-Clause），版权归各自作者所有，使用时请遵守对应许可证。

### iOS 外部模型与 Liquid Glass（2GB 预算支持）
- iOS 端支持导入 **2GB 以内**的外部 CoreML 超分模型：`.mlmodelc` / `.mlpackage` / `.zip`（支持从「文件」App 选择或通过链接下载导入，也可直接放入「文件 › VideoSR › CustomModels」自动识别）。
- 自动识别模型输入瓦片尺寸（不限于 256，支持 128/512 等）与放大倍率，支持 FP32 / FP16 输入输出及非连续内存步长；内置严格的 2GB 体积上限、路径穿越与 ZIP 炸弹防护、可用内存检查。
- 大模型与自定义模型在真机优先使用 Metal GPU 推理（`.cpuAndGPU`），避免部分 Transformer 网络在 ANE 上编译失败或 FP16 CPU 溢出，加载失败自动回退。
- 内置新增 DRCT-L 写实精修大模型（27.6M 参数，128×128 瓦片，FP16）。
- 使用 `tools/convert_custom_model.py` 可基于 `spandrel` 将社区 `.pth` / `.safetensors` 模型一键转为可导入的 CoreML 格式。
