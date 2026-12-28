#!/bin/bash
# 构建 iOS 版 VideoSR（CoreML 神经网络引擎版）
# 用法：
#   ./build_ios.sh                构建模拟器版并安装到 iPhone 17 模拟器
#   ./build_ios.sh --device       构建真机 arm64 版并打包未签名 ipa（可用 Sideloadly / AltStore 自签安装）
set -e
ROOT="$(cd "$(dirname "$0")" && pwd)"
MODE="sim"
for a in "$@"; do
  [[ "$a" == "--device" ]] && MODE="device"
done

BUILD="$ROOT/build"
APP="$BUILD/VideoSR.app"
# 兼容 Mobile/ios/VideoSRiOS 与 GitHub 仓库 ios/ 两种目录层级，也可由外部环境变量覆盖
if [[ -z "${MODELS_SRC:-}" ]]; then
  for cand in "$ROOT/../../VideoSR/models_hd" "$ROOT/../../../VideoSR/models_hd" "$ROOT/../models_hd"; do
    if [[ -d "$cand/realesr-general-x4v3_256.mlpackage" ]]; then
      MODELS_SRC="$cand"
      break
    fi
  done
fi
if [[ -z "${MODELS_SRC:-}" ]]; then
  echo "未找到 models_hd 目录，请设置 MODELS_SRC=/path/to/models_hd"; exit 1
fi
PLUGDIR="$(xcode-select -p)/Platforms/iPhoneOS.platform/Developer/usr/lib/swift/host/plugins"
if [[ ! -f "$PLUGDIR/libSwiftUIMacros.dylib" ]]; then
  PLUGDIR="/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/usr/lib/swift/host/plugins"
fi
ICONS="$ROOT/Resources"

if [[ "$MODE" == "device" ]]; then
  SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
  TARGET="arm64-apple-ios17.0"
  PLATFORM_NAME="iPhoneOS"
  PLATFORM_DIR="iphoneos"
else
  SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
  TARGET="arm64-apple-ios17.0-simulator"
  PLATFORM_NAME="iPhoneSimulator"
  PLATFORM_DIR="iphonesimulator"
fi

echo "==> 清理旧产物 ($MODE)"
rm -rf "$BUILD"
mkdir -p "$APP"

echo "==> 编译 CoreML 模型 (.mlpackage -> .mlmodelc)"
for m in realesr-general-x4v3_256 RealESRGAN_x2plus_256 RealESRGAN_x4plus_256 drct_l_webphoto_128 swinir_m_rw_256 RealESRGAN_x4plus_anime_6B_256; do
  if [ -d "$MODELS_SRC/$m.mlpackage" ]; then
    xcrun coremlcompiler compile "$MODELS_SRC/$m.mlpackage" "$APP" --platform iOS --deployment-target 17.0 >/dev/null
  else
    echo "缺少模型: $MODELS_SRC/$m.mlpackage"; exit 1
  fi
