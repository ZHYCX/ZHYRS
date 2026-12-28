#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
BUILD="$ROOT/build"
APP="$BUILD/VideoSR.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RES="$CONTENTS/Resources"

echo "==> 清理旧构建"
rm -rf "$BUILD"
mkdir -p "$MACOS" "$RES/engine/models"

echo "==> 编译 SwiftUI 主程序"
PLUGDIR="$(xcode-select -p)/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins"
swiftc -O -parse-as-library -swift-version 5 \
  -Xfrontend -load-plugin-library -Xfrontend "$PLUGDIR/libSwiftUIMacros.dylib" \
  -Xfrontend -load-plugin-library -Xfrontend "$PLUGDIR/libObservationMacros.dylib" \
  -target arm64-apple-macosx14.0 \
  -sdk "$(xcrun --show-sdk-path)" \
  -framework CoreML -framework Foundation -framework AVKit -framework AVFoundation \
  "$ROOT/Sources/"*.swift \
  -o "$MACOS/VideoSR"

echo "==> 写入 Info.plist"
cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>VideoSR</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>local.videosr.ai</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>ZHYRsPro</string>
    <key>CFBundleDisplayName</key>
    <string>ZHYRsPro</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.3.11</string>
    <key>CFBundleVersion</key>
    <string>18</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>视频文件</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>mp4</string>
                <string>mov</string>
                <string>mkv</string>
                <string>avi</string>
                <string>m4v</string>
                <string>webm</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>图片文件</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>png</string>
                <string>jpg</string>
                <string>jpeg</string>
                <string>heic</string>
                <string>heif</string>
                <string>webp</string>
                <string>tif</string>
                <string>tiff</string>
                <string>bmp</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

echo "==> 打包独立 Python 3.12 运行时"
PY_BASE="/Users/zhy/.local/share/uv/python/cpython-3.12.12-macos-aarch64-none"
cp -R "$PY_BASE" "$RES/runtime"
SITE="$RES/runtime/lib/python3.12/site-packages"
rm -rf "$SITE/pip" "$SITE/setuptools" "$SITE/pkg_resources" 2>/dev/null || true
rm -rf "$RES/runtime/lib/python3.12/test" "$RES/runtime/include" "$RES/runtime/share" 2>/dev/null || true

# 纯 CoreML 运行时依赖（无 PyTorch、无 NCNN）
if [ -n "${COREML_VENV_DIR:-}" ]; then
  COREML_VENV="$COREML_VENV_DIR"
elif [ -d "/tmp/sr_coreml_env/lib/python3.12/site-packages/coremltools" ]; then
  COREML_VENV="/tmp/sr_coreml_env/lib/python3.12/site-packages"
else
  COREML_VENV="/Users/zhy/Doubao/chats/2026-12-27/new-chat/pydeps/site-packages"
fi
cp -R "$COREML_VENV/"* "$SITE/"
find "$SITE" -name "__pycache__" -type d -exec rm -rf {} + 2>/dev/null || true
rm -rf "$SITE/coremltools/test" "$SITE/coremltools/testing" 2>/dev/null || true

# CoreML 模型包（自动探测模型目录，支持环境变量 MODELS_HD_DIR 覆盖）
MODELS_HD="${MODELS_HD_DIR:-}"
if [ -z "$MODELS_HD" ]; then
  for cand in "$ROOT/models_hd" "$ROOT/../../VideoSR/models_hd" "$ROOT/../models_hd"; do
    if [ -d "$cand/realesr-general-x4v3_256.mlpackage" ]; then MODELS_HD="$cand"; break; fi
  done
fi
if [ -z "$MODELS_HD" ] || [ ! -d "$MODELS_HD" ]; then
  echo "未找到 models_hd 模型目录，请设置 MODELS_HD_DIR" >&2
  exit 1
fi
mkdir -p "$RES/engine/models_coreml"
rm -rf "$RES/engine/models" 2>/dev/null || true
cp -R "$MODELS_HD/realesr-general-x4v3_256.mlpackage" "$RES/engine/models_coreml/"
cp -R "$MODELS_HD/RealESRGAN_x2plus_256.mlpackage" "$RES/engine/models_coreml/"
cp -R "$MODELS_HD/RealESRGAN_x4plus_256.mlpackage" "$RES/engine/models_coreml/"
cp -R "$MODELS_HD/drct_l_webphoto_128.mlpackage" "$RES/engine/models_coreml/"
cp -R "$MODELS_HD/swinir_m_rw_256.mlpackage" "$RES/engine/models_coreml/"
if [ -d "$MODELS_HD/RealESRGAN_x4plus_anime_6B_256.mlpackage" ]; then
  cp -R "$MODELS_HD/RealESRGAN_x4plus_anime_6B_256.mlpackage" "$RES/engine/models_coreml/"
fi

