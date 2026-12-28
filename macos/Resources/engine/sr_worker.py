#!/usr/bin/env python3
"""
VideoSR 本地 AI 超分引擎（CoreML Apple 神经网络引擎版）
- 模型权重均在 500MB 以内，使用 CoreML ANE / GPU 硬件加速，无需 PyTorch
- ffmpeg 管道解码原始帧 -> CoreML 瓦片超分无缝拼贴 -> VideoToolbox 硬件编码 H.264 + 原音频
- 向 stdout 输出结构化 JSON 事件（进度 / 实时预览路径 / 完成），向 stderr 输出可读日志
"""
import argparse
from collections import deque
import hashlib
import json
import os
import queue
import re
import select
import subprocess
import sys
import tempfile
import time
import signal
from pathlib import Path

import numpy as np
from PIL import Image, ImageFilter, ImageOps
import threading
import coremltools as ct
from coremltools.models import MLModel
try:
    from coremltools.models.model import _MLModelProxy
except Exception:
    _MLModelProxy = None

SCRIPT_DIR = Path(__file__).resolve().parent
MODEL_DIR = Path(os.environ.get("VIDEOSR_MODEL_DIR", str(SCRIPT_DIR / "models_coreml")))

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
    try:
        p = subprocess.run([FFMPEG, "-hide_banner", "-i", path], capture_output=True, text=True, timeout=30)
    except subprocess.TimeoutExpired:
        raise RuntimeError("读取视频信息超时（30 秒未响应），源文件或解码器可能异常")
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


def measure_output_video(path: str):
    """读取成片真实容器帧率与实际写入帧数（解封装不逐帧解码，极快）"""
    fps = 0.0
    frames = 0
    try:
        info = probe_video(path)
        fps = float(info.get("fps") or 0.0)
    except Exception:
        pass
    try:
        p = subprocess.run([FFMPEG, "-hide_banner", "-i", path, "-map", "0:v:0", "-c", "copy", "-f", "null", "-"],
                           capture_output=True, text=True, timeout=60)
        m = list(re.finditer(r"frame=\s*(\d+)", p.stderr))
        if m:
            frames = int(m[-1].group(1))
    except Exception:
        pass
    return fps, frames


def read_exact_fast(stream, n: int, timeout_s: float = 30.0):
    """基于 select 可读等待读取精确字节：解码器彻底静默卡死超过 timeout_s 即抛超时，绝不无限阻塞在 read。"""
    fd = stream.fileno()
    chunks = []
    remaining = n
    deadline = time.time() + timeout_s
    while remaining > 0:
        rem = deadline - time.time()
        if rem <= 0:
            raise TimeoutError(f"解码器超过 {timeout_s:.0f} 秒未产出新帧（无字节可读），已中止防卡死")
        r, _, _ = select.select([fd], [], [], min(1.0, rem))
        if not r:
            continue
        chunk = os.read(fd, min(remaining, 262144))
        if not chunk:
            break
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def write_all_timed(pipe, data: bytes, timeout_s: float = 20.0):
    """非阻塞写编码器 stdin：编码器反压超过 timeout_s 吃不进数据即抛超时，杜绝进程互等死锁。"""
    fd = pipe.fileno()
    view = memoryview(data)
    off = 0
    deadline = time.time() + timeout_s
    os.set_blocking(fd, False)
    try:
        while off < len(view):
            rem = deadline - time.time()
            if rem <= 0:
                raise TimeoutError(f"编码器写入超过 {timeout_s:.0f} 秒未完成（编码器持续繁忙/反压卡死）")
            _, w, _ = select.select([], [fd], [], min(1.0, rem))
            if not w:
                continue
            try:
                n = os.write(fd, view[off:off + 262144])
                if n <= 0:
                    raise BrokenPipeError("编码器管道已关闭")
                off += n
            except BlockingIOError:
                continue
    finally:
        try:
            os.set_blocking(fd, True)
        except Exception:
            pass


# ---- 模型后端隔离与跨启动卡顿标记（借鉴常驻线程与投毒标记思想，ZHYRS 独立实现） ----
_SESSION_BAD_CU = set()
_SESSION_BAD_LOCK = threading.Lock()


def _watch_dir() -> Path:
    d = Path.home() / "Library" / "Caches" / "ZHYRS" / "watch"
    try:
        d.mkdir(parents=True, exist_ok=True)
        return d
    except Exception:
        d2 = Path(tempfile.gettempdir()) / "zhyrs_watch"
        d2.mkdir(parents=True, exist_ok=True)
        return d2


def _watch_file(model_path: str, cu: str) -> Path:
    h = hashlib.sha1(f"{model_path}|{cu}".encode("utf-8")).hexdigest()[:20]
    return _watch_dir() / f"{h}.json"


def _write_disk_mark(model_path: str, cu: str):
    try:
        wf = _watch_file(model_path, cu)
        tmp = wf.with_suffix(".tmp")
        tmp.write_text(json.dumps({"ts": time.time(), "model": Path(model_path).name, "cu": cu}), encoding="utf-8")
        os.replace(tmp, wf)
    except Exception:
        pass


def _clear_disk_mark(model_path: str, cu: str):
    try:
        wf = _watch_file(model_path, cu)
        if wf.exists():
            wf.unlink()
    except Exception:
        pass


def _consume_recent_disk_mark(model_path: str, cu: str) -> bool:
    try:
        wf = _watch_file(model_path, cu)
        if not wf.exists():
            return False
        data = json.loads(wf.read_text(encoding="utf-8"))
        wf.unlink()
        ts = float(data.get("ts", 0))
        now = time.time()
        return -60.0 <= (now - ts) < 86400.0
    except Exception:
        return False


class _SerialWorker:
    """专属常驻守护线程：每个后端模型只在自己的线程上加载与推理，超时后挂死线程不拖住新通道。"""

    def __init__(self, name: str):
        self.name = name
        self.q = queue.Queue()
        self.thread = threading.Thread(target=self._loop, name=name, daemon=True)
        self.thread.start()

    def _loop(self):
        while True:
            item = self.q.get()
            if item is None:
                return
            fn, box, ev = item
            try:
                box.append(fn())
            except BaseException as e:
                box.append(e)
            finally:
                ev.set()

    def call(self, fn, timeout: float):
        box, ev = [], threading.Event()
        self.q.put((fn, box, ev))
        if not ev.wait(timeout):
            raise TimeoutError(f"{self.name} 推理线程超过 {timeout:.0f} 秒未返回")
        r = box[0]
        if isinstance(r, BaseException):
            raise r
        return r


class _PredBackend:
    """单个独立 CoreML 计算后端：独占一条推理线程、一份模型实例与 MLState。"""

    def __init__(self, model_path: str, is_proxy: bool, cu_str: str, base_tile: int,
                 in_key_req: str, out_key_req: str, label: str):
        self.model_path = model_path
        self.is_proxy = is_proxy
        self.cu_str = cu_str
        self.base_tile = base_tile
        self.in_key_req = in_key_req
        self.out_key_req = out_key_req
        self.label = label
        self.worker = _SerialWorker(f"zhyrs-{cu_str.lower()}-{hashlib.md5(cu_str.encode()).hexdigest()[:4]}")
        self.model = None
        self.state = None
        self.loaded = False
        self.broken = False
        self.fail_count = 0
        self.in_key = in_key_req or "input"
        self.out_key = out_key_req or ""
        self.T = base_tile

    def _load_impl(self):
        if self.loaded and self.model is not None:
            return True
        if self.is_proxy:
            if _MLModelProxy is None:
                raise RuntimeError("coremltools 原生代理不可用，无法加载 .mlmodelc")
            self.model = _MLModelProxy(self.model_path, self.cu_str, "", {}, None)
            self.state = self.model.newState()
            self.in_key = self.in_key_req or "input"
            self.out_key = self.out_key_req or ""
            self.T = self.base_tile
        else:
            cu_enum = getattr(ct.ComputeUnit, self.cu_str)
            self.model = MLModel(self.model_path, compute_units=cu_enum)
            spec = self.model.get_spec()
            multi_in = [i for i in spec.description.input if i.type.WhichOneof("Type") == "multiArrayType"] or list(spec.description.input)
            self.in_key = self.in_key_req or multi_in[0].name
            multi_out = [o for o in spec.description.output if o.type.WhichOneof("Type") == "multiArrayType"] or list(spec.description.output)
            self.out_key = self.out_key_req or multi_out[0].name
            arr_shape = list(multi_in[0].type.multiArrayType.shape)
            if len(arr_shape) == 4 and arr_shape[2] > 0 and arr_shape[3] > 0:
                self.T = int(arr_shape[2])
        self.loaded = True
        return True

    def ensure_loaded(self, timeout_s: float = 120.0):
        if not self.loaded:
            self.worker.call(self._load_impl, timeout_s)
        return self.in_key, self.out_key, self.T

    def _infer_impl(self, t):
        if self.is_proxy:
            pred = self.model.predict({self.in_key: t}, self.state)
            out_val = pred[self.out_key] if (self.out_key and self.out_key in pred) else next(iter(pred.values()))
            res = np.asarray(out_val)
        else:
            res = np.asarray(self.model.predict({self.in_key: t})[self.out_key])
        # 在 nan_to_num 之前统计非有限值比例，防止硬件溢出被静默抹成黑块而不熔断
        with np.errstate(all="ignore"):
            bad = ~np.isfinite(res)
            bad_frac = float(bad.mean()) if res.size > 0 else 1.0
        return res, bad_frac

    def run_tile(self, t, timeout_s: float):
        return self.worker.call(lambda: self._infer_impl(t), timeout_s)


