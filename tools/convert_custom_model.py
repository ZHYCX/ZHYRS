#!/usr/bin/env python3
"""
把社区超分模型（.pth / .safetensors，如 DRCT-L、DAT、HAT、SwinIR、Real-ESRGAN 等）
转换为 VideoSR（iOS / macOS）可直接导入的 CoreML 模型（FP16 .mlpackage / 编译 .mlmodelc）。

特点：
- 借助 spandrel 自动识别架构与放大倍率（支持大部分超分网络）
- 支持自定义瓦片尺寸（如 128 / 192 / 256）。更大模型建议用 128，可显著降低峰值内存
- 内置 coremltools 9 _cast 标量兼容补丁，规避部分 Transformer 模型转换时的 TypeError
- 默认跳过 ct.convert 末尾的 ANE 模型加载校验（部分大模型 ANE 编译极慢或失败，可在 App 内自动回退 GPU）

依赖安装（不污染主环境示例）：
    uv pip install --python <venv>/bin/python --target /tmp/sr_deps spandrel safetensors
运行示例：
    PYTHONPATH=/tmp/sr_deps python tools/convert_custom_model.py \
        --weights 4xRealWebPhoto_v4_drct-l.safetensors \
        --out-dir ./out_models \
        --name drct_l_webphoto_128 \
        --tile 128 --precision fp16 --compile
"""
import argparse
import os
import shutil
import subprocess
import sys
from pathlib import Path

import numpy as np
import torch
import coremltools as ct
import coremltools.converters.mil.frontend.torch.ops as torch_ops


def _patch_coremltools_cast():
    def safe_cast(context, node, dtype, dtype_name):
        inputs = torch_ops._get_inputs(context, node, expected=1)
        x = inputs[0]
        if x.can_be_folded_to_const():
            res = torch_ops.mb.const(val=dtype(np.asarray(x.val).item()), name=node.name)
        elif len(x.shape) > 0:
            x = torch_ops.mb.squeeze(x=x, name=node.name + "_item")
            res = torch_ops.mb.cast(x=x, dtype=dtype_name, name=node.name)
        else:
            res = torch_ops.mb.cast(x=x, dtype=dtype_name, name=node.name)
        context.add(res, node.name)
    torch_ops._cast = safe_cast


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--weights", required=True, help="输入 .pth 或 .safetensors 权重路径")
    ap.add_argument("--out-dir", default="./out_models", help="输出目录")
    ap.add_argument("--name", default=None, help="输出模型名（默认用权重文件名+瓦片尺寸）")
    ap.add_argument("--tile", type=int, default=128, help="输入瓦片边长（默认 128，更省内存）")
    ap.add_argument("--precision", choices=["fp16", "fp32"], default="fp16")
    ap.add_argument("--compile", action="store_true", help="调用 xcrun coremlcompiler 编译为 .mlmodelc")
    args = ap.parse_args()

    import spandrel
    _patch_coremltools_cast()

    loaded = spandrel.ModelLoader().load_from_file(args.weights)
    model = loaded.model.eval()
    params_m = sum(p.numel() for p in model.parameters()) / 1e6
    print(f"架构: {loaded.architecture} | 倍率: {loaded.scale}x | 参数量: {params_m:.2f}M | 瓦片: {args.tile}")

    traced = torch.jit.trace(model, torch.rand(1, 3, args.tile, args.tile), check_trace=False)
    prec = ct.precision.FLOAT16 if args.precision == "fp16" else ct.precision.FLOAT32
    ml = ct.convert(
        traced,
        inputs=[ct.TensorType(name="input", shape=(1, 3, args.tile, args.tile))],
        convert_to="mlprogram",
        compute_precision=prec,
        minimum_deployment_target=ct.target.iOS16,
        skip_model_load=True,
    )

    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    name = args.name or f"{Path(args.weights).stem}_{args.tile}"
    pkg = out_dir / f"{name}.mlpackage"
    if pkg.exists():
        shutil.rmtree(pkg)
    ml.save(str(pkg))
    print("已保存:", pkg)

    if args.compile:
        subprocess.run(
            ["xcrun", "coremlcompiler", "compile", str(pkg), str(out_dir), "--platform", "iOS", "--deployment-target", "17.0"],
            check=True,
        )
        mlc = out_dir / f"{name}.mlmodelc"
        print("编译完成:", mlc)
        print("提示：在 iPhone 上导入前，可将该 .mlmodelc 目录压缩为 .zip 通过 App「导入模型」导入。")


if __name__ == "__main__":
    main()