done
ls -d "$APP"/*.mlmodelc

echo "==> 拷贝应用图标"
cp "$ICONS"/AppIcon*.png "$APP/"

echo "==> 写入 Info.plist"
cat > "$APP/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
    <key>CFBundleDisplayName</key><string>ZHYRsPro</string>
    <key>CFBundleExecutable</key><string>VideoSRiOS</string>
    <key>CFBundleIdentifier</key><string>com.videosr.ios</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>ZHYRsPro</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.3.11</string>
    <key>CFBundleVersion</key><string>24</string>
    <key>LSRequiresIPhoneOS</key><true/>
    <key>MinimumOSVersion</key><string>17.0</string>
    <key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
    <key>UILaunchScreen</key><dict/>
    <key>UISupportedInterfaceOrientations</key>
    <array><string>UIInterfaceOrientationPortrait</string></array>
    <key>UIFileSharingEnabled</key><true/>
    <key>LSSupportsOpeningDocumentsInPlace</key><true/>
    <key>NSSupportsLiveActivities</key><true/>
    <key>NSSupportsLiveActivitiesFrequentUpdates</key><true/>
    <key>CFBundleURLTypes</key>
    <array><dict><key>CFBundleURLName</key><string>com.videosr.ios.task</string><key>CFBundleURLSchemes</key><array><string>zhyrs</string></array></dict></array>
    <key>UIBackgroundModes</key><array><string>processing</string></array>
    <key>BGTaskSchedulerPermittedIdentifiers</key>
    <array><string>com.videosr.ios.continued.*</string></array>
    <key>NSPhotoLibraryUsageDescription</key><string>需要访问相册以选择要超分的视频</string>
    <key>NSPhotoLibraryAddUsageDescription</key><string>需要保存超分完成的视频到相册</string>
    <key>UIApplicationSceneManifest</key>
    <dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict>
    <key>CFBundleSupportedPlatforms</key><array><string>$PLATFORM_NAME</string></array>
    <key>DTPlatformName</key><string>$PLATFORM_DIR</string>
    <key>CFBundleIcons</key>
    <dict>
        <key>CFBundlePrimaryIcon</key>
        <dict>
            <key>CFBundleIconFiles</key>
            <array><string>AppIcon60x60</string></array>
            <key>CFBundleIconName</key><string>AppIcon</string>
        </dict>
    </dict>
    <key>CFBundleIcons~ipad</key>
    <dict>
        <key>CFBundlePrimaryIcon</key>
        <dict>
            <key>CFBundleIconFiles</key>
            <array><string>AppIcon60x60</string><string>AppIcon76x76</string><string>AppIcon83.5x83.5</string></array>
            <key>CFBundleIconName</key><string>AppIcon</string>
        </dict>
    </dict>
</dict>
</plist>
PLIST

echo "==> 编译 Objective-C 异常守卫桥"
xcrun --sdk "$PLATFORM_DIR" clang -O -fobjc-arc -target "$TARGET" -isysroot "$SDK" \
  -c "$ROOT/Sources/ObjCGuard.m" -o "$BUILD/ObjCGuard.o"

echo "==> 编译 Swift 源码 ($TARGET)"
xcrun --sdk "$PLATFORM_DIR" swiftc -O -swift-version 5 -parse-as-library \
  -import-objc-header "$ROOT/Sources/BridgingHeader.h" \
  -target "$TARGET" \
  -sdk "$SDK" \
  -Xfrontend -load-plugin-library -Xfrontend "$PLUGDIR/libSwiftUIMacros.dylib" \
  -Xfrontend -load-plugin-library -Xfrontend "$PLUGDIR/libObservationMacros.dylib" \
  -framework SwiftUI -framework UIKit -framework Foundation -framework AVFoundation \
  -framework CoreMedia -framework CoreVideo -framework CoreGraphics -framework CoreML -framework Accelerate -framework AVKit \
  -framework PhotosUI -framework Photos -framework UniformTypeIdentifiers -framework ActivityKit -framework BackgroundTasks \
  "$ROOT"/Sources/*.swift "$BUILD/ObjCGuard.o" \
  -o "$APP/VideoSRiOS"

echo "==> 编译灵动岛实时活动扩展 (.appex)"
EXT_DIR="$APP/PlugIns/ZHYRSActivityExtension.appex"
mkdir -p "$EXT_DIR"
xcrun --sdk "$PLATFORM_DIR" swiftc -O -parse-as-library -swift-version 5 \
  -target "$TARGET" -sdk "$SDK" \
  -Xfrontend -load-plugin-library -Xfrontend "$PLUGDIR/libSwiftUIMacros.dylib" \
  -Xfrontend -load-plugin-library -Xfrontend "$PLUGDIR/libObservationMacros.dylib" \
  -Xlinker -application_extension -Xlinker -e -Xlinker _NSExtensionMain \
  -framework SwiftUI -framework WidgetKit -framework ActivityKit -framework Foundation \
  "$ROOT/Sources/ZHYRSActivityAttributes.swift" \
  "$ROOT/ActivityExtension/ZHYRSActivityWidget.swift" \
  -o "$EXT_DIR/ZHYRSActivityExtension"

cat > "$EXT_DIR/Info.plist" <<EXPLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
    <key>CFBundleDisplayName</key><string>ZHYRS 实时活动</string>
    <key>CFBundleExecutable</key><string>ZHYRSActivityExtension</string>
    <key>CFBundleIdentifier</key><string>com.videosr.ios.activity</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>ZHYRSActivityExtension</string>
    <key>CFBundlePackageType</key><string>XPC!</string>
    <key>CFBundleShortVersionString</key><string>1.3.11</string>
    <key>CFBundleVersion</key><string>24</string>
    <key>MinimumOSVersion</key><string>17.0</string>
    <key>CFBundleSupportedPlatforms</key><array><string>$PLATFORM_NAME</string></array>
    <key>DTPlatformName</key><string>$PLATFORM_DIR</string>
    <key>NSExtension</key>
    <dict>
        <key>NSExtensionPointIdentifier</key><string>com.apple.widgetkit-extension</string>
    </dict>
</dict>
</plist>
EXPLIST

if [[ "$MODE" == "device" ]]; then
  echo "==> 打包未签名 ipa（需用 Sideloadly / AltStore / Xcode 以你的 Apple ID 自签安装）"
  mkdir -p "$BUILD/Payload"
  cp -R "$APP" "$BUILD/Payload/"
  mkdir -p "$ROOT/dist"
  rm -f "$ROOT/dist/VideoSR-unsigned.ipa"
  (cd "$BUILD" && zip -qr "$ROOT/dist/VideoSR-unsigned.ipa" Payload)
  du -sh "$ROOT/dist/VideoSR-unsigned.ipa"
  echo "构建完成：$ROOT/dist/VideoSR-unsigned.ipa"
else
  echo "==> 本地签名并安装到模拟器"
  codesign --force --sign - "$EXT_DIR" >/dev/null 2>&1 || true
  codesign --force --sign - "$APP" >/dev/null 2>&1 || true
  du -sh "$APP"
  DEVICE="iPhone 17"
  xcrun simctl boot "$DEVICE" 2>/dev/null || true
  xcrun simctl install "$DEVICE" "$APP"
  xcrun simctl launch "$DEVICE" com.videosr.ios
  echo "构建完成并已启动：$APP"
fi