def _tile_output_ok(res, bad_frac: float) -> bool:
    if res is None or bad_frac > 0.5:
        return False
    if res.ndim == 4:
        return res.shape[0] >= 1 and res.shape[1] >= 3 and res.shape[2] >= 16 and res.shape[3] >= 16
    if res.ndim == 3:
        return res.shape[2] >= 3 and res.shape[0] >= 16 and res.shape[1] >= 16
    return False


class TiledSuperRes:
    """原生尺度模型输入 + 最少瓦片非重叠内部直写：模型输入短边≈目标短边/倍率，
    模型原生输出直接切分对应目标区间，无需整幅原生大图、无浮点重叠累加。
    内部具备三级后端超时熔断（主硬件 → 备用 GPU → 纯 CPU）与跨启动卡顿持久化标记。"""

    def __init__(self, model_path: str, scale: int, w: int, h: int, tile: int = 256, stride: int = 224,
                 use_gpu: bool = False, in_key: str = "", out_key: str = "",
                 target_w: int = 0, target_h: int = 0, cpu_only: bool = False):
        self.scale = scale
        self.T = tile
        self.w, self.h = w, h
        self.tw, self.th = (target_w or w * scale), (target_h or h * scale)
        self.model_path_str = str(model_path)
        self.is_proxy = str(model_path).endswith(".mlmodelc")

        if cpu_only:
            tier_plan = [("CPU_ONLY", "纯 CPU 稳定通道")]
        elif use_gpu:
            tier_plan = [("CPU_AND_GPU", "Metal GPU 加速通道"), ("ALL", "ANE/GPU 混合加速通道"), ("CPU_ONLY", "纯 CPU 稳定通道")]
        else:
            tier_plan = [("ALL", "Apple 神经网络引擎 (ANE) 通道"), ("CPU_AND_GPU", "Metal GPU 备用加速通道"), ("CPU_ONLY", "纯 CPU 稳定通道")]

        backends = []
        for cu, label in tier_plan:
            b = _PredBackend(str(model_path), self.is_proxy, cu, tile, in_key, out_key, label)
            backends.append(b)

        # 跨启动投毒标记 + 本次会话内已熔断后端过滤（不修改任何用户开关）
        skipped_notice = ""
        usable = []
        for b in backends:
            key_pair = (str(model_path), b.cu_str)
            with _SESSION_BAD_LOCK:
                in_session_bad = key_pair in _SESSION_BAD_CU
            if in_session_bad:
                b.broken = True
                continue
            if b.cu_str != "CPU_ONLY" and _consume_recent_disk_mark(str(model_path), b.cu_str):
                b.broken = True
                with _SESSION_BAD_LOCK:
                    _SESSION_BAD_CU.add(key_pair)
                skipped_notice = (f"[稳定保护] 检测到「{Path(model_path).name}」上次在 {b.label} 下推理超时未完成，"
                                  f"本次已自动绕开该硬件单元（不更改你的设置开关）")
                log(skipped_notice)
                continue
            usable.append(b)

        # 按顺序尝试加载可用后端（模型加载限时 120s，在各自专属线程上完成）
        self.primary_backend = None
        self.fallback_backends = []
        load_errs = []
        for idx, b in enumerate(usable):
            try:
                b.ensure_loaded(timeout_s=120.0)
                self.primary_backend = b
                self.fallback_backends = [x for x in usable[idx + 1:] if not x.broken]
                if idx > 0 and not skipped_notice:
                    log(f"[稳定保护] 首选硬件后端不可用，已自动切换至 {b.label} 继续")
                break
            except Exception as e:
                b.broken = True
                with _SESSION_BAD_LOCK:
                    _SESSION_BAD_CU.add((str(model_path), b.cu_str))
                _write_disk_mark(str(model_path), b.cu_str)
                load_errs.append(f"{b.label}: {e}")
                log(f"[稳定保护] {b.label} 加载失败或超时，切换下一后端… ({str(e)[:120]})")

        if self.primary_backend is None:
            # 若纯 CPU 也加载失败则明确报错
            raise RuntimeError("CoreML 模型在所有可用后端加载失败：" + " | ".join(load_errs[-3:]))

        self.in_key = self.primary_backend.in_key
        self.out_key = self.primary_backend.out_key
        tile = self.primary_backend.T
        self.T = tile
        self._last_good_label = self.primary_backend.label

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

    def _predict_tile_guarded(self, t):
        """单瓦片限时推理 + 三级后端熔断：只重算当前失败这一块，绝不拿已挂死后端逐帧白等。"""
        b = self.primary_backend
        if b is not None and not b.broken:
            timer = threading.Timer(12.0, _write_disk_mark, args=(self.model_path_str, b.cu_str))
            timer.daemon = True
            timer.start()
            ok = False
            res, bad_frac = None, 1.0
            timed_out = False
            err_str = ""
            try:
                res, bad_frac = b.run_tile(t, 20.0)
                ok = _tile_output_ok(res, bad_frac)
                if not ok:
                    err_str = "输出维度异常或存在大面积 NaN/Inf"
            except TimeoutError as te:
                timed_out = True
                err_str = str(te)
            except Exception as e:
                err_str = str(e)
            finally:
                timer.cancel()
                _clear_disk_mark(self.model_path_str, b.cu_str)

            if ok:
                b.fail_count = 0
                return res
            if timed_out or bad_frac > 0.5:
                b.broken = True
            else:
                b.fail_count += 1
                if b.fail_count >= 3:
                    b.broken = True
            if b.broken:
                _write_disk_mark(self.model_path_str, b.cu_str)
                with _SESSION_BAD_LOCK:
                    _SESSION_BAD_CU.add((self.model_path_str, b.cu_str))
                self.primary_backend = None
                log(f"[熔断保护] {b.label} 异常（{err_str[:100]}），已熔断并切换备用通道继续，不再向该后端投递")

        for fb in self.fallback_backends:
            if fb.broken:
                continue
            try:
                if not fb.loaded:
                    fb.ensure_loaded(timeout_s=120.0)
            except Exception as e:
                fb.broken = True
                log(f"[熔断保护] 备用后端 {fb.label} 加载失败/超时：{str(e)[:100]}")
                continue
            limit_s = 30.0 if fb.cu_str == "CPU_ONLY" else 25.0
            try:
                res, bad_frac = fb.run_tile(t, limit_s)
                if _tile_output_ok(res, bad_frac):
                    fb.fail_count = 0
                    if self._last_good_label != fb.label:
                        self._last_good_label = fb.label
                        log(f"[推理切换] 当前瓦片起使用「{fb.label}」推理，最终输出尺寸保持不变")
                    return res
                fb.fail_count += 1
            except TimeoutError as te:
                fb.broken = True
                log(f"[熔断保护] {fb.label} 超时（{str(te)[:80]}），切换下一级通道")
                continue
            except Exception as e:
                fb.fail_count += 1
                err_short = str(e)[:80]
            if fb.fail_count >= 3:
                fb.broken = True
                log(f"[熔断保护] {fb.label} 连续推理失败，已熔断")

        raise RuntimeError("所有推理后端（硬件加速 / 备用 GPU / 纯 CPU）均异常或超时，已安全中止避免永久卡死")

    def upscale_rgb_bytes(self, raw: bytes, on_progress=None):
        h, w, s = self.h, self.w, self.scale
        frame = np.frombuffer(raw, dtype=np.uint8).reshape(h, w, 3)
        chw = frame.astype(np.float32).transpose(2, 0, 1) / 255.0
        if self.pad_w > 0 or self.pad_h > 0:
            chw = np.pad(chw, ((0, 0), (0, self.pad_h), (0, self.pad_w)), mode="reflect")

        out_u8 = np.empty((self.th, self.tw, 3), dtype=np.uint8)
        tiles_total = self.tile_count
        done_tiles = 0
        for ys in self.ysegs:
            y, sy0, sy1, oy0, oy1 = ys
            for xs in self.xsegs:
                x, sx0, sx1, ox0, ox1 = xs
                t = np.ascontiguousarray(chw[:, y:y + self.T, x:x + self.T][None, ...])
                res = self._predict_tile_guarded(t)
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
            done_tiles += len(self.xsegs)
            if on_progress is not None:
                try:
                    on_progress(done_tiles, tiles_total)
                except Exception:
                    pass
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
    ap.add_argument("--mode", choices=["video", "image", "interp", "combo"], default="video")
    ap.add_argument("--out-mult", type=float, default=0.0)
    ap.add_argument("--factor", type=int, default=2)
    ap.add_argument("--target-fps", type=float, default=0.0)
    ap.add_argument("--motion-pct", type=float, default=100.0)
    ap.add_argument("--model-profile", type=int, default=1)
    ap.add_argument("--cpu-only", action="store_true")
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
    if args.mode == "interp":
        run_interp(args, out_dir)
        return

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

    if args.mode == "image":
        run_image(args, out_dir, model_path, mconf)
        return
    if args.mode == "combo":
        run_combo(args, out_dir, model_path, mconf)
        return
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
    load_done_v = threading.Event()
    def _load_tick_v():
        sec = 0
        while not load_done_v.is_set():
            if load_done_v.wait(3.0):
                break
            sec += 3
            emit({"type": "progress", "frame": 0, "total": total_frames, "fps": 0, "frameMs": 0,
                  "percent": round(min(4.0, 0.5 + sec * 0.05), 2), "eta": 0,
                  "elapsed": round(time.time() - t_start, 1),
                  "stage": f"正在加载并编译 CoreML 模型 · 已等待 {sec}s"})
    _ltv = threading.Thread(target=_load_tick_v, daemon=True)
    _ltv.start()
    try:
        tiler = TiledSuperRes(str(model_path), scale, mw, mh, mconf["tile"], mconf["stride"], use_gpu=use_gpu, in_key=args.in_key, out_key=args.out_key, target_w=sw, target_h=sh, cpu_only=getattr(args, 'cpu_only', False))
    finally:
        load_done_v.set()
        _ltv.join(timeout=1.0)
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

    # 解码器与编码器 stderr 各自独立守护线程持续排空：防止 64KB 管道写满把 ffmpeg 堵死
    dec_err_tail = deque(maxlen=30)
    enc_err_tail = deque(maxlen=40)
    def _drain_pipe(pstream, tail):
        try:
            for ln in iter(pstream.readline, b""):
                if not ln:
                    break
                tail.append(ln.decode("utf-8", errors="ignore").rstrip())
        except Exception:
            pass
    threading.Thread(target=_drain_pipe, args=(dec.stderr, dec_err_tail), daemon=True).start()
    threading.Thread(target=_drain_pipe, args=(enc.stderr, enc_err_tail), daemon=True).start()

    frame_bytes = w * h * 3
    idx = 0
    stage = "AI 超分推理中"
    emit({"type": "stage", "stage": stage})

    try:
        while True:
            raw = read_exact_fast(dec.stdout, frame_bytes, timeout_s=30.0)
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
                for _rep in range(max(1, rep_times)):
                    write_all_timed(enc.stdin, out_rgb, timeout_s=20.0)
            except BrokenPipeError:
                raise RuntimeError("编码器异常退出 (BrokenPipe): " + " | ".join(list(enc_err_tail)[-8:])[-1500:])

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

        try:
            if enc.stdin and not enc.stdin.closed:
                enc.stdin.close()
        except BrokenPipeError:
            pass

        emit({"type": "stage", "stage": "正在封装音视频与 MP4 索引…"})
        emit({"type": "progress", "frame": idx, "total": max(idx, total_frames), "fps": 0, "frameMs": 0,
              "percent": 99.6, "eta": 0, "elapsed": round(time.time() - t_start, 1), "stage": "正在封装音视频与 MP4"})
        try:
            enc_ret = enc.wait(timeout=45)
        except subprocess.TimeoutExpired:
            raise RuntimeError("ffmpeg 收尾封装超过 45 秒未完成，已强制终止防止永久卡死")
        if enc_ret != 0:
            raise RuntimeError(f"ffmpeg 编码失败 (code={enc_ret}): " + " | ".join(list(enc_err_tail)[-8:])[-1500:] + " | " + " | ".join(list(dec_err_tail)[-4:]))

        if idx <= 0:
            raise RuntimeError("未解码出任何有效视频帧，已拒绝发布残缺成片")
        if not os.path.exists(args.output) or os.path.getsize(args.output) < 1024:
            raise RuntimeError("输出文件生成失败或体积异常")
        out_info = probe_video(args.output)
        if out_info["width"] != sw or out_info["height"] != sh:
            raise RuntimeError(f"成片分辨率校验失败：期望 {sw}×{sh}，实际 {out_info['width']}×{out_info['height']}，已拒绝交付残缺文件")
    finally:
        for pipe_obj in (dec.stdout, enc.stdin):
            try:
                if pipe_obj and not pipe_obj.closed:
                    pipe_obj.close()
            except Exception:
                pass
        for p_obj in (dec, enc):
            try:
                if p_obj.poll() is None:
                    p_obj.kill()
                    p_obj.wait(timeout=3)
            except Exception:
                pass
            try:
                if p_obj in _running_procs:
                    _running_procs.remove(p_obj)
            except Exception:
                pass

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