cp "$ROOT/Resources/engine/sr_worker.py" "$RES/engine/sr_worker.py"

# 确认 python3 可执行文件存在
if [ ! -f "$RES/runtime/bin/python3" ]; then
  cp "$RES/runtime/bin/python3.12" "$RES/runtime/bin/python3"
fi

echo "==> 生成应用图标"
if [ -f "$ROOT/Resources/AppIcon.icns" ]; then
  cp "$ROOT/Resources/AppIcon.icns" "$RES/AppIcon.icns"
else
ICONSET="$BUILD/AppIcon.iconset"
mkdir -p "$ICONSET"
./.venv/bin/python - "$ICONSET" <<'PY'
import sys, math
from PIL import Image, ImageDraw

out = sys.argv[1]
S = 1024
img = Image.new("RGBA", (S, S), (0, 0, 0, 0))
draw = ImageDraw.Draw(img)

# 圆角渐变背景
grad = Image.new("RGBA", (S, S))
gd = ImageDraw.Draw(grad)
for y in range(S):
    t = y / S
    r = int(79 + (139 - 79) * t)
    g = int(70 + (92 - 70) * t)
    b = int(229 + (246 - 229) * t)
    gd.line([(0, y), (S, y)], fill=(r, g, b, 255))

mask = Image.new("L", (S, S), 0)
md = ImageDraw.Draw(mask)
md.rounded_rectangle([90, 90, S-90, S-90], radius=190, fill=255)
img.paste(grad, (0, 0), mask)
draw = ImageDraw.Draw(img)

# 播放按钮圆角框
draw.rounded_rectangle([230, 290, 794, 734], radius=90, outline=(255, 255, 255, 235), width=28)
# 播放三角形
draw.polygon([(445, 405), (445, 620), (615, 512)], fill=(255, 255, 255, 245))
# 星光点缀
def star(cx, cy, r, color):
    pts = []
    for i in range(8):
        ang = i * math.pi / 4
        rr = r if i % 2 == 0 else r * 0.32
        pts.append((cx + math.cos(ang) * rr, cy + math.sin(ang) * rr))
    draw.polygon(pts, fill=color)

star(790, 250, 85, (255, 238, 150, 255))
star(225, 765, 52, (255, 255, 255, 235))
img.save(f"{out}/icon_512x512@2x.png")

for size in [16, 32, 128, 256, 512]:
    im = img.resize((size, size), Image.Resampling.LANCZOS)
    im.save(f"{out}/icon_{size}x{size}.png")
    im2 = img.resize((size*2, size*2), Image.Resampling.LANCZOS)
    im2.save(f"{out}/icon_{size}x{size}@2x.png")
PY
iconutil -c icns "$ICONSET" -o "$RES/AppIcon.icns"
fi

echo "==> 内置便携 ffmpeg（脱离用户目录硬编码路径）"
FF_SRC="${FFMPEG_BIN:-/Users/zhy/.local/bin/ffmpeg}"
if [ ! -f "$FF_SRC" ]; then FF_SRC="/opt/homebrew/bin/ffmpeg"; fi
if [ -f "$FF_SRC" ]; then
  cp "$FF_SRC" "$RES/engine/ffmpeg"
  chmod 755 "$RES/engine/ffmpeg"
else
  echo "警告：未找到便携 ffmpeg 源文件" >&2
fi

echo "==> 清理扩展属性并做 ad-hoc 签名"
xattr -cr "$APP" 2>/dev/null || true
if [ -f "$RES/engine/ffmpeg" ]; then
  codesign --force --sign - "$RES/engine/ffmpeg"
fi
codesign --force --deep --sign - "$APP"

echo "==> 验证内置 Python 运行时"
PYTHONHOME="$RES/runtime" PYTHONNOUSERSITE=1 "$RES/runtime/bin/python3" -c "from PIL import Image; from coremltools.models import MLModel; print('Bundled CoreML runtime OK')"

if [ "${SKIP_INSTALL:-0}" != "1" ]; then
echo "==> 安装到 /Applications/ZHYRS.app"
rm -rf /Applications/ZHYRS.app
cp -R "$APP" /Applications/ZHYRS.app
rm -rf /Applications/ZHY.app /Applications/VideoSR.app
codesign --verify --deep --strict /Applications/ZHYRS.app 2>&1 || true

# 桌面快捷方式（软链接）
if [ -d "$HOME/Desktop" ]; then
  rm -f "$HOME/Desktop/VideoSR.app" "$HOME/Desktop/ZHY.app" "$HOME/Desktop/ZHYRS.app"
  ln -s /Applications/ZHYRS.app "$HOME/Desktop/ZHYRS.app"
fi

du -sh /Applications/ZHYRS.app
echo "BUILD SUCCESS: /Applications/ZHYRS.app"
else
du -sh "$APP"
echo "BUILD SUCCESS (pack only): $APP"
fi
