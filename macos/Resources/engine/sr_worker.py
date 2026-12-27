#!/usr/bin/env python3
"""
VideoSR 本地 AI 超分引擎（CoreML Apple 神经网络引擎版）
- 模型权重均在 500MB 以内，使用 CoreML ANE / GPU 硬件加速，无需 PyTorch
- ffmpeg 管道解码原始帧 -> CoreML 瓦片超分无缝拼贴 -> VideoToolbox 硬件编码 H.264 + 原音频
- 向 stdout 输出结构化 JSON 事件（进度 / 实时预览路径 / 完成），向 stderr 输出可读日志
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
import signal
from pathlib import Path

import numpy as np
from PIL import Image, ImageFilter
import coremltools as ct
from coremltools.models import MLModel
try:
    from coremltools.models.model import _MLModelProxy
except Exception:
    _MLModelProxy = None

SCRIPT_DIR = Path(__file__).resolve().parent
MODEL_DIR = SCRIPT_DIR / "models_coreml"

MODELS = {
    "general-4x": {
        "file": "realesr-general-x4v3_256.mlpackage",
        "scale": 4, "tile": 256, "stride": 224,
        "label": "通用高画质增强 RealESR-general (4x · ANE 加速)",
    },
    "x2plus-2x": {
        "file": "RealESRGAN_x2plus_256.mlpackage",
        "scale": 2, "tile": 256, "stride": 224,
        "label": "官方完整版 RealESRGAN_x2plus (2x · ANE 加速)",
    },
    "x4plus-4x": {
        "file": "RealESRGAN_x4plus_256.mlpackage",
        "scale": 4, "tile": 256, "stride": 224,
        "label": "官方极致画质 RealESRGAN_x4plus (4x · ANE 精修)",
    },
    "drct-webphoto-4x": {
        "file": "drct_l_webphoto_128.mlpackage",
        "scale": 4, "tile": 128, "stride": 112, "gpu": True,
        "label": "DRCT-L 写实大模型 (4x · 27.6M 参数 · GPU 加速)",
    },
    "swinir-m-4x": {
        "file": "swinir_m_rw_256.mlpackage",
        "scale": 4, "tile": 256, "stride": 224,
        "label": "SwinIR-M 照片纹理专属模型 (4x · Transformer 精修)",
    },
    "x4plus-anime-4x": {
        "file": "RealESRGAN_x4plus_anime_6B_256.mlpackage",
        "scale": 4, "tile": 256, "stride": 224,
        "label": "动漫线条专属 RealESRGAN anime 6B (4x)",
    },
}

FFMPEG = os.environ.get("VIDEOSR_FFMPEG", "/Users/zhy/.local/bin/ffmpeg")
if not Path(FFMPEG).exists():
    FFMPEG = "ffmpeg"

_running_procs = []


def cleanup_procs(*_args):
    for p in list(_running_procs):
        try:
            if p.poll() is None:
                p.kill()
        except Exception:
            pass


signal.signal(signal.SIGTERM, lambda *_: (cleanup_procs(), os._exit(143)))
signal.signal(signal.SIGINT, lambda *_: (cleanup_procs(), os._exit(130)))


def log(msg: str):
    print(msg, file=sys.stderr, flush=True)


def emit(obj: dict):
    print(json.dumps(obj, ensure_ascii=False), file=sys.stdout, flush=True)


def probe_video(path: str):
    p = subprocess.run([FFMPEG, "-hide_banner", "-i", path], capture_output=True, text=True)
    info = p.stderr
    m_dur = re.search(r"Duration:\s*(\d+):(\d+):([\d.]+)", info)
    duration = 0.0
    if m_dur:
        duration = int(m_dur.group(1)) * 3600 + int(m_dur.group(2)) * 60 + float(m_dur.group(3))
    m_vid = re.search(r"Stream #[^\n]*Video:[^\n]*?(\d{2,5})x(\d{2,5})", info)
    if not m_vid:
        raise RuntimeError("无法识别视频分辨率，文件可能不是有效视频")
    w, h = int(m_vid.group(1)), int(m_vid.group(2))
    m_fps = re.search(r"([\d.]+)\s*fps", info)
    fps = float(m_fps.group(1)) if m_fps else 30.0
    if fps <= 0 or fps > 240:
        fps = 30.0
    rotate = 0
    m_rot = re.search(r"rotate\s*:\s*(-?\d+)", info)
    if m_rot:
        rotate = int(m_rot.group(1)) % 360
    if rotate in (90, 270):
        w, h = h, w
    w = w - (w % 2)
    h = h - (h % 2)
    has_audio = ("Audio:" in info)
    return {"width": w, "height": h, "fps": fps, "duration": duration, "hasAudio": has_audio}


def read_exact_fast(stream, n: int):
    chunks = []
    remaining = n
    while remaining > 0:
        chunk = stream.read(remaining)
        if not chunk:
            break
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


class TiledSuperRes:
    """原生尺度模型输入 + 最少瓦片非重叠内部直写：模型输入短边≈目标短边/倍率，
    模型原生输出直接切分对应目标区间，无需整幅原生大图、无浮点重叠累加。"""

    def __init__(self, model_path: str, scale: int, w: int, h: int, tile: int = 256, stride: int = 224,
                 use_gpu: bool = False, in_key: str = "", out_key: str = "",
                 target_w: int = 0, target_h: int = 0):
        self.scale = scale
        self.T = tile
        self.w, self.h = w, h
        self.tw, self.th = (target_w or w * scale), (target_h or h * scale)
        s = scale
        self.is_proxy = model_path.endswith(".mlmodelc")
        if self.is_proxy:
            if _MLModelProxy is None:
                raise RuntimeError("coremltools 原生代理不可用，无法加载 .mlmodelc")
            cu = "CPU_AND_GPU" if use_gpu else "ALL"
            try:
                self.proxy = _MLModelProxy(model_path, cu, "", {}, None)
            except Exception:
                cu = "CPU_AND_GPU"
                self.proxy = _MLModelProxy(model_path, cu, "", {}, None)
                use_gpu = True
            self.state = self.proxy.newState()
            self.in_key = in_key or "input"
            self.out_key = out_key or ""
            tile = self.T
        else:
            if use_gpu:
                self.m = MLModel(model_path, compute_units=ct.ComputeUnit.CPU_AND_GPU)
            else:
                try:
                    self.m = MLModel(model_path, compute_units=ct.ComputeUnit.ALL)
                except Exception:
                    self.m = MLModel(model_path, compute_units=ct.ComputeUnit.CPU_AND_GPU)
                    use_gpu = True
            spec = self.m.get_spec()
            multi_in = [i for i in spec.description.input if i.type.WhichOneof("Type") == "multiArrayType"] or list(spec.description.input)
            self.in_key = in_key or multi_in[0].name
            multi_out = [o for o in spec.description.output if o.type.WhichOneof("Type") == "multiArrayType"] or list(spec.description.output)
            self.out_key = out_key or multi_out[0].name
            arr_shape = list(multi_in[0].type.multiArrayType.shape)
            if len(arr_shape) == 4 and arr_shape[2] > 0 and arr_shape[3] > 0:
                tile = int(arr_shape[2])
                self.T = tile

        # 将输入轴均分为 n 段（每段宽度 <= T），窗口以段中心居中放置，保证段完全落在窗口内
        def axis_plan(length, out_len):
            T = self.T
            n = max(1, (length + T - 1) // T)
            bounds = [int(round(i * length / n)) for i in range(n + 1)]
            bounds[0], bounds[-1] = 0, length
            obounds = [int(round(i * out_len / n)) for i in range(n + 1)]
            obounds[0], obounds[-1] = 0, out_len
            segs = []
            for i in range(n):
                b0, b1 = bounds[i], bounds[i + 1]
                ob0, ob1 = obounds[i], obounds[i + 1]
                if ob1 <= ob0:
                    continue
                seg_c = (b0 + b1) / 2.0
                x0 = int(round(seg_c - T / 2.0))
                x0 = max(0, min(max(0, length - T), x0))
                segs.append((x0, b0, b1, ob0, ob1))
            return segs

        self.xsegs = axis_plan(w, self.tw)
        self.ysegs = axis_plan(h, self.th)
        self.pad_w = max(0, tile - w)
        self.pad_h = max(0, tile - h)
        self.coords = [(xs[0], ys[0]) for ys in self.ysegs for xs in self.xsegs]
        self.tile_count = len(self.coords)

    def upscale_rgb_bytes(self, raw: bytes):
        h, w, s = self.h, self.w, self.scale
        frame = np.frombuffer(raw, dtype=np.uint8).reshape(h, w, 3)
        chw = frame.astype(np.float32).transpose(2, 0, 1) / 255.0
        if self.pad_w > 0 or self.pad_h > 0:
            chw = np.pad(chw, ((0, 0), (0, self.pad_h), (0, self.pad_w)), mode="reflect")

        out_u8 = np.empty((self.th, self.tw, 3), dtype=np.uint8)
        tiles_total = self.tile_count
        for ys in self.ysegs:
            y, sy0, sy1, oy0, oy1 = ys
            for xs in self.xsegs:
                x, sx0, sx1, ox0, ox1 = xs
                t = np.ascontiguousarray(chw[:, y:y + self.T, x:x + self.T][None, ...])
                if self.is_proxy:
                    pred = self.proxy.predict({self.in_key: t}, self.state)
                    out_val = pred[self.out_key] if (self.out_key and self.out_key in pred) else next(iter(pred.values()))
                    res = np.asarray(out_val)
                else:
                    res = np.asarray(self.m.predict({self.in_key: t})[self.out_key])
                if res.ndim == 4:
                    res = res[0].transpose(1, 2, 0)
                res = np.clip(np.nan_to_num(res, nan=0.0, posinf=1.0, neginf=0.0), 0.0, 1.0)
                rh_full, rw_full = res.shape[0], res.shape[1]
                kx, ky = rw_full / float(self.T), rh_full / float(self.T)
                # 源段在模型输出图中的像素范围
                cx0 = max(0, min(rw_full, int(round((sx0 - x) * kx))))
                cx1 = max(cx0 + 1, min(rw_full, int(round((sx1 - x) * kx))))
                cy0 = max(0, min(rh_full, int(round((sy0 - y) * ky))))
                cy1 = max(cy0 + 1, min(rh_full, int(round((sy1 - y) * ky))))
                cx1, cy1 = min(cx1, rw_full), min(cy1, rh_full)
                sub = res[cy0:cy1, cx0:cx1, :3]
                tw_seg, th_seg = ox1 - ox0, oy1 - oy0
                if sub.shape[0] != th_seg or sub.shape[1] != tw_seg:
                    sub_u8 = Image.fromarray((sub * 255.0 + 0.5).astype(np.uint8)).resize((tw_seg, th_seg), Image.Resampling.BILINEAR)
                    sub_out = np.asarray(sub_u8, dtype=np.uint8)
                else:
                    sub_out = (sub * 255.0 + 0.5).astype(np.uint8)
                out_u8[oy0:oy1, ox0:ox1, :] = sub_out
        return out_u8.tobytes(), tiles_total, tiles_total


def save_previews(frame_rgb: bytes, w: int, h: int, sr_rgb: bytes, sw: int, sh: int, idx: int, out_dir: Path):
    orig_img = Image.frombytes("RGB", (w, h), frame_rgb)
    sr_img = Image.frombytes("RGB", (sw, sh), sr_rgb)

    pw = 960
    ph = max(2, int(round(h * pw / w))) & ~1
    p_orig = orig_img.resize((pw, ph), Image.Resampling.BILINEAR)
    p_sr = sr_img.resize((pw, ph), Image.Resampling.LANCZOS)

    scale_ratio = sw / w
    cw, ch = min(360, w // 2), min(270, h // 2)
    cw, ch = max(32, cw), max(32, ch)
    cx, cy = (w - cw) // 2, max(0, (h - ch) // 2 - h // 10)
    crop_o = orig_img.crop((cx, cy, cx + cw, cy + ch))
    s_cx, s_cy = int(cx * scale_ratio), int(cy * scale_ratio)
    s_cw, s_ch = int(cw * scale_ratio), int(ch * scale_ratio)
    s_cw, s_ch = max(16, min(s_cw, sw - s_cx)), max(16, min(s_ch, sh - s_cy))
    crop_sr = sr_img.crop((s_cx, s_cy, s_cx + s_cw, s_cy + s_ch))

    prefix = out_dir / f"f{idx:06d}"
    p_orig_path = f"{prefix}_orig.jpg"
    p_sr_path = f"{prefix}_sr.jpg"
    p_crop_o_path = f"{prefix}_crop_o.jpg"
    p_crop_sr_path = f"{prefix}_crop_sr.jpg"
    p_orig.save(p_orig_path, quality=88)
    p_sr.save(p_sr_path, quality=90)
    crop_o.save(p_crop_o_path, quality=92)
    crop_sr.save(p_crop_sr_path, quality=92)

    for old in out_dir.glob("f*_*.jpg"):
        m = re.match(r"f(\d+)_", old.name)
        if m and int(m.group(1)) < idx - 10:
            try:
                old.unlink()
            except OSError:
                pass

    return p_orig_path, p_sr_path, p_crop_o_path, p_crop_sr_path


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--input", required=True)
    ap.add_argument("--output", required=True)
    ap.add_argument("--workdir", required=True)
    ap.add_argument("--model", default="general-4x")
    ap.add_argument("--model-path", default="", help="自定义模型 .mlmodelc / .mlpackage 绝对路径（优先于 --model）")
    ap.add_argument("--model-scale", type=int, default=4)
    ap.add_argument("--model-tile", type=int, default=256)
    ap.add_argument("--model-label", default="自定义模型")
    ap.add_argument("--in-key", default="")
    ap.add_argument("--out-key", default="")
    ap.add_argument("--max-duration", type=float, default=0.0)
    ap.add_argument("--preview-interval", type=int, default=6)
    ap.add_argument("--out-short-edge", type=int, default=0, help="目标输出短边像素，0 表示模型原生倍率")
    ap.add_argument("--softening", type=float, default=0.35, help="锐度柔化强度：0=高锐原模型，0.35=均衡，0.65=自然")
    args = ap.parse_args()

    t_start = time.time()
    out_dir = Path(args.workdir)
    out_dir.mkdir(parents=True, exist_ok=True)
    for old in out_dir.glob("f*_*.jpg"):
        try:
            old.unlink()
        except OSError:
            pass

    if args.model_path:
        mp = Path(args.model_path)
        if not mp.exists():
            raise RuntimeError(f"找不到自定义 CoreML 模型：{mp}")
        model_path = mp
        mconf = {"scale": max(1, args.model_scale), "tile": args.model_tile,
                 "stride": max(16, int(args.model_tile * 0.875)), "gpu": True, "label": args.model_label}
    else:
        if args.model not in MODELS:
            raise RuntimeError(f"未知内置模型：{args.model}")
        mconf = MODELS[args.model]
        model_path = MODEL_DIR / mconf["file"]
        if not model_path.exists():
            raise RuntimeError(f"找不到 CoreML 模型文件：{model_path}")

    log(f"[初始化] 正在读取视频信息：{args.input}")
    info = probe_video(args.input)
    w, h, fps = info["width"], info["height"], info["fps"]
    scale = mconf["scale"]
    nsw, nsh = w * scale, h * scale
    if args.out_short_edge > 0:
        f = args.out_short_edge / max(1, min(w, h))
        sw = (int(round(w * f)) & ~1)
        sh = (int(round(h * f)) & ~1)
        # 原生尺度映射：模型输入短边 = 目标短边 / 模型倍率，不超过源片短边（不浪费像素推理大图）
        ideal_in_se = max(32, int(round(args.out_short_edge / float(scale))))
        in_se = min(min(w, h), ideal_in_se)
        fi = in_se / float(max(1, min(w, h)))
        mw = max(2, (int(round(w * fi)) & ~1))
        mh = max(2, (int(round(h * fi)) & ~1))
    else:
        sw, sh = nsw, nsh
        mw, mh = w, h
    eff_duration = info["duration"]
    if args.max_duration > 0 and (eff_duration <= 0 or args.max_duration < eff_duration):
        eff_duration = args.max_duration
    total_frames = max(1, int(round(eff_duration * fps))) if eff_duration > 0 else 0

    emit({
        "type": "meta",
        "width": w, "height": h, "fps": fps, "duration": info["duration"],
        "outWidth": sw, "outHeight": sh,
        "totalFrames": total_frames, "modelLabel": mconf["label"],
        "hasAudio": info["hasAudio"],
    })
    log(f"[初始化] 原始 {w}x{h} @ {fps:.2f}fps，模型原生 {nsw}x{nsh} → 目标输出 {sw}x{sh}（{mconf['label']}）")

    use_gpu = bool(mconf.get("gpu", False))
    log("[模型加载] 正在加载 CoreML 模型到 " + ("Metal GPU ..." if use_gpu else "苹果神经网络引擎 (ANE) ..."))
    tiler = TiledSuperRes(str(model_path), scale, mw, mh, mconf["tile"], mconf["stride"], use_gpu=use_gpu, in_key=args.in_key, out_key=args.out_key, target_w=sw, target_h=sh)
    log(f"[模型加载] CoreML 模型已就绪（输入 {tiler.in_key} / 输出 {tiler.out_key}），模型输入 {mw}×{mh}，每帧仅 {tiler.tile_count} 个 {tiler.T}×{tiler.T} 瓦片直写目标 {sw}×{sh}")

    dec_cmd = [FFMPEG, "-v", "error"]
    if args.max_duration > 0:
        dec_cmd += ["-t", str(args.max_duration)]
    dec_cmd += ["-i", args.input, "-an", "-sn", "-dn",
                "-vf", "crop=trunc(iw/2)*2:trunc(ih/2)*2",
                "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]
    dec = subprocess.Popen(dec_cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=10**7)
    _running_procs.append(dec)

    bitrate = max(8_000_000, min(60_000_000, int(sw * sh * fps * 0.16)))
    enc_cmd = [
        FFMPEG, "-y", "-v", "warning",
        "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{sw}x{sh}", "-r", f"{fps:.6f}", "-i", "pipe:0",
    ]
    if args.max_duration > 0:
        enc_cmd += ["-t", str(args.max_duration)]
    enc_cmd += ["-i", args.input, "-map", "0:v:0", "-map", "1:a?",
                "-c:v", "h264_videotoolbox", "-b:v", str(bitrate), "-pix_fmt", "yuv420p",
                "-tag:v", "avc1", "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart", args.output]
    enc = subprocess.Popen(enc_cmd, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, bufsize=10**7)
    _running_procs.append(enc)

    frame_bytes = w * h * 3
    idx = 0
    stage = "AI 超分推理中"
    emit({"type": "stage", "stage": stage})

    try:
        while True:
            raw = read_exact_fast(dec.stdout, frame_bytes)
            if not raw or len(raw) < frame_bytes:
                break
            t_f0 = time.time()
            frame_img = Image.frombytes("RGB", (w, h), raw)
            if (mw, mh) != (w, h):
                model_img = frame_img.resize((mw, mh), Image.Resampling.BILINEAR)
            else:
                model_img = frame_img
            model_rgb, t_done, t_tot = tiler.upscale_rgb_bytes(model_img.tobytes())
            sr_full_img = Image.frombytes("RGB", (sw, sh), model_rgb)
            s_soft = min(0.85, max(0.0, args.softening))
            if s_soft > 0.001:
                # 高斯去边缘白边 + 原图双线性参考回混，消除 Real-ESRGAN 锐化过冲
                blur_img = sr_full_img.filter(ImageFilter.GaussianBlur(radius=1.05))
                src_up = frame_img.resize((sw, sh), Image.Resampling.BILINEAR)
                wb, wo = 0.8 * s_soft, 0.35 * s_soft
                mix_aux = Image.blend(blur_img, src_up, wo / (wb + wo))
                out_img = Image.blend(mix_aux, sr_full_img, 1.0 - (wb + wo))
            else:
                out_img = sr_full_img
            out_rgb = out_img.tobytes()
            idx += 1
            try:
                enc.stdin.write(out_rgb)
            except BrokenPipeError:
                err_txt = enc.stderr.read().decode("utf-8", errors="ignore")
                raise RuntimeError(f"编码器异常退出 (BrokenPipe): {err_txt[-1500:]}")

            now = time.time()
            elapsed = now - t_start
            avg_fps = idx / elapsed if elapsed > 0 else 0
            eta = (total_frames - idx) / avg_fps if (total_frames > 0 and avg_fps > 0) else 0

            if idx == 1 or idx % max(1, args.preview_interval) == 0:
                po, ps, pco, pcs = save_previews(raw, w, h, out_rgb, sw, sh, idx, out_dir)
                emit({"type": "preview", "frame": idx, "orig": po, "sr": ps, "cropOrig": pco, "cropSr": pcs})

            if idx == 1 or idx % 2 == 0:
                emit({
                    "type": "progress",
                    "frame": idx, "total": total_frames,
                    "fps": round(avg_fps, 2),
                    "frameMs": round((time.time() - t_f0) * 1000, 1),
                    "percent": round(min(99.9, idx * 100.0 / total_frames), 1) if total_frames > 0 else 0,
                    "eta": round(eta, 1), "elapsed": round(elapsed, 1),
                    "stage": f"{stage} · 每帧 {t_tot} 瓦片",
                })
                if idx == 1 or idx % 15 == 0:
                    log(f"[AI 推理] 第 {idx}" + (f"/{total_frames}" if total_frames else "") +
                        f" 帧完成 | 本帧耗时 {(time.time()-t_f0)*1000:.0f}ms（{t_tot} 瓦片）| 平均 {avg_fps:.2f} 帧/秒 | 预计剩余 {eta:.0f} 秒")
    finally:
        try:
            dec.stdout.close()
        except Exception:
            pass
        if dec.poll() is None:
            dec.terminate()
        try:
            if enc.stdin and not enc.stdin.closed:
                enc.stdin.close()
        except Exception:
            pass

    emit({"type": "stage", "stage": "正在封装音视频与 MP4 索引…"})
    emit({"type": "progress", "frame": idx, "total": max(idx, total_frames), "fps": 0, "frameMs": 0,
          "percent": 99.6, "eta": 0, "elapsed": round(time.time() - t_start, 1), "stage": "正在封装音视频与 MP4"})
    try:
        enc_ret = enc.wait(timeout=600)
    except Exception as _wait_exc:
        try:
            enc.kill()
        except Exception:
            pass
        raise RuntimeError(f"ffmpeg 收尾封装超时或异常：{_wait_exc}")
    err_bytes = enc.stderr.read() if enc.stderr else b""
    if enc_ret != 0:
        raise RuntimeError(f"ffmpeg 编码失败 (code={enc_ret}): {err_bytes.decode('utf-8', errors='ignore')[-1500:]}")

    if not os.path.exists(args.output) or os.path.getsize(args.output) < 1024:
        raise RuntimeError("输出文件生成失败或体积异常")

    emit({"type": "stage", "stage": "封装完成"})
    elapsed = time.time() - t_start
    log(f"[完成] 共处理 {idx} 帧，耗时 {elapsed:.1f} 秒，输出文件大小 {os.path.getsize(args.output)/1024/1024:.2f} MB")
    emit({
        "type": "done",
        "output": args.output,
        "frames": idx,
        "elapsed": round(elapsed, 2),
        "sizeMB": round(os.path.getsize(args.output) / 1024 / 1024, 2),
    })


if __name__ == "__main__":
    main()