def run_image(args, out_dir: Path, model_path: Path, mconf: dict):
    t_start = time.time()
    emit({"type": "stage", "stage": "正在读取图片…"})
    im = ImageOps.exif_transpose(Image.open(args.input)).convert("RGB")
    w, h = im.size
    if w < 2 or h < 2:
        raise RuntimeError("图片尺寸无效")
    scale = mconf["scale"]
    se = int(getattr(args, "out_short_edge", 0) or 0)
    mult = float(getattr(args, "out_mult", 0.0) or 0.0)
    if se > 0:
        f = se / float(min(w, h))
        sw, sh = max(1, int(round(w * f))), max(1, int(round(h * f)))
        ideal_in_se = max(32, int(round(se / float(scale))))
        in_se = min(min(w, h), ideal_in_se)
        fi = in_se / float(max(1, min(w, h)))
        mw, mh = max(2, int(round(w * fi))), max(2, int(round(h * fi)))
    elif mult > 0:
        f = mult / float(scale)
        sw, sh = max(1, int(round(w * mult))), max(1, int(round(h * mult)))
        fi = min(1.0, 1.0 / max(1e-4, f))
        mw, mh = max(2, int(round(w * fi))), max(2, int(round(h * fi)))
    else:
        sw, sh = w * scale, h * scale
        mw, mh = w, h
    big_note = ""
    if sw * sh > 16_000_000:
        big_note = f"（提示：输出约 {sw*sh/1e6:.0f}MP，尺寸较大耗时较久，按原设定输出）"
        log(f"[提示] {big_note}")
    emit({"type": "meta", "width": w, "height": h, "fps": 0.0, "duration": 0.0,
          "outWidth": sw, "outHeight": sh, "totalFrames": 1,
          "modelLabel": mconf["label"], "hasAudio": False})
    emit({"type": "progress", "frame": 0, "total": 1, "fps": 0, "percent": 8.0,
          "eta": 0, "elapsed": 0, "stage": "正在加载 CoreML 图片超分模型…" + big_note})

    use_gpu = bool(mconf.get("gpu", False)) and not getattr(args, "cpu_only", False)
    load_done = threading.Event()
    def _load_tick():
        sec = 0
        while not load_done.is_set():
            if load_done.wait(2.0):
                break
            sec += 2
            pct = min(13.0, 8.5 + sec * 0.22)
            emit({"type": "progress", "frame": 0, "total": 1, "fps": 0,
                  "percent": round(pct, 1), "eta": 0, "elapsed": round(time.time() - t_start, 1),
                  "stage": f"正在加载并编译 CoreML 图片模型（首次约 20–40 秒）· 已等待 {sec}s"})
    _lt = threading.Thread(target=_load_tick, daemon=True)
    _lt.start()
    try:
        tiler = TiledSuperRes(str(model_path), scale, mw, mh, mconf["tile"], mconf["stride"],
                              use_gpu=use_gpu, in_key=args.in_key, out_key=args.out_key,
                              target_w=sw, target_h=sh, cpu_only=getattr(args, "cpu_only", False))
    finally:
        load_done.set()
        _lt.join(timeout=1.0)
    log(f"[图片超分] 原图 {w}x{h} → 输出 {sw}x{sh}（模型输入 {mw}x{mh}，{tiler.tile_count} 瓦片，模型 {mconf['label']}）")

    model_img = im.resize((mw, mh), Image.Resampling.BICUBIC) if (mw, mh) != (w, h) else im
    t0 = time.time()
    last_emit = [0.0]
    def on_tiles(done, total):
        now = time.time()
        if now - last_emit[0] > 0.15 or done >= total:
            last_emit[0] = now
            pct = min(92.0, 15.0 + 77.0 * done / max(1, total))
            emit({"type": "progress", "frame": done, "total": total, "fps": 0,
                  "percent": round(pct, 1), "eta": 0,
                  "elapsed": round(time.time() - t_start, 1),
                  "stage": f"图片 AI 超分推理中 · {done}/{total} 行瓦片"})

    model_rgb, t_done, t_tot = tiler.upscale_rgb_bytes(model_img.tobytes(), on_progress=on_tiles)
    sr_full_img = Image.frombytes("RGB", (sw, sh), model_rgb)
    emit({"type": "progress", "frame": 1, "total": 1, "fps": 0, "percent": 94.0, "eta": 0,
          "elapsed": round(time.time() - t_start, 1), "stage": "正在进行锐度柔化与无损 PNG 编码…"})
    s_soft = min(0.85, max(0.0, args.softening))
    if s_soft > 0.001:
        blur_img = sr_full_img.filter(ImageFilter.GaussianBlur(radius=1.05))
        src_up = im.resize((sw, sh), Image.Resampling.BICUBIC)
        wb, wo = 0.8 * s_soft, 0.35 * s_soft
        mix_aux = Image.blend(blur_img, src_up, wo / (wb + wo))
        out_img = Image.blend(mix_aux, sr_full_img, 1.0 - (wb + wo))
    else:
        out_img = sr_full_img

    out_img.save(args.output, format="PNG", compress_level=3)
    raw0 = im.tobytes()
    po, ps, pco, pcs = save_previews(raw0, w, h, out_img.tobytes(), sw, sh, 1, out_dir)
    emit({"type": "preview", "frame": 1, "orig": po, "sr": ps, "cropOrig": pco, "cropSr": pcs})
    elapsed = round(time.time() - t_start, 2)
    emit({"type": "done", "output": args.output, "frames": 1, "elapsed": elapsed,
          "sizeMB": round(os.path.getsize(args.output) / 1024.0 / 1024.0, 2),
          "outWidth": sw, "outHeight": sh, "outFps": 0})
    log(f"[图片超分完成] {sw}x{sh} 无损 PNG，耗时 {elapsed}s")


