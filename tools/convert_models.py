#!/usr/bin/env python3
"""
把 Real-ESRGAN 官方权重转换为本项目的部署格式：

1. CoreML（macOS / iOS 使用，Apple 神经网络引擎 ANE 加速）
   - realesr-general-x4v3  -> realesr-general-x4v3_256.mlpackage  (4x, 4.9 MB 权重)
   - RealESRGAN_x2plus     -> RealESRGAN_x2plus_256.mlpackage     (2x, 67 MB 权重)
   - RealESRGAN_x4plus     -> RealESRGAN_x4plus_256.mlpackage     (4x, 67 MB 权重)
   瓦片固定 256x256，FP16，部署目标 iOS 16+ / macOS 13+。

2. NCNN（Android 使用，手机 Vulkan / CPU 推理）
   - realesr-general-x4v3  -> realesr-general-x4v3.param / .bin   (约 2.3 MB)
   通过 pnnx 转换，并把输入/输出 blob 重命名为 data / output，与 JNI 代码约定一致。

用法：
    python tools/convert_models.py --workdir ./models_hd --out-coreml ./macos/models_hd --out-android ./android/app/assets/models

依赖：
    pip install torch==2.7.1 coremltools pillow numpy
    另需 pnnx 可执行文件（https://github.com/pnnx/pnnx/releases ，与本机 ncnn 版本匹配），
    可用环境变量 PNNX 指定路径，默认取 PATH 中的 pnnx。
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

WEIGHTS = {
    "realesr-general-x4v3.pth": [
        "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesr-general-x4v3.pth",
        "https://gh-proxy.com/https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesr-general-x4v3.pth",
    ],
    "RealESRGAN_x2plus.pth": [
        "https://hf-mirror.com/nateraw/real-esrgan/resolve/main/RealESRGAN_x2plus.pth",
    ],
    "RealESRGAN_x4plus.pth": [
        "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.1.0/RealESRGAN_x4plus.pth",
        "https://hf-mirror.com/schwgHao/RealESRGAN_x4plus/resolve/main/RealESRGAN_x4plus.pth",
    ],
}


# ----------------------------------------------------------------------------
# 网络结构（与官方 basicsr 定义保持一致）
# ----------------------------------------------------------------------------
class SRVGGCompact(nn.Module):
    """RealESR-general-x4v3：33 组 Conv+PReLU + PixelShuffle + 最近邻残差"""

    def __init__(self, num_feat=64, upscale=4):
        super().__init__()
        layers = []
        for i in range(33):
            layers.append(nn.Conv2d(3 if i == 0 else num_feat, num_feat, 3, 1, 1))
            layers.append(nn.PReLU(num_parameters=num_feat))
        layers.append(nn.Conv2d(num_feat, 3 * (upscale ** 2), 3, 1, 1))
        self.body = nn.Sequential(*layers)
        self.upsampler = nn.PixelShuffle(upscale)
        self.upscale = upscale

    def forward(self, x):
        out = self.upsampler(self.body(x))
        return out + F.interpolate(x, scale_factor=self.upscale, mode="nearest")


class ResidualDenseBlock(nn.Module):
    def __init__(self, nf=64, gc=32):
        super().__init__()
        self.conv1 = nn.Conv2d(nf, gc, 3, 1, 1)
        self.conv2 = nn.Conv2d(nf + gc, gc, 3, 1, 1)
        self.conv3 = nn.Conv2d(nf + gc * 2, gc, 3, 1, 1)
        self.conv4 = nn.Conv2d(nf + gc * 3, gc, 3, 1, 1)
        self.conv5 = nn.Conv2d(nf + gc * 4, nf, 3, 1, 1)
        self.lrelu = nn.LeakyReLU(negative_slope=0.2, inplace=False)

    def forward(self, x):
        x1 = self.lrelu(self.conv1(x))
        x2 = self.lrelu(self.conv2(torch.cat((x, x1), 1)))
        x3 = self.lrelu(self.conv3(torch.cat((x, x1, x2), 1)))
        x4 = self.lrelu(self.conv4(torch.cat((x, x1, x2, x3), 1)))
        x5 = self.conv5(torch.cat((x, x1, x2, x3, x4), 1))
        return x5 * 0.2 + x


class RRDB(nn.Module):
    def __init__(self, nf=64, gc=32):
        super().__init__()
        self.rdb1 = ResidualDenseBlock(nf, gc)
        self.rdb2 = ResidualDenseBlock(nf, gc)
        self.rdb3 = ResidualDenseBlock(nf, gc)

    def forward(self, x):
        return self.rdb3(self.rdb2(self.rdb1(x))) * 0.2 + x


class RRDBNet(nn.Module):
    """RealESRGAN_x4plus：23 个 RRDB 块，两次 2x 最近邻上采样"""

    def __init__(self, nf=64, nb=23, gc=32):
        super().__init__()
        self.conv_first = nn.Conv2d(3, nf, 3, 1, 1)
        self.body = nn.Sequential(*[RRDB(nf, gc) for _ in range(nb)])
        self.conv_body = nn.Conv2d(nf, nf, 3, 1, 1)
        self.conv_up1 = nn.Conv2d(nf, nf, 3, 1, 1)
        self.conv_up2 = nn.Conv2d(nf, nf, 3, 1, 1)
        self.conv_hr = nn.Conv2d(nf, nf, 3, 1, 1)
        self.conv_last = nn.Conv2d(nf, 3, 3, 1, 1)
        self.lrelu = nn.LeakyReLU(negative_slope=0.2, inplace=False)

    def forward(self, x):
        feat = self.conv_first(x)
        feat = feat + self.conv_body(self.body(feat))
        feat = self.lrelu(self.conv_up1(F.interpolate(feat, scale_factor=2, mode="nearest")))
        feat = self.lrelu(self.conv_up2(F.interpolate(feat, scale_factor=2, mode="nearest")))
        return self.conv_last(self.lrelu(self.conv_hr(feat)))


class RRDBNet2x(nn.Module):
    """RealESRGAN_x2plus：PixelUnshuffle(2) 后 12 通道输入，卷积跑在半分辨率上"""

    def __init__(self, nf=64, nb=23, gc=32):
        super().__init__()
        self.conv_first = nn.Conv2d(12, nf, 3, 1, 1)
        self.body = nn.Sequential(*[RRDB(nf, gc) for _ in range(nb)])
        self.conv_body = nn.Conv2d(nf, nf, 3, 1, 1)
        self.conv_up1 = nn.Conv2d(nf, nf, 3, 1, 1)
        self.conv_up2 = nn.Conv2d(nf, nf, 3, 1, 1)
        self.conv_hr = nn.Conv2d(nf, nf, 3, 1, 1)
        self.conv_last = nn.Conv2d(nf, 3, 3, 1, 1)
        self.lrelu = nn.LeakyReLU(negative_slope=0.2, inplace=False)

    def forward(self, x):
        feat = self.conv_first(F.pixel_unshuffle(x, 2))
        feat = feat + self.conv_body(self.body(feat))
        feat = self.lrelu(self.conv_up1(F.interpolate(feat, scale_factor=2, mode="nearest")))
        feat = self.lrelu(self.conv_up2(F.interpolate(feat, scale_factor=2, mode="nearest")))
        return self.conv_last(self.lrelu(self.conv_hr(feat)))


# ----------------------------------------------------------------------------
# 工具函数
# ----------------------------------------------------------------------------
def download(urls, dst: Path):
    if dst.exists() and dst.stat().st_size > 1_000_000:
        print(f"[skip] {dst.name} 已存在 ({dst.stat().st_size/1e6:.1f} MB)")
        return
    for url in urls:
        print(f"[download] {url}")
        r = subprocess.run(["curl", "-sSL", "--retry", "2", "-m", "600", "-o", str(dst), url])
        if r.returncode == 0 and dst.exists() and dst.stat().st_size > 1_000_000:
            print(f"[ok] {dst.name} ({dst.stat().st_size/1e6:.1f} MB)")
            return
        print("[retry] 下载失败，尝试下一个源")
    raise RuntimeError(f"无法下载 {dst.name}")


def load_sd(path: Path):
    ckpt = torch.load(str(path), map_location="cpu", weights_only=True)
    return ckpt.get("params_ema") or ckpt.get("params") or ckpt


def to_coreml(model, name: str, out_dir: Path, tile=256):
    import coremltools as ct

    out_dir.mkdir(parents=True, exist_ok=True)
    pkg = out_dir / f"{name}.mlpackage"
    if pkg.exists():
        print(f"[skip] {pkg.name} 已存在")
        return
    model = model.eval()
    traced = torch.jit.trace(model, torch.rand(1, 3, tile, tile), check_trace=False)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name="input", shape=(1, 3, tile, tile))],
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.iOS16,
    )
    mlmodel.save(str(pkg))
    print(f"[coreml] {pkg}")


def to_ncnn(model, work: Path, out_dir: Path):
    pnnx = os.environ.get("PNNX", "pnnx")
    if shutil.which(pnnx) is None and not Path(pnnx).exists():
        print("[warn] 未找到 pnnx，跳过 Android NCNN 模型转换（可设置环境变量 PNNX=/path/to/pnnx）")
        return
    work.mkdir(parents=True, exist_ok=True)
    pt = work / "general_x4v3.pt"
    model.eval()
    torch.jit.trace(model, torch.rand(1, 3, 256, 256), check_trace=False).save(str(pt))
    subprocess.run([pnnx, str(pt), "inputshape=[1,3,256,256]"], cwd=str(work), check=True)
    param = (work / "general_x4v3.ncnn.param").read_text()
    param = re.sub(r"\bin0\b", "data", param)
    param = re.sub(r"\bout0\b", "output", param)
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / "realesr-general-x4v3.param").write_text(param)
    shutil.copy(work / "general_x4v3.ncnn.bin", out_dir / "realesr-general-x4v3.bin")
    print(f"[ncnn] {out_dir / 'realesr-general-x4v3.param'}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--workdir", default="./models_hd", help="权重与临时文件目录")
    ap.add_argument("--out-coreml", default="./macos/models_hd", help="CoreML mlpackage 输出目录")
    ap.add_argument("--out-android", default="./android/app/assets/models", help="Android NCNN 模型输出目录")
    args = ap.parse_args()

    work = Path(args.workdir)
    work.mkdir(parents=True, exist_ok=True)

    for fname, urls in WEIGHTS.items():
        download(urls, work / fname)

    # ---- CoreML ----
    m_gen = SRVGGCompact()
    m_gen.load_state_dict(load_sd(work / "realesr-general-x4v3.pth"), strict=True)
    to_coreml(m_gen, "realesr-general-x4v3_256", Path(args.out_coreml))

    m_x2 = RRDBNet2x()
    m_x2.load_state_dict(load_sd(work / "RealESRGAN_x2plus.pth"), strict=True)
    to_coreml(m_x2, "RealESRGAN_x2plus_256", Path(args.out_coreml))

    m_x4 = RRDBNet()
    m_x4.load_state_dict(load_sd(work / "RealESRGAN_x4plus.pth"), strict=True)
    to_coreml(m_x4, "RealESRGAN_x4plus_256", Path(args.out_coreml))

    # ---- NCNN (Android) ----
    to_ncnn(m_gen, work / "pnnx", Path(args.out_android))

    print("完成。Android 端其余轻量模型 (realesr-animevideov3-x2/x3/x4, realesrgan-x4plus-anime)")
    print("可从 pip 包 realesrgan-ncnn-py 的 models/ 目录直接复制到 android/app/assets/models/。")


if __name__ == "__main__":
    main()
