#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/app"
BUILD="$ROOT/build"
# 可通过环境变量覆盖；默认自动探测本机 Android SDK / NDK / JDK 最新版本
SDK="${ANDROID_SDK:-$HOME/Library/Android/sdk}"
BT="${ANDROID_BUILD_TOOLS:-$(ls -d "$SDK"/build-tools/* 2>/dev/null | sort -V | tail -1)}"
ANDROID_JAR="${ANDROID_PLATFORM_JAR:-$(ls -d "$SDK"/platforms/android-*/android.jar 2>/dev/null | sort -V | tail -1)}"
NDK="${ANDROID_NDK:-$(ls -d "$SDK"/ndk/* 2>/dev/null | sort -V | tail -1)}"
NDK_PREBUILT="$NDK/toolchains/llvm/prebuilt/darwin-x86_64"
JDK="${JAVA_HOME:-$(/usr/libexec/java_home 2>/dev/null || echo /Library/Java/JavaVirtualMachines/jdk-21.0.13+9/Contents/Home)}"
NCNN_PKG="${NCNN_PKG:-$ROOT/ncnn_pkg/ncnn-20261020-android-vulkan-shared}"
PYTHON_BIN="${PYTHON_BIN:-python3}"

rm -rf "$BUILD"
mkdir -p "$BUILD/classes" "$BUILD/dex" "$BUILD/stage/lib/arm64-v8a" "$BUILD/stage/lib/armeabi-v7a" "$BUILD/stage/assets" "$BUILD/stage/res"

echo "==> 生成应用图标"
"$PYTHON_BIN" - "$BUILD/res" <<'PY'
import sys, os, math
from PIL import Image, ImageDraw
out = sys.argv[1]
os.makedirs(f"{out}/mipmap-xxhdpi", exist_ok=True)
os.makedirs(f"{out}/mipmap-mdpi", exist_ok=True)
S = 192
img = Image.new("RGBA", (S, S), (0,0,0,0))
d = ImageDraw.Draw(img)
d.rounded_rectangle([4,4,S-4,S-4], radius=38, fill=(124,92,255,255))
d.polygon([(74,60),(74,132),(134,96)], fill=(255,255,255,255))
img.save(f"{out}/mipmap-xxhdpi/ic_launcher.png")
img.resize((48,48), Image.Resampling.LANCZOS).save(f"{out}/mipmap-mdpi/ic_launcher.png")
PY

echo "==> 编译 JNI C++ 超分库 (arm64-v8a / armeabi-v7a)"
"$NDK_PREBUILT/bin/aarch64-linux-android26-clang++" -shared -fPIC -O3 -std=c++17 \
  -fno-rtti \
  "$APP/jni/sr_jni.cpp" \
  -I"$NCNN_PKG/arm64-v8a/include/ncnn" \
  -L"$NCNN_PKG/arm64-v8a/lib" -lncnn -lvulkan -llog -landroid -lm -ldl -lc++_shared \
  -Wl,-soname,libvideosr_sr.so \
  -o "$BUILD/stage/lib/arm64-v8a/libvideosr_sr.so"
cp "$NCNN_PKG/arm64-v8a/lib/libncnn.so" "$BUILD/stage/lib/arm64-v8a/"
cp "$NDK_PREBUILT/sysroot/usr/lib/aarch64-linux-android/libc++_shared.so" "$BUILD/stage/lib/arm64-v8a/"

"$NDK_PREBUILT/bin/armv7a-linux-androideabi26-clang++" -shared -fPIC -O3 -std=c++17 \
  -fno-rtti \
  "$APP/jni/sr_jni.cpp" \
  -I"$NCNN_PKG/armeabi-v7a/include/ncnn" \
  -L"$NCNN_PKG/armeabi-v7a/lib" -lncnn -lvulkan -llog -landroid -lm -ldl -lc++_shared \
  -Wl,-soname,libvideosr_sr.so \
  -o "$BUILD/stage/lib/armeabi-v7a/libvideosr_sr.so"
cp "$NCNN_PKG/armeabi-v7a/lib/libncnn.so" "$BUILD/stage/lib/armeabi-v7a/"
cp "$NDK_PREBUILT/sysroot/usr/lib/arm-linux-androideabi/libc++_shared.so" "$BUILD/stage/lib/armeabi-v7a/"

echo "==> 拷贝 assets 模型与资源"
cp -R "$APP/assets/." "$BUILD/stage/assets/"
mkdir -p "$BUILD/stage/res/values"
cp "$APP/res/values/styles.xml" "$BUILD/stage/res/values/"

echo "==> aapt2 编译并链接资源"
mkdir -p "$BUILD/res/values"
cp "$APP/res/values/styles.xml" "$BUILD/res/values/styles.xml"
"$BT/aapt2" compile --dir "$BUILD/res" -o "$BUILD/res_compiled.zip"
"$BT/aapt2" link -o "$BUILD/resources.apk" \
  -I "$ANDROID_JAR" \
  --manifest "$APP/AndroidManifest.xml" \
  --java "$BUILD/gen" \
  -R "$BUILD/res_compiled.zip" --auto-add-overlay \
  -A "$BUILD/stage/assets" \
  --min-sdk-version 26 --target-sdk-version 34

echo "==> javac 编译 Java 源码"
( find "$APP/java" -name "*.java" -print0; find "$BUILD/gen" -name "*.java" -print0 ) | \
  xargs -0 "$JDK/bin/javac" -encoding UTF-8 --release 11 \
  -cp "$ANDROID_JAR" \
  -d "$BUILD/classes"

echo "==> d8 转换为 dex"
find "$BUILD/classes" -name "*.class" -print0 | \
  xargs -0 "$BT/d8" --release --lib "$ANDROID_JAR" --min-api 26 --output "$BUILD/dex"

echo "==> 组装 APK"
cp "$BUILD/resources.apk" "$BUILD/unsigned.apk"
cd "$BUILD/dex" && zip -q -r "$BUILD/unsigned.apk" classes.dex && cd "$ROOT"
cd "$BUILD/stage" && zip -q -r "$BUILD/unsigned.apk" lib && cd "$ROOT"

echo "==> zipalign 对齐"
"$BT/zipalign" -f 4 "$BUILD/unsigned.apk" "$BUILD/aligned.apk"

echo "==> 生成自签名证书并签名 APK"
if [ ! -f "$ROOT/videosr.keystore" ]; then
  "$JDK/bin/keytool" -genkeypair -v -keystore "$ROOT/videosr.keystore" \
    -storepass videosr123 -alias videosr -keypass videosr123 \
    -keyalg RSA -keysize 2048 -validity 3650 \
    -dname "CN=VideoSR, OU=LocalAI, O=VideoSR, C=CN" 2>/dev/null
fi
"$BT/apksigner" sign \
  --ks "$ROOT/videosr.keystore" \
  --ks-pass pass:videosr123 --key-pass pass:videosr123 \
  --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true \
  --out "$BUILD/VideoSR.apk" \
  "$BUILD/aligned.apk"

"$BT/apksigner" verify --verbose "$BUILD/VideoSR.apk"
"$BT/aapt2" dump badging "$BUILD/VideoSR.apk" | head -8
ls -lh "$BUILD/VideoSR.apk"