def _grab_jpg(src: str, at_sec: float, out_jpg: str, max_w: int = 960):
    cmd = [FFMPEG, "-y", "-v", "error", "-ss", f"{max(0.0, at_sec):.3f}", "-i", src,
           "-frames:v", "1", "-vf", f"scale='min({max_w},iw)':-2", "-q:v", "3", out_jpg]
    subprocess.run(cmd, timeout=20, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def _gray_is_dup(ref: np.ndarray, cur: np.ndarray) -> bool:
    """内置抽帧判定：亮度差 + 显著变化像素占比 + 微位移对齐测试（抗编码噪点、不误杀慢运动）"""
    diff = np.abs(ref - cur)
    mean0 = float(diff.mean())
    chg = float((diff > 12).mean())
    if mean0 >= 3.2 or chg >= 0.06:
        return False
    if mean0 < 1.25 and chg < 0.025:
        return True
    h, w = ref.shape
    best_shift = float("inf")
    for dy, dx in ((-2, 0), (2, 0), (0, -2), (0, 2)):
        ya0, ya1 = max(0, -dy), min(h, h - dy)
        xa0, xa1 = max(0, -dx), min(w, w - dx)
        sd = float(np.abs(ref[ya0:ya1, xa0:xa1] - cur[ya0 + dy:ya1 + dy, xa0 + dx:xa1 + dx]).mean())
        if sd < best_shift:
            best_shift = sd
    return best_shift > mean0 * 0.86


def _build_uniform_runs(unique_src_idx, unique_pts, base_fps: float, span_dur: float):
    """把按原始时间戳分布的唯一画面映射到严格均匀 base_fps 时间槽位，返回 [(源帧序号, 重复次数), ...]。
    运动段每个唯一画面恰好出现一次；静止段按真实时长填满对应槽位（画面一致，minterpolate 不会形变）。"""
    from bisect import bisect_right
    if not unique_src_idx or span_dur <= 0 or base_fps <= 0:
        return []
    t0 = unique_pts[0]
    rel = [p - t0 for p in unique_pts]
    n_slots = max(1, int(round(span_dur * base_fps)))
    tol = 0.30 / base_fps
    plan = []
    last_src = -1
    for j in range(n_slots):
        tj = j / base_fps
        k = bisect_right(rel, tj + tol) - 1
        if k < 0:
            k = 0
        src = unique_src_idx[k]
        if src == last_src and plan:
            plan[-1][1] += 1
        else:
            plan.append([src, 1])
            last_src = src
    return [(a, b) for a, b in plan]


def scan_unique_frames(input_path: str, max_duration: float, src_fps: float):
    """轻量预扫（160×90 灰度）：纯抽重，返回 (unique_src_idx, unique_pts, scanned_total, span_seconds, base_fps, eff_dur_hint)"""
    import statistics
    sw, sh = 160, 90
    frame_bytes = sw * sh
    cmd = [FFMPEG, "-v", "info"]
    if max_duration > 0:
        cmd += ["-t", f"{max_duration:.3f}"]
    cmd += ["-i", input_path, "-an", "-sn", "-dn",
            "-vf", f"scale={sw}:{sh}:flags=area,format=gray,showinfo",
            "-fps_mode", "passthrough", "-f", "rawvideo", "pipe:1"]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=frame_bytes * 16)
    _running_procs.append(proc)
    pts_lines = []
    pts_re = re.compile(r"pts_time:([0-9.]+)")
    def _parse_err():
        try:
            for ln in iter(proc.stderr.readline, b""):
                if not ln:
                    break
                m = pts_re.search(ln.decode("utf-8", errors="ignore"))
                if m:
                    pts_lines.append(float(m.group(1)))
        except Exception:
            pass
    et = threading.Thread(target=_parse_err, daemon=True)
    et.start()

    unique_src_idx = []
    unique_pts = []
    ref = None
    n = 0
    try:
        while True:
            raw = read_exact_fast(proc.stdout, frame_bytes, timeout_s=30.0)
            if not raw or len(raw) < frame_bytes:
                break
            cur = np.frombuffer(raw, dtype=np.uint8).reshape(sh, sw).astype(np.float32)
            if ref is None or not _gray_is_dup(ref, cur):
                unique_src_idx.append(n)
                ref = cur
            n += 1
        proc.stdout.close()
        try:
            proc.wait(timeout=15)
        except subprocess.TimeoutExpired:
            proc.kill()
        et.join(timeout=3.0)
    finally:
        try:
            if proc.stderr:
                proc.stderr.close()
        except Exception:
            pass
        try:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3)
        except Exception:
            pass
        try:
            if proc in _running_procs:
                _running_procs.remove(proc)
        except Exception:
            pass

    # 为每个解码帧序号建立原始 PTS 表
    total_pts = pts_lines[:n] if len(pts_lines) >= n else None
    for uidx in unique_src_idx:
        if total_pts is not None and uidx < len(total_pts):
            unique_pts.append(total_pts[uidx])
        else:
            unique_pts.append(uidx / max(1.0, src_fps))
    unique_pts = [p for _, p in sorted(zip(unique_src_idx, unique_pts))]
    unique_src_idx.sort()

    # 用相邻唯一帧时间差的中位数（只看短间隔，排除长静止段）推算真实内容帧率并吸附标准帧率
    short_gaps = []
    for i in range(len(unique_pts) - 1):
        dt = unique_pts[i + 1] - unique_pts[i]
        if 1e-4 < dt < max(0.14, 3.5 / max(1.0, src_fps)):
            short_gaps.append(dt)
    # 3:2 等胶片下变换间隔呈 2/3 长短交替，取均值可抵消量化抖动还原真实 24/30fps 周期（中位数会偏向长档）
    med_dt = (sum(short_gaps) / len(short_gaps)) if short_gaps else (1.0 / max(1.0, src_fps))
    raw_fps = 1.0 / max(1e-4, med_dt)
    base_fps = max(2.0, min(120.0, round(raw_fps, 3)))
    for std_r in (12.0, 15.0, 23.976, 24.0, 25.0, 29.97, 30.0, 48.0, 50.0, 59.94, 60.0):
        if abs(raw_fps - std_r) / std_r <= 0.03:
            base_fps = std_r
            break

    last_frame_end = (float(n - 1) / max(1.0, src_fps) + med_dt) if n > 0 else 0.0
    span_seconds = (unique_pts[-1] - unique_pts[0] + med_dt) if unique_pts else last_frame_end
    if last_frame_end > span_seconds and (n - 1) / max(1.0, src_fps) - unique_pts[0] - (unique_pts[-1] - unique_pts[0] if unique_pts else 0) < 0.12:
        span_seconds = last_frame_end
    eff_hint = max(2.0, round(base_fps, 2))
    return unique_src_idx, unique_pts, n, span_seconds, base_fps, eff_hint


