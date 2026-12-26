#!/usr/bin/env python3
"""从 realesrgan-ncnn-py 包复制官方 RealESRGAN_x4plus (32MB FP16) 到安卓 assets/models"""
import sys, shutil
from pathlib import Path
try:
    import realesrgan_ncnn_py
except ImportError:
    sys.exit("请先 pip install realesrgan-ncnn-py")
src_dir = Path(realesrgan_ncnn_py.__file__).resolve().parent / "models"
dst_dir = Path(__file__).resolve().parent / "app" / "assets" / "models"
dst_dir.mkdir(parents=True, exist_ok=True)
for ext in (".param", ".bin"):
    shutil.copy2(src_dir / f"realesrgan-x4plus{ext}", dst_dir / f"realesrgan-x4plus{ext}")
    print("copied", f"realesrgan-x4plus{ext}")