def run_combo(args, out_dir: Path, model_path: Path, mconf: dict):
    """一键补帧超分辨率：源帧逐帧 AI 超分到目标分辨率 -> 超分帧序列 minterpolate 光流补帧到目标帧率
    -> 单次 H.264 硬件编码 -> 无损封装原音轨。不产生中间超分视频，不二次有损压缩。"""
    t_start = time.time()
    emit({"type": "stage", "stage": "正在读取视频信息…"})
    info = probe_video(args.input)
    w, h, src_fps = info["width"], info["height"], info["fps"]
    scale = mconf["scale"]
    factor = max(2, min(4, int(args.factor)))
    tfps = float(args.target_fps or 0.0)
    out_fps = max(1.0, min(240.0, tfps if tfps > 0 else min(240.0, src_fps * factor)))
    if out_fps <= src_fps + 0.4 and tfps <= 0:
        boosted = min(240.0, max(src_fps * 2.0, out_fps * 2.0))
        log(f"[提示] 目标帧率 {out_fps:.1f}fps 不高于源帧率 {src_fps:.2f}fps，已自动提升至 {boosted:.1f}fps 避免原片直通无变化")
        out_fps = boosted
    is_pass = False

    if args.out_short_edge > 0:
        f = args.out_short_edge / max(1, min(w, h))
        sw = max(2, int(round(w * f)) & ~1)
        sh = max(2, int(round(h * f)) & ~1)
        ideal_in_se = max(32, int(round(args.out_short_edge / float(scale))))
        in_se = min(min(w, h), ideal_in_se)
        fi = in_se / float(max(1, min(w, h)))
        mw = max(2, int(round(w * fi)) & ~1)
        mh = max(2, int(round(h * fi)) & ~1)
    else:
        sw, sh = max(2, w * scale), max(2, h * scale)
        mw, mh = w, h

    # 只提示不限制：绝不因像素量自动缩小用户目标尺寸或报错拦截
    if sw * sh > 8_800_000:
        log(f"[提示] 目标输出分辨率较大（{sw}×{sh}），处理耗时与内存占用会明显增加，按你的设定继续执行")
    if out_fps > 120 and sw * sh > 4_000_000:
        log(f"[提示] 高分辨率（{sw}×{sh}）+ 高帧率（{out_fps:.0f}fps）组合渲染与光流计算耗时较长，可继续等待")

    dur = info["duration"]
    eff_dur = dur
    if args.max_duration > 0 and (dur <= 0 or args.max_duration < dur):
        eff_dur = args.max_duration
    est_src_frames = max(1, int(round(eff_dur * src_fps))) if eff_dur > 0 else 0
    est_out_frames = max(1, int(round(eff_dur * out_fps))) if eff_dur > 0 else 0

    emit({
        "type": "meta",
        "width": w, "height": h, "fps": src_fps, "duration": info["duration"],
        "outWidth": sw, "outHeight": sh,
        "totalFrames": max(1, est_out_frames), "modelLabel": mconf["label"],
        "hasAudio": info["hasAudio"],
    })
    log(f"[补帧超分] 原始 {w}x{h} @{src_fps:.2f}fps → AI超分 {sw}x{sh}（模型输入 {mw}x{mh}）→ 光流补帧目标 {out_fps:.2f}fps（单次编码）")

    use_gpu = bool(mconf.get("gpu", False))
    load_done = threading.Event()
    def _load_tick():
        sec = 0
        while not load_done.is_set():
            if load_done.wait(3.0):
                break
            sec += 3
            emit({"type": "progress", "frame": 0, "total": max(1, est_src_frames), "fps": 0, "frameMs": 0,
                  "percent": round(min(3.5, 0.4 + sec * 0.05), 2), "eta": 0,
                  "elapsed": round(time.time() - t_start, 1),
                  "stage": f"补帧超分 · 正在加载 CoreML 模型 · 已等待 {sec}s"})
    lt = threading.Thread(target=_load_tick, daemon=True)
    lt.start()
    try:
        tiler = TiledSuperRes(str(model_path), scale, mw, mh, mconf["tile"], mconf["stride"],
                              use_gpu=use_gpu, in_key=args.in_key, out_key=args.out_key,
                              target_w=sw, target_h=sh, cpu_only=getattr(args, "cpu_only", False))
    finally:
        load_done.set()
        lt.join(timeout=1.0)
    log(f"[模型加载] CoreML 模型就绪（每帧 {tiler.tile_count} 个 {tiler.T}×{tiler.T} 瓦片直写 {sw}×{sh}）")

    tmp_dir = Path(args.output).parent
    video_only = str(tmp_dir / ("combo_vonly_" + str(int(time.time() * 1000)) + ".mp4"))

    dec_cmd = [FFMPEG, "-v", "error"]
    if args.max_duration > 0:
        dec_cmd += ["-t", f"{args.max_duration:.3f}"]
    dec_cmd += ["-i", args.input, "-an", "-sn", "-dn",
                "-vf", "crop=trunc(iw/2)*2:trunc(ih/2)*2",
                "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]

    bitrate = max(10_000_000, min(80_000_000, int(sw * sh * min(out_fps, 120) * 0.13)))
    if is_pass:
        vf = f"scale={sw}:{sh}:flags=lanczos,format=yuv420p"
    else:
        mp = max(0, min(2, int(args.model_profile)))
        mci = [
            "mi_mode=mci:mc_mode=obmc:me_mode=bidir:me=epzs:mb_size=8:search_param=48:vsbmc=1",
            "mi_mode=mci:mc_mode=aobmc:me_mode=bidir:me=umh:mb_size=8:search_param=64:vsbmc=1",
            "mi_mode=mci:mc_mode=aobmc:me_mode=bidir:me=umh:mb_size=8:search_param=96:vsbmc=1",
        ][mp]
        cs = min(1.0, 1280.0 / float(max(1, max(sw, sh))))
        cw = max(64, (int(round(sw * cs)) & ~1))
        ch = max(64, (int(round(sh * cs)) & ~1))
        interp_part = f"minterpolate=fps={out_fps:.6f}:{mci}:scd=fdiff:scd_threshold=30"
        vf = (f"scale={cw}:{ch}:flags=bicubic,{interp_part},scale={sw}:{sh}:flags=lanczos,format=yuv420p"
              if (cw, ch) != (sw, sh) else f"{interp_part},format=yuv420p")

    emit({"type": "stage", "stage": "内置抽帧：正在检测重复帧…"})
    unique_src_idx, unique_pts, scanned_cnt, scan_span, det_base_fps, _ = scan_unique_frames(args.input, args.max_duration, src_fps)
    kept_cnt = len(unique_src_idx)
    dup_removed = max(0, scanned_cnt - kept_cnt)
    use_dedup = (not is_pass) and dup_removed >= max(2, int(scanned_cnt * 0.005)) and kept_cnt >= 2
    combo_in_fps = src_fps
    combo_emit_counts = {}
    if use_dedup:
        combo_in_fps = det_base_fps
        c_span = eff_dur if eff_dur > 0 else scan_span
        c_runs = _build_uniform_runs(unique_src_idx, unique_pts, combo_in_fps, c_span)
        for src_no, rep in c_runs:
            combo_emit_counts[src_no] = rep
        log(f"[内置抽帧] 预扫 {scanned_cnt} 帧，抽除重复帧 {dup_removed} 张（唯一画面 {kept_cnt} 张，有效源帧率约 {combo_in_fps:.2f}fps），仅对有效画面做 AI 超分并按真实时间轴补帧")
    else:
        log(f"[内置抽帧] 预扫 {scanned_cnt} 帧，无明显重复帧（候选 {dup_removed} 张），按原片直接超分补帧")

    enc_cmd = [FFMPEG, "-y", "-v", "warning",
               "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{sw}x{sh}", "-r", f"{combo_in_fps:.6f}", "-i", "pipe:0",
               "-an", "-sn", "-dn", "-vf", vf, "-r", f"{out_fps:.6f}", "-fps_mode", "cfr",
               "-c:v", "h264_videotoolbox", "-b:v", str(bitrate), "-pix_fmt", "yuv420p",
               "-tag:v", "avc1", "-movflags", "+faststart", video_only]

    dec = subprocess.Popen(dec_cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=10**7)
    _running_procs.append(dec)
    enc = subprocess.Popen(enc_cmd, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, bufsize=10**7)
    _running_procs.append(enc)

    dec_err_tail = deque(maxlen=30)
    enc_err_tail = deque(maxlen=40)
    def _drain_pipe(pstream, tail):
        try:
            for ln in iter(pstream.readline, b""):
                if not ln:
                    break
                tail.append(ln.decode("utf-8", errors="ignore").rstrip())
        except Exception:
            pass
    threading.Thread(target=_drain_pipe, args=(dec.stderr, dec_err_tail), daemon=True).start()
    threading.Thread(target=_drain_pipe, args=(enc.stderr, enc_err_tail), daemon=True).start()

    frame_bytes = w * h * 3
    idx = 0
    raw_no = 0
    ok_done = False
    s_soft = min(0.85, max(0.0, args.softening))
    emit({"type": "stage", "stage": f"AI 超分中（完成后光流补帧至 {out_fps:.0f}fps）"})

    try:
        while True:
            raw = read_exact_fast(dec.stdout, frame_bytes, timeout_s=30.0)
            if not raw or len(raw) < frame_bytes:
                break
            cur_no = raw_no
            raw_no += 1
            rep_times = 1
            if use_dedup:
                rep_times = combo_emit_counts.get(cur_no, 0)
                if rep_times <= 0:
                    continue
            t_f0 = time.time()
            frame_img = Image.frombytes("RGB", (w, h), raw)
            model_img = frame_img.resize((mw, mh), Image.Resampling.BILINEAR) if (mw, mh) != (w, h) else frame_img
            model_rgb, _, t_tot = tiler.upscale_rgb_bytes(model_img.tobytes())
            sr_full_img = Image.frombytes("RGB", (sw, sh), model_rgb)
            if s_soft > 0.001:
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
                write_all_timed(enc.stdin, out_rgb, timeout_s=20.0)
            except BrokenPipeError:
                raise RuntimeError("编码器异常退出 (BrokenPipe): " + " | ".join(list(enc_err_tail)[-8:])[-1500:])

            now = time.time()
            elapsed = now - t_start
            avg_fps = idx / elapsed if elapsed > 0 else 0
            eta = (est_src_frames - idx) / avg_fps if (est_src_frames > idx and avg_fps > 0) else 0

            if idx == 1 or idx % max(1, args.preview_interval) == 0:
                po, ps, pco, pcs = save_previews(raw, w, h, out_rgb, sw, sh, idx, out_dir)
                emit({"type": "preview", "frame": idx, "orig": po, "sr": ps, "cropOrig": pco, "cropSr": pcs})

            if idx == 1 or idx % 2 == 0:
                pct_now = min(94.5, idx * 94.5 / max(1, est_src_frames)) if est_src_frames > 0 else min(94.5, idx * 1.5)
                emit({
                    "type": "progress",
                    "frame": idx, "total": max(1, est_src_frames),
                    "fps": round(avg_fps, 2),
                    "frameMs": round((time.time() - t_f0) * 1000, 1),
                    "percent": round(pct_now, 1),
                    "eta": round(eta, 1), "elapsed": round(elapsed, 1),
                    "stage": f"AI 超分源帧中（成片补帧 {out_fps:.0f}fps）· 每帧 {t_tot} 瓦片",
                })
                if idx == 1 or idx % 10 == 0:
                    log(f"[补帧超分] 源帧 AI 超分 {idx}" + (f"/{est_src_frames}" if est_src_frames else "") +
                        f" | 本帧 {(time.time()-t_f0)*1000:.0f}ms（{t_tot} 瓦片）| 平均 {avg_fps:.2f} 帧/秒 | 预计剩余 {eta:.0f}s")

        try:
            if enc.stdin and not enc.stdin.closed:
                enc.stdin.close()
        except BrokenPipeError:
            pass

        emit({"type": "stage", "stage": f"正在光流插值至 {out_fps:.0f}fps 并编码收尾…"})
        emit({"type": "progress", "frame": idx, "total": max(idx, est_src_frames), "fps": 0, "frameMs": 0,
              "percent": 97.5, "eta": 0, "elapsed": round(time.time() - t_start, 1),
              "stage": "正在光流插值与编码收尾…"})
        try:
            enc_ret = enc.wait(timeout=90)
        except subprocess.TimeoutExpired:
            raise RuntimeError("光流插值编码收尾超过 90 秒未完成，已强制终止防止永久卡死")
        if enc_ret != 0:
            raise RuntimeError(f"ffmpeg 编码失败 (code={enc_ret}): " + " | ".join(list(enc_err_tail)[-8:])[-1500:] + " | " + " | ".join(list(dec_err_tail)[-4:]))

        if idx <= 0:
            raise RuntimeError("未解码出任何有效视频帧，已拒绝发布残缺成片")
        if not os.path.exists(video_only) or os.path.getsize(video_only) < 1024:
            raise RuntimeError("超分视频流生成失败或体积异常")
        vinfo = probe_video(video_only)
        if vinfo["width"] != sw or vinfo["height"] != sh:
            raise RuntimeError(f"成片分辨率校验失败：期望 {sw}×{sh}，实际 {vinfo['width']}×{vinfo['height']}")

        # 两段式无损合入原音轨（优先原编码直通 copy，不兼容再回退 AAC 192k）
        emit({"type": "stage", "stage": "正在无损合入原音轨…"})
        vdur = vinfo["duration"] if vinfo["duration"] > 0 else eff_dur
        muxed = False
        if info["hasAudio"]:
            for extra in (["-c:a", "copy"], ["-c:a", "aac", "-b:a", "192k"]):
                mc = [FFMPEG, "-y", "-hide_banner", "-loglevel", "error",
                      "-i", video_only, "-i", args.input, "-map", "0:v:0", "-map", "1:a?",
                      "-c:v", "copy", "-t", f"{vdur:.6f}"] + extra + ["-movflags", "+faststart", args.output]
                try:
                    r = subprocess.run(mc, capture_output=True, timeout=30)
                    if r.returncode == 0 and os.path.exists(args.output) and os.path.getsize(args.output) > 1024:
                        muxed = True
                        break
                except Exception:
                    pass
        if not muxed:
            import shutil
            shutil.copyfile(video_only, args.output)
        ok_done = True
    finally:
        for pipe_obj in (dec.stdout, enc.stdin):
            try:
                if pipe_obj and not pipe_obj.closed:
                    pipe_obj.close()
            except Exception:
                pass
        for p_obj in (dec, enc):
            try:
                if p_obj.poll() is None:
                    p_obj.kill()
                    p_obj.wait(timeout=3)
            except Exception:
                pass
            try:
                if p_obj in _running_procs:
                    _running_procs.remove(p_obj)
            except Exception:
                pass
        try:
            if os.path.exists(video_only):
                os.remove(video_only)
        except OSError:
            pass
        if not ok_done:
            try:
                if os.path.exists(args.output):
                    os.remove(args.output)
            except OSError:
                pass

    # 完成预览帧对比
    orig_jpg = str(out_dir / "combo_orig.jpg")
    sr_jpg = str(out_dir / "combo_sr.jpg")
    vdur_final = vdur if vdur > 0 else 1.0
    _grab_jpg(args.input, min(1.0, vdur_final * 0.25), orig_jpg)
    _grab_jpg(args.output, min(1.0, vdur_final * 0.25), sr_jpg)
    if os.path.exists(orig_jpg) and os.path.exists(sr_jpg):
        emit({"type": "preview", "frame": idx, "orig": orig_jpg, "sr": sr_jpg,
              "cropOrig": orig_jpg, "cropSr": sr_jpg})

    emit({"type": "stage", "stage": "封装完成"})
    elapsed = round(time.time() - t_start, 2)
    out_frames = max(idx, int(round(vdur_final * out_fps)))
    mfps, mframes = measure_output_video(args.output)
    real_fps = mfps if mfps > 0 else out_fps
    real_frames = mframes if mframes > 0 else out_frames
    dup_note = f"，已抽除重复帧 {dup_removed} 张（有效源约 {combo_in_fps:.1f}fps）" if (use_dedup and dup_removed > 0) else ""
    log(f"[补帧超分完成] 超分源帧 {idx} 帧，实测输出 {real_frames} 帧 @ {real_fps:.2f}fps（源 {src_fps:.2f}fps）{dup_note}，{sw}x{sh}，耗时 {elapsed}s，音轨={'已无损合入' if muxed else '无/纯画面'}")
    emit({"type": "done", "output": args.output, "frames": real_frames, "elapsed": elapsed,
          "sizeMB": round(os.path.getsize(args.output) / 1024.0 / 1024.0, 2),
          "outWidth": sw, "outHeight": sh, "outFps": real_fps, "srcFps": src_fps, "dupRemoved": dup_removed if use_dedup else 0, "effSrcFps": round(combo_in_fps, 2)})


def run_interp(args, out_dir: Path):
    t_start = time.time()
    emit({"type": "stage", "stage": "正在读取视频信息…"})
    info = probe_video(args.input)
    w, h, src_fps = info["width"], info["height"], info["fps"]
    factor = max(2, min(4, int(args.factor)))
    tfps = float(args.target_fps or 0.0)
    out_fps = max(1.0, min(240.0, tfps if tfps > 0 else min(240.0, src_fps * factor)))
    if out_fps <= src_fps + 0.4 and tfps <= 0:
        boosted = min(240.0, max(src_fps * 2.0, out_fps * 2.0))
        log(f"[提示] 目标帧率 {out_fps:.1f}fps 不高于源帧率 {src_fps:.2f}fps，已自动提升至 {boosted:.1f}fps 避免原片直通无变化")
        out_fps = boosted
    is_pass = False
    se = int(getattr(args, "out_short_edge", 0) or 0)
    if se > 0 and min(w, h) > se:
        f = se / float(min(w, h))
        outW, outH = max(2, (int(round(w * f)) & ~1)), max(2, (int(round(h * f)) & ~1))
    else:
        outW, outH = w, h
    dur = info["duration"]
    eff_dur = dur
    if args.max_duration > 0 and (dur <= 0 or args.max_duration < dur):
        eff_dur = args.max_duration
    total_est = max(1, int(round(eff_dur * out_fps))) if eff_dur > 0 else 0

    emit({"type": "meta", "width": w, "height": h, "fps": src_fps, "duration": dur,
          "outWidth": outW, "outHeight": outH, "totalFrames": total_est,
          "modelLabel": "光流运动补偿", "hasAudio": info["hasAudio"]})
    log(f"[补帧] 源 {w}x{h} @{src_fps:.2f}fps → 目标 {out_fps:.2f}fps ({outW}x{outH})，"
        + ("原帧直通" if is_pass else f"倍率 {factor}× / 定帧率参数 {tfps}"))

    tmp_dir = Path(args.output).parent
    video_only = str(tmp_dir / ("interp_vonly_" + str(int(time.time() * 1000)) + ".mp4"))
    bitrate = max(8_000_000, min(60_000_000, int(outW * outH * out_fps * 0.12)))

    if is_pass:
        vf = f"scale={outW}:{outH}:flags=bicubic,format=yuv420p"
    else:
        mp = max(0, min(2, int(args.model_profile)))
        mci = [
            "mi_mode=mci:mc_mode=obmc:me_mode=bidir:me=epzs:mb_size=8:search_param=48:vsbmc=1",
            "mi_mode=mci:mc_mode=aobmc:me_mode=bidir:me=umh:mb_size=8:search_param=64:vsbmc=1",
            "mi_mode=mci:mc_mode=aobmc:me_mode=bidir:me=umh:mb_size=8:search_param=96:vsbmc=1",
        ][mp]
        cs = min(1.0, 1280.0 / float(max(1, max(w, h))))
        cw = max(64, (int(round(w * cs)) & ~1))
        ch = max(64, (int(round(h * cs)) & ~1))
        interp_part = f"minterpolate=fps={out_fps:.6f}:{mci}:scd=fdiff:scd_threshold=30"
        vf = (f"scale={cw}:{ch}:flags=bicubic,{interp_part},scale={outW}:{outH}:flags=lanczos,format=yuv420p"
              if (cw, ch) != (outW, outH) else f"{interp_part},format=yuv420p")

    cmd = [FFMPEG, "-y", "-hide_banner", "-loglevel", "error"]
    if args.max_duration > 0:
        cmd += ["-t", f"{args.max_duration:.3f}"]
    cmd += ["-i", args.input, "-an", "-sn", "-dn", "-vf", vf, "-r", f"{out_fps:.6f}", "-fps_mode", "cfr",
            "-c:v", "h264_videotoolbox", "-b:v", str(bitrate), "-pix_fmt", "yuv420p",
            "-tag:v", "avc1", "-progress", "pipe:1", "-nostats", video_only]

    emit({"type": "stage", "stage": "内置抽帧：正在扫描并抽取重复帧…"})
    unique_src_idx, unique_pts, scanned_cnt, scan_span, base_fps, eff_hint = scan_unique_frames(args.input, args.max_duration, src_fps)
    kept_cnt = len(unique_src_idx)
    dup_removed = max(0, scanned_cnt - kept_cnt)
    use_dedup = (not is_pass) and dup_removed >= max(2, int(scanned_cnt * 0.005)) and kept_cnt >= 2
    feeder_err = []

    if use_dedup:
        # 目标帧率若等于原容器帧率（如 24in60 片源目标 60），且高于真实内容帧率，则按用户期望直接输出该目标帧率
        span_dur = eff_dur if eff_dur > 0 else scan_span
        plan_runs = _build_uniform_runs(unique_src_idx, unique_pts, base_fps, span_dur)
        expected_kept = sum(c for _, c in plan_runs)
        log(f"[内置抽帧] 共扫描 {scanned_cnt} 帧，抽除重复帧 {dup_removed} 张（唯一画面 {kept_cnt} 张），识别真实有效源帧率约 {base_fps:.2f}fps（原容器 {src_fps:.2f}fps）→ 按真实时间轴补至 {out_fps:.2f}fps")
        in_w, in_h = w & ~1, h & ~1
        enc_pipe_cmd = [FFMPEG, "-y", "-hide_banner", "-loglevel", "error",
                        "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{in_w}x{in_h}", "-r", f"{base_fps:.6f}", "-i", "pipe:0",
                        "-an", "-sn", "-dn", "-vf", vf, "-r", f"{out_fps:.6f}", "-fps_mode", "cfr",
                        "-c:v", "h264_videotoolbox", "-b:v", str(bitrate), "-pix_fmt", "yuv420p",
                        "-tag:v", "avc1", "-progress", "pipe:1", "-nostats", video_only]
        proc = subprocess.Popen(enc_pipe_cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
        _running_procs.append(proc)

        def _feed_kept():
            fb = in_w * in_h * 3
            dc = [FFMPEG, "-v", "error"]
            if args.max_duration > 0:
                dc += ["-t", f"{args.max_duration:.3f}"]
            dc += ["-i", args.input, "-an", "-sn", "-dn", "-vf", "crop=trunc(iw/2)*2:trunc(ih/2)*2",
                   "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]
            dp = subprocess.Popen(dc, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=fb * 2)
            _running_procs.append(dp)
            fno = 0
            r_idx = 0
            n_runs = len(plan_runs)
            try:
                while r_idx < n_runs:
                    raw = read_exact_fast(dp.stdout, fb, timeout_s=30.0)
                    if not raw or len(raw) < fb:
                        break
                    while r_idx < n_runs and plan_runs[r_idx][0] < fno:
                        r_idx += 1
                    if r_idx >= n_runs:
                        break
                    if plan_runs[r_idx][0] == fno:
                        rep = plan_runs[r_idx][1]
                        for _ in range(rep):
                            write_all_timed(proc.stdin, raw, timeout_s=25.0)
                        r_idx += 1
                    fno += 1
            except BrokenPipeError:
                if proc.poll() is None:
                    feeder_err.append("去重帧写入管道提前断开")
            except Exception as ex:
                feeder_err.append(str(ex))
            finally:
                try:
                    dp.stdout.close()
                except Exception:
                    pass
                try:
                    if dp.poll() is None:
                        dp.terminate()
                        dp.wait(timeout=5)
                except Exception:
                    pass
                try:
                    if dp in _running_procs:
                        _running_procs.remove(dp)
                except Exception:
                    pass
                try:
                    if proc.stdin and not proc.stdin.closed:
                        proc.stdin.close()
                except Exception:
                    pass

        threading.Thread(target=_feed_kept, daemon=True).start()
    else:
        log(f"[内置抽帧] 已扫描 {scanned_cnt} 帧，未发现明显重复帧（候选 {dup_removed} 张），按原片时间轴直接光流插值")
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
    if not use_dedup:
        _running_procs.append(proc)
    last_beat = [time.time()]
    last_sec = [0.0]
    last_frame = [0]

    err_tail = []
    def drain_err():
        for ln in proc.stderr:
            last_beat[0] = time.time()
            err_tail.append(ln.strip())
            if len(err_tail) > 20:
                err_tail.pop(0)

    et = threading.Thread(target=drain_err, daemon=True)
    et.start()

    last_emit = 0.0
    try:
        while True:
            # select 非阻塞可读等待（1 秒一轮）：ffmpeg 完全静默卡死时看门狗依然能检查并触发
            rlist, _, _ = select.select([proc.stdout], [], [], 1.0)
            line = proc.stdout.readline() if rlist else None
            if line:
                last_beat[0] = time.time()
                ls = line.strip()
                if ls.startswith("out_time="):
                    v = ls.split("=", 1)[1]
                    try:
                        hh, mm, ss = v.split(":")
                        sec = int(hh) * 3600 + int(mm) * 60 + float(ss)
                        if sec >= 0:
                            last_sec[0] = sec
                    except Exception:
                        pass
                elif ls.startswith("frame="):
                    try:
                        last_frame[0] = int(ls.split("=", 1)[1].strip())
                    except Exception:
                        pass
                elif ls == "progress=end":
                    pass
            if proc.poll() is not None:
                for rest in proc.stdout:
                    pass
                break
            now = time.time()
            if now - last_beat[0] > 45.0:
                proc.kill()
                raise RuntimeError("补帧编码超过 45 秒无进展，已自动终止防卡死（可调低画质档重试）")
            if proc.poll() is None and now - last_beat[0] > 25.0 and last_frame[0] == 0:
                proc.kill()
                raise RuntimeError("补帧首帧超过 25 秒未产出（编码器未响应），已自动终止防卡死")
            if now - last_emit > 0.3:
                last_emit = now
                done_f = max(last_frame[0], int(last_sec[0] * out_fps))
                pct = min(97.0, last_sec[0] / eff_dur * 97.0) if eff_dur > 0 else 20.0
                el = now - t_start
                fps_v = done_f / el if el > 0.1 else 0
                emit({"type": "progress", "frame": done_f, "total": max(done_f, total_est),
                      "fps": round(fps_v, 2), "percent": round(pct, 1), "eta": 0,
                      "elapsed": round(el, 1), "stage": "原帧直通处理中" if is_pass else "目标帧率插值计算中"})
            if not rlist:
                time.sleep(0.05)
    finally:
        try:
            proc.stdout.close()
        except Exception:
            pass
        try:
            if proc.stderr:
                proc.stderr.close()
        except Exception:
            pass
        if proc.poll() is None:
            proc.kill()
            try:
                proc.wait(timeout=3)
            except Exception:
                pass
        try:
            if proc in _running_procs:
                _running_procs.remove(proc)
        except Exception:
            pass

    if feeder_err:
        raise RuntimeError("去重帧读取失败：" + feeder_err[0])
    if proc.returncode != 0 or not os.path.exists(video_only) or os.path.getsize(video_only) < 1024:
        raise RuntimeError(f"补帧视频编码失败（退出码 {proc.returncode}）：" + " | ".join(err_tail[-6:]))

    vinfo = probe_video(video_only)
    vdur = vinfo["duration"] if vinfo["duration"] > 0 else eff_dur
    emit({"type": "stage", "stage": "正在无损合入原音轨…"})
    emit({"type": "progress", "frame": last_frame[0], "total": max(1, last_frame[0]),
          "fps": 0, "percent": 98.5, "eta": 0, "elapsed": round(time.time() - t_start, 1),
          "stage": "正在无损合入原音轨…"})
    muxed = False
    if info["hasAudio"]:
        for extra in (["-c:a", "copy"], ["-c:a", "aac", "-b:a", "192k"]):
            mc = [FFMPEG, "-y", "-hide_banner", "-loglevel", "error",
                  "-i", video_only, "-i", args.input, "-map", "0:v:0", "-map", "1:a?",
                  "-c:v", "copy", "-t", f"{vdur:.6f}"] + extra + ["-movflags", "+faststart", args.output]
            try:
                r = subprocess.run(mc, capture_output=True, timeout=30)
                if r.returncode == 0 and os.path.exists(args.output) and os.path.getsize(args.output) > 1024:
                    muxed = True
                    break
            except Exception:
                pass
    if not muxed:
        import shutil
        shutil.copyfile(video_only, args.output)
        log("[提示] 已输出纯画面成片（音轨直封不适用）")
    try:
        os.remove(video_only)
    except OSError:
        pass

    # 完成预览帧：源与成片同位置截图对比
    orig_jpg = str(out_dir / "interp_orig.jpg")
    sr_jpg = str(out_dir / "interp_sr.jpg")
    _grab_jpg(args.input, min(1.0, vdur * 0.25), orig_jpg)
    _grab_jpg(args.output, min(1.0, vdur * 0.25), sr_jpg)
    if os.path.exists(orig_jpg) and os.path.exists(sr_jpg):
        emit({"type": "preview", "frame": max(1, last_frame[0]), "orig": orig_jpg, "sr": sr_jpg,
              "cropOrig": orig_jpg, "cropSr": sr_jpg})

    elapsed = round(time.time() - t_start, 2)
    out_frames = last_frame[0] or max(1, int(round(vdur * out_fps)))
    mfps, mframes = measure_output_video(args.output)
    real_fps = mfps if mfps > 0 else out_fps
    real_frames = mframes if mframes > 0 else out_frames
    dup_note = f"，已抽除重复帧 {dup_removed} 张（有效源 {base_fps:.2f}fps）" if (use_dedup and dup_removed > 0) else ""
    log(f"[补帧完成] 实测输出 {real_frames} 帧 @ {real_fps:.2f}fps（源 {src_fps:.2f}fps）{dup_note}，耗时 {elapsed}s，音轨={'已合入' if muxed else '无/纯画面'}")
    emit({"type": "done", "output": args.output, "frames": real_frames, "elapsed": elapsed,
          "sizeMB": round(os.path.getsize(args.output) / 1024.0 / 1024.0, 2),
          "outWidth": vinfo["width"], "outHeight": vinfo["height"], "outFps": real_fps, "srcFps": src_fps,
          "dupRemoved": dup_removed if use_dedup else 0, "effSrcFps": round(base_fps, 2) if use_dedup else src_fps})


if __name__ == "__main__":
    main()
