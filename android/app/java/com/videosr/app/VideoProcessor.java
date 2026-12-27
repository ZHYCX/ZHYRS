package com.videosr.app;

import android.content.ContentValues;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.ImageFormat;
import android.graphics.Rect;
import android.graphics.YuvImage;
import android.media.Image;
import android.media.ImageReader;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.media.MediaMetadataRetriever;
import android.media.MediaMuxer;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.provider.MediaStore;
import android.view.Surface;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.ByteBuffer;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;

public class VideoProcessor {
    public interface Callback {
        void onLog(String line);
        void onProgress(double percent, int done, int total, double fps, double etaSec, long elapsedSec, String stage);
        void onPreview(Bitmap orig, Bitmap sr, Bitmap cropOrig, Bitmap cropSr, int frameIdx, int outW, int outH);
        void onDone(Uri contentUri, String displayPath, int frames, double elapsedSec, double sizeMB);
        void onError(String message);
    }

    public static class CancelException extends Exception {
        public CancelException() { super("已取消"); }
    }

    public static String findVideoPath(Context ctx, Uri uri) throws Exception {
        // 复制到内部缓存，避免不同提供方 URI 权限/seek 兼容问题
        // 顺手清理超过 1 小时的旧临时副本，避免 cacheDir 无限堆积视频文件
        File[] olds = ctx.getCacheDir().listFiles((d, n) -> n.startsWith("input_"));
        if (olds != null) {
            long cutoff = System.currentTimeMillis() - 3600_000L;
            for (File o : olds) { if (o.lastModified() < cutoff) o.delete(); }
        }
        String name = "input_" + System.currentTimeMillis() + ".mp4";
        File dest = new File(ctx.getCacheDir(), name);
        try (InputStream in = ctx.getContentResolver().openInputStream(uri);
             OutputStream out = new FileOutputStream(dest)) {
            if (in == null) throw new Exception("无法读取所选视频");
            byte[] buf = new byte[256 * 1024];
            int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
        }
        return dest.getAbsolutePath();
    }

    private static volatile boolean runningCancel = false;

    public static void cancel() {
        runningCancel = true;
    }

    private static byte[] rotateRGB(byte[] rgb, int w, int h, int deg) {
        if (deg == 0) return rgb;
        byte[] out = new byte[rgb.length];
        if (deg == 90) {
            for (int y = 0; y < h; y++) {
                for (int x = 0; x < w; x++) {
                    int src = (y * w + x) * 3;
                    int dx = h - 1 - y;
                    int dy = x;
                    int dst = (dy * h + dx) * 3;
                    out[dst] = rgb[src]; out[dst + 1] = rgb[src + 1]; out[dst + 2] = rgb[src + 2];
                }
            }
        } else if (deg == 180) {
            for (int y = 0; y < h; y++) {
                for (int x = 0; x < w; x++) {
                    int src = (y * w + x) * 3;
                    int dst = ((h - 1 - y) * w + (w - 1 - x)) * 3;
                    out[dst] = rgb[src]; out[dst + 1] = rgb[src + 1]; out[dst + 2] = rgb[src + 2];
                }
            }
        } else if (deg == 270) {
            for (int y = 0; y < h; y++) {
                for (int x = 0; x < w; x++) {
                    int src = (y * w + x) * 3;
                    int dx = y;
                    int dy = w - 1 - x;
                    int dst = (dy * h + dx) * 3;
                    out[dst] = rgb[src]; out[dst + 1] = rgb[src + 1]; out[dst + 2] = rgb[src + 2];
                }
            }
        }
        return out;
    }

    // 预计算 YUV->RGB 查找表 + 整平面批量读取，避免逐像素 ByteBuffer.get() 的 JNI 边界开销
    private static final int[] TAB_RV = new int[256], TAB_GU = new int[256], TAB_GV = new int[256], TAB_BU = new int[256];
    static {
        for (int i = 0; i < 256; i++) {
            int uv = i - 128;
            TAB_RV[i] = (359 * uv) >> 8;
            TAB_GU[i] = (88 * uv) >> 8;
            TAB_GV[i] = (183 * uv) >> 8;
            TAB_BU[i] = (454 * uv) >> 8;
        }
    }

    private static byte[] yuvToRgb(Image image) {
        int w = image.getWidth();
        int h = image.getHeight();
        byte[] out = new byte[w * h * 3];
        Image.Plane yPlane = image.getPlanes()[0];
        Image.Plane uPlane = image.getPlanes()[1];
        Image.Plane vPlane = image.getPlanes()[2];
        int yRow = yPlane.getRowStride();
        int uRow = uPlane.getRowStride();
        int vRow = vPlane.getRowStride();
        int uPix = uPlane.getPixelStride();
        int vPix = vPlane.getPixelStride();
        byte[] yArr, uArr, vArr;
        try {
            ByteBuffer yb = yPlane.getBuffer().duplicate();
            ByteBuffer ub = uPlane.getBuffer().duplicate();
            ByteBuffer vb = vPlane.getBuffer().duplicate();
            yArr = new byte[yb.remaining()];
            uArr = new byte[ub.remaining()];
            vArr = new byte[vb.remaining()];
            yb.get(yArr); ub.get(uArr); vb.get(vArr);
            int pos = 0;
            for (int y = 0; y < h; y++) {
                int yRowOff = y * yRow;
                int uvRowOff = (y >> 1) * uRow;
                int uvVRowOff = (y >> 1) * vRow;
                for (int x = 0; x < w; x++) {
                    int yv = (yArr[yRowOff + x] & 0xff) - 16;
                    if (yv < 0) yv = 0;
                    int ui = uArr[uvRowOff + (x >> 1) * uPix] & 0xff;
                    int vi = vArr[uvVRowOff + (x >> 1) * vPix] & 0xff;
                    int r = yv + TAB_RV[vi];
                    int g = yv - TAB_GU[ui] - TAB_GV[vi];
                    int b = yv + TAB_BU[ui];
                    out[pos++] = (byte) (r < 0 ? 0 : (r > 255 ? 255 : r));
                    out[pos++] = (byte) (g < 0 ? 0 : (g > 255 ? 255 : g));
                    out[pos++] = (byte) (b < 0 ? 0 : (b > 255 ? 255 : b));
                }
            }
            return out;
        } catch (Throwable t) {
            // 回退逐字节读取，确保极端 stride 机型兼容
            ByteBuffer yBuf = yPlane.getBuffer(), uBuf = uPlane.getBuffer(), vBuf = vPlane.getBuffer();
            int pos = 0;
            for (int y = 0; y < h; y++) {
                for (int x = 0; x < w; x++) {
                    int yv = Math.max(0, (yBuf.get(y * yRow + x) & 0xff) - 16);
                    int u = (uBuf.get((y / 2) * uRow + (x / 2) * uPix) & 0xff) - 128;
                    int v = (vBuf.get((y / 2) * vRow + (x / 2) * vPix) & 0xff) - 128;
                    int r = Math.max(0, Math.min(255, yv + ((359 * v) >> 8)));
                    int g = Math.max(0, Math.min(255, yv - ((88 * u + 183 * v) >> 8)));
                    int b = Math.max(0, Math.min(255, yv + ((454 * u) >> 8)));
                    out[pos++] = (byte) r; out[pos++] = (byte) g; out[pos++] = (byte) b;
                }
            }
            return out;
        }
    }

    private static byte[] subRgb(byte[] src, int w, int x0, int y0, int cw, int ch) {
        int safeX = Math.max(0, Math.min(x0, w - 1));
        int safeY = Math.max(0, Math.min(y0, Math.max(0, src.length / (3 * Math.max(1, w)) - 1)));
        int maxRows = Math.max(1, src.length / (3 * Math.max(1, w)));
        int safeW = Math.max(1, Math.min(cw, w - safeX));
        int safeH = Math.max(1, Math.min(ch, maxRows - safeY));
        byte[] out = new byte[safeW * safeH * 3];
        for (int yy = 0; yy < safeH; yy++) {
            int from = ((safeY + yy) * w + safeX) * 3;
            int len = Math.min(safeW * 3, src.length - from);
            if (len > 0) System.arraycopy(src, from, out, yy * safeW * 3, len);
        }
        return out;
    }

    private static Bitmap bytesToBitmap(byte[] rgb, int w, int h) {
        Bitmap bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
        int[] colors = new int[w * h];
        for (int i = 0, p = 0; i < colors.length; i++, p += 3) {
            colors[i] = 0xff000000 | ((rgb[p] & 0xff) << 16) | ((rgb[p + 1] & 0xff) << 8) | (rgb[p + 2] & 0xff);
        }
        bmp.setPixels(colors, 0, w, 0, 0, w, h);
        return bmp;
    }

    private static Bitmap scaleMax(Bitmap bmp, int maxW, boolean filter) {
        if (bmp.getWidth() <= maxW) return bmp;
        int nh = Math.max(1, (int) Math.round(bmp.getHeight() * (double) maxW / bmp.getWidth()));
        Bitmap scaled = Bitmap.createScaledBitmap(bmp, maxW, nh, filter);
        bmp.recycle();
        return scaled;
    }

    private static Bitmap makePreview(byte[] rgb, int w, int h, int maxW) {
        if (w <= maxW) return bytesToBitmap(rgb, w, h);
        int tw = maxW, th = Math.max(2, (int) Math.round(h * (double) tw / w));
        int[] colors = new int[tw * th];
        for (int y = 0; y < th; y++) {
            int sy = Math.min(h - 1, (int) ((long) y * h / th));
            int rowOff = sy * w;
            int outRow = y * tw;
            for (int x = 0; x < tw; x++) {
                int p = (rowOff + (int) ((long) x * w / tw)) * 3;
                colors[outRow + x] = 0xff000000 | ((rgb[p] & 0xff) << 16) | ((rgb[p + 1] & 0xff) << 8) | (rgb[p + 2] & 0xff);
            }
        }
        return Bitmap.createBitmap(colors, tw, th, Bitmap.Config.ARGB_8888);
    }

    public static File currentInputFile = null;
    public static volatile boolean forceCpu = false;

    // 崩溃哨兵：任务开始时写标记文件，正常结束或异常捕获后删除；
    // 若发生原生崩溃（SIGSEGV 等），文件会残留，下次启动自动切换 CPU 稳定模式
    public static boolean hadUncleanRun(Context ctx) {
        try {
            File f = new File(ctx.getFilesDir(), "task_running.flag");
            if (f.exists()) { f.delete(); return true; }
        } catch (Exception ignored) {}
        return false;
    }
    private static void writeFlag(Context ctx) {
        try (java.io.FileOutputStream o = new java.io.FileOutputStream(new File(ctx.getFilesDir(), "task_running.flag"))) {
            o.write(1);
        } catch (Exception ignored) {}
    }
    private static void clearFlag(Context ctx) {
        try { new File(ctx.getFilesDir(), "task_running.flag").delete(); } catch (Exception ignored) {}
    }

    public static void run(Context ctx, File inputFile, String displayBaseName,
                           String modelBase, int scale, double maxDurationSec,
                           int targetShortEdge, float softening, Callback cb) {
        runningCancel = false;
        writeFlag(ctx);
        long tStart = System.currentTimeMillis();
        MediaCodec decoder = null;
        MediaCodec encoder = null;
        ImageReader reader = null;
        MediaExtractor extractor = null;
        MediaExtractor audioExtractor = null;
        MediaMuxer muxer = null;
        GlEncoderSurface glSurface = null;
        boolean muxerStarted = false;
        int videoTrack = -1;
        int audioTrack = -1;

        try {
            cb.onLog("正在读取视频信息…");
            MediaMetadataRetriever mmr = new MediaMetadataRetriever();
            mmr.setDataSource(inputFile.getAbsolutePath());
            String wStr = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH);
            String hStr = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT);
            String dStr = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION);
            String rotStr = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION);
            mmr.release();

            int codedW = wStr != null ? Integer.parseInt(wStr) : 640;
            int codedH = hStr != null ? Integer.parseInt(hStr) : 360;
            long durationMs = dStr != null ? Long.parseLong(dStr) : 0L;
            int fps = 30;
            int rotation = rotStr != null ? Integer.parseInt(rotStr) % 360 : 0;
            if (rotation < 0) rotation += 360;

            extractor = new MediaExtractor();
            extractor.setDataSource(inputFile.getAbsolutePath());
            int videoTrackIdx = -1;
            String mime = null;
            for (int i = 0; i < extractor.getTrackCount(); i++) {
                MediaFormat f = extractor.getTrackFormat(i);
                String m = f.getString(MediaFormat.KEY_MIME);
                if (m != null && m.startsWith("video/")) {
                    videoTrackIdx = i;
                    mime = m;
                    if (f.containsKey(MediaFormat.KEY_FRAME_RATE)) {
                        int rf = f.getInteger(MediaFormat.KEY_FRAME_RATE);
                        if (rf >= 1 && rf <= 120) fps = rf;
                    }
                    extractor.selectTrack(i);
                    break;
                }
            }
            if (videoTrackIdx < 0) throw new Exception("未找到视频轨道");

            final int cwEven = codedW & ~1;
            final int chEven = codedH & ~1;
            final int srcW = (rotation == 90 || rotation == 270) ? chEven : cwEven;
            final int srcH = (rotation == 90 || rotation == 270) ? cwEven : chEven;
            int outW = srcW * scale;
            int outH = srcH * scale;
            if (targetShortEdge > 0) {
                double minSide = Math.min(srcW, srcH);
                double f = targetShortEdge / minSide;
                outW = ((int) Math.round(srcW * f)) & ~1;
                outH = ((int) Math.round(srcH * f)) & ~1;
            }
            final int modelW, modelH;
            if (targetShortEdge > 0) {
                // 原生尺度模型输入：目标短边 / 模型倍率，且不超过源片短边（源片很小时不缩小）
                int idealIn = Math.max(32, (int) Math.round(targetShortEdge / (double) Math.max(1, scale)));
                int inSE = Math.min(Math.min(srcW, srcH), idealIn);
                double fi = inSE / (double) Math.max(1, Math.min(srcW, srcH));
                modelW = Math.max(2, ((int) Math.round(srcW * fi)) & ~1);
                modelH = Math.max(2, ((int) Math.round(srcH * fi)) & ~1);
            } else {
                modelW = srcW; modelH = srcH;
            }
            double effDurSec = durationMs / 1000.0;
            if (maxDurationSec > 0 && (effDurSec <= 0 || maxDurationSec < effDurSec)) effDurSec = maxDurationSec;
            int totalFrames = effDurSec > 0 ? Math.max(1, (int) Math.round(effDurSec * fps)) : 0;
            long maxTimeUs = maxDurationSec > 0 ? (long) (maxDurationSec * 1_000_000L) : Long.MAX_VALUE;

            cb.onLog(String.format(Locale.US, "输入 %d×%d → 模型输入 %d×%d（原生尺度提速）→ 目标输出 %d×%d @ %dfps，预计 %d 帧",
                    srcW, srcH, modelW, modelH, outW, outH, fps, totalFrames));

            // 音频轨道探测（用于 muxer 添加音轨）
            MediaFormat audioFormat = null;
            audioExtractor = new MediaExtractor();
            audioExtractor.setDataSource(inputFile.getAbsolutePath());
            int audioTrackIdx = -1;
            for (int i = 0; i < audioExtractor.getTrackCount(); i++) {
                MediaFormat f = audioExtractor.getTrackFormat(i);
                String m = f.getString(MediaFormat.KEY_MIME);
                if (m != null && m.startsWith("audio/")) {
                    audioTrackIdx = i;
                    audioFormat = f;
                    audioExtractor.selectTrack(i);
                    break;
                }
            }
            cb.onLog(audioFormat != null ? "检测到原视频音轨，完成后将直接无损封装进去" : "原视频无音轨，仅输出画面");

            // 加载 AI 模型（内置或外部导入）
            boolean isCustomModel = modelBase != null && modelBase.startsWith("custom:");
            cb.onLog(isCustomModel ? "正在加载外部导入模型…" : ("正在释放并加载内置模型 " + modelBase + "…"));
            File[] modelFiles = CustomModelStore.resolveFiles(ctx, modelBase);
            android.app.ActivityManager am = (android.app.ActivityManager) ctx.getSystemService(Context.ACTIVITY_SERVICE);
            if (am != null) {
                android.app.ActivityManager.MemoryInfo mi = new android.app.ActivityManager.MemoryInfo();
                am.getMemoryInfo(mi);
                cb.onLog("当前系统可用内存约 " + CustomModelStore.formatSize(mi.availMem));
            }
            boolean isEmu = Build.FINGERPRINT.contains("generic") || Build.FINGERPRINT.contains("emulator")
                    || Build.MODEL.contains("Emulator") || Build.HARDWARE.contains("ranchu") || Build.HARDWARE.contains("goldfish");
            boolean useGpu = !isEmu && !forceCpu;
            String inputName = "auto";
            cb.onLog("推理设备策略：" + (isEmu ? "检测到模拟器，使用 CPU 多线程避免虚拟显卡兼容问题" : (forceCpu ? "稳定 CPU 模式" : "真机启用 Vulkan GPU 加速（256 瓦片低显存）")));
            String backend = SRNative.initModel(
                    modelFiles[0].getAbsolutePath(),
                    modelFiles[1].getAbsolutePath(),
                    useGpu, inputName, scale);
            if (backend == null) throw new Exception("AI 模型加载失败");
            cb.onLog("AI 模型就绪！推理后端：" + backend + "，采用 256×256 瓦片逐块超分（低内存占用）");

            // 配置编码器（OpenGL Surface 输入）
            File outFile = new File(ctx.getCacheDir(), "output_" + System.currentTimeMillis() + ".mp4");
            int bitrate = (int) Math.min(50_000_000L, Math.max(6_000_000L, (long) (outW * (double) outH * fps * 0.15)));
            MediaFormat encFormat = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, outW, outH);
            encFormat.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
            encFormat.setInteger(MediaFormat.KEY_BIT_RATE, bitrate);
            encFormat.setInteger(MediaFormat.KEY_FRAME_RATE, fps);
            encFormat.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1);

            encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
            encoder.configure(encFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            Surface encInput = encoder.createInputSurface();
            glSurface = new GlEncoderSurface(encInput, outW, outH);
            encoder.start();

            muxer = new MediaMuxer(outFile.getAbsolutePath(), MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4);

            // 配置解码器
            reader = ImageReader.newInstance(codedW & ~1, codedH & ~1, ImageFormat.YUV_420_888, 4);
            decoder = MediaCodec.createDecoderByType(mime);
            decoder.configure(extractor.getTrackFormat(videoTrackIdx), reader.getSurface(), null, 0);
            decoder.start();

            cb.onLog("解码器与硬件编码器已启动，开始逐帧 AI 超分推理…");
            MediaCodec.BufferInfo decInfo = new MediaCodec.BufferInfo();
            MediaCodec.BufferInfo encInfo = new MediaCodec.BufferInfo();

            boolean inputDone = false;
            boolean decoderEos = false;
            boolean encoderDone = false;
            boolean eosSignaled = false;
            int frames = 0;
            long maxFramesLimit = maxDurationSec > 0 ? (long) Math.ceil(effDurSec * fps) + 1 : Long.MAX_VALUE;

            while (!encoderDone) {
                if (runningCancel) throw new CancelException();

                // 1) 喂解码输入
                if (!inputDone) {
                    int inIdx = decoder.dequeueInputBuffer(5000);
                    if (inIdx >= 0) {
                        ByteBuffer inBuf = decoder.getInputBuffer(inIdx);
                        inBuf.clear();
                        int n = extractor.readSampleData(inBuf, 0);
                        if (n < 0 || extractor.getSampleTime() > maxTimeUs) {
                            decoder.queueInputBuffer(inIdx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                            inputDone = true;
                        } else {
                            decoder.queueInputBuffer(inIdx, 0, n, extractor.getSampleTime(), 0);
                            extractor.advance();
                        }
                    }
                }

                // 2) 收解码输出并推理
                int outIdx = decoder.dequeueOutputBuffer(decInfo, 5000);
                if (outIdx >= 0) {
                    boolean isEos = (decInfo.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
                    if (decInfo.size > 0) {
                        decoder.releaseOutputBuffer(outIdx, true);
                        Image img = null;
                        for (int retry = 0; retry < 20; retry++) {
                            img = reader.acquireLatestImage();
                            if (img != null) break;
                            Thread.sleep(5);
                        }
                        if (img != null) {
                            byte[] rgb = yuvToRgb(img);
                            int cw = img.getWidth();
                            int ch = img.getHeight();
                            img.close();
                            // 以解码帧真实尺寸为准裁剪偶数，避免元数据缺失/不符时数组越界
                            int cropW = Math.min(cw, cwEven) & ~1;
                            int cropH = Math.min(ch, chEven) & ~1;
                            if (cw != cropW || ch != cropH) {
                                rgb = subRgb(rgb, cw, 0, 0, cropW, cropH);
                            }
                            int frameW = cropW, frameH = cropH;
                            if (rotation != 0) {
                                rgb = rotateRGB(rgb, cropW, cropH, rotation);
                                if (rotation == 90 || rotation == 270) { frameW = cropH; frameH = cropW; }
                            }

                            long tF = System.currentTimeMillis();
                            byte[] srRgb = SRNative.processVideoFrame(rgb, frameW, frameH, modelW, modelH, outW, outH, softening);
                            long frameMs = System.currentTimeMillis() - tF;
                            if (srRgb == null) throw new Exception("第 " + (frames + 1) + " 帧 AI 推理返回空");

                            frames++;
                            long ptsNs = (long) (frames * 1_000_000_000.0 / fps);
                            glSurface.drawFrame(srRgb, ptsNs);

                            double elapsedSec = (System.currentTimeMillis() - tStart) / 1000.0;
                            double avgFps = elapsedSec > 0 ? frames / elapsedSec : 0;
                            double eta = avgFps > 0 && totalFrames > 0 ? Math.max(0, (totalFrames - frames) / avgFps) : 0;
                            double pct = totalFrames > 0 ? Math.min(99.5, frames * 100.0 / totalFrames) : 0;
                            cb.onProgress(pct, frames, totalFrames, avgFps, eta, (long) elapsedSec, "AI 超分推理中 (" + frameMs + "ms/帧)");

                            if (frames == 1 || frames % 8 == 0 || (totalFrames > 0 && frames == totalFrames)) {
                                int ccw = Math.max(16, Math.min(240, frameW / 2));
                                int cch = Math.max(16, Math.min(180, frameH / 2));
                                int ccx = Math.max(0, (frameW - ccw) / 2);
                                int ccy = Math.max(0, (frameH - cch) / 2 - frameH / 10);
                                byte[] coBytes = subRgb(rgb, frameW, ccx, ccy, ccw, cch);
                                Bitmap cropO = bytesToBitmap(coBytes, ccw, cch);
                                double rw = (double) outW / Math.max(1, frameW), rh = (double) outH / Math.max(1, frameH);
                                int scx = Math.max(0, Math.min(outW - 1, (int) (ccx * rw)));
                                int scy = Math.max(0, Math.min(outH - 1, (int) (ccy * rh)));
                                int scw = Math.max(1, Math.min(outW - scx, (int) Math.round(ccw * rw)));
                                int sch = Math.max(1, Math.min(outH - scy, (int) Math.round(cch * rh)));
                                byte[] csBytes = subRgb(srRgb, outW, scx, scy, scw, sch);
                                Bitmap cropS = scaleMax(bytesToBitmap(csBytes, scw, sch), 360, true);
                                Bitmap cropOS = scaleMax(Bitmap.createScaledBitmap(cropO, scw, sch, true), 360, true);
                                cropO.recycle();
                                cb.onPreview(makePreview(rgb, frameW, frameH, 720),
                                        makePreview(srRgb, outW, outH, 720), cropOS, cropS, frames, outW, outH);
                            }
                            if (frames % 30 == 0 || frames == 1) {
                                cb.onLog(String.format(Locale.US, "第 %d/%d 帧完成 | 平均 %.1f 帧/秒 | 单帧推理 %dms | 预计剩余 %.0f 秒",
                                        frames, totalFrames, avgFps, frameMs, eta));
                            }

                            if ((maxDurationSec > 0 && (frames >= maxFramesLimit || (totalFrames > 0 && frames >= totalFrames))) || isEos) {
                                // 触发 EOS 编码
                                if (!eosSignaled) { encoder.signalEndOfInputStream(); eosSignaled = true; }
                                break;
                            }
                        }
                    } else {
                        decoder.releaseOutputBuffer(outIdx, false);
                    }
                    if (isEos) decoderEos = true;
                }

                // 3) 排空编码器输出到 muxer
                while (true) {
                    int eIdx = encoder.dequeueOutputBuffer(encInfo, 0);
                    if (eIdx == MediaCodec.INFO_TRY_AGAIN_LATER) break;
                    if (eIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        if (muxerStarted) throw new Exception("编码器格式二次变更");
                        videoTrack = muxer.addTrack(encoder.getOutputFormat());
                        if (audioFormat != null && audioTrackIdx >= 0) {
                            audioTrack = muxer.addTrack(audioFormat);
                        }
                        muxer.start();
                        muxerStarted = true;
                        cb.onLog("MP4 封装器已启动，写入超分视频流…");
                        continue;
                    }
                    if (eIdx < 0) continue;
                    ByteBuffer eBuf = encoder.getOutputBuffer(eIdx);
                    if ((encInfo.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) encInfo.size = 0;
                    if (encInfo.size > 0 && muxerStarted) {
                        muxer.writeSampleData(videoTrack, eBuf, encInfo);
                    }
                    encoder.releaseOutputBuffer(eIdx, false);
                    if ((encInfo.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                        encoderDone = true;
                        break;
                    }
                }

                if (decoderEos && frames > 0) {
                    if (!eosSignaled) { encoder.signalEndOfInputStream(); eosSignaled = true; }
                    // 再循环一轮排空剩余编码帧（30 秒超时兜底，防止编码器 EOS 不来导致永久卡进度）
                    long eosDrainDeadline = System.currentTimeMillis() + 30000;
                    while (!encoderDone) {
                        if (System.currentTimeMillis() > eosDrainDeadline) {
                            throw new Exception("编码器收尾排空超时（30 秒未完成），已中止避免任务卡死");
                        }
                        int eIdx = encoder.dequeueOutputBuffer(encInfo, 100000);
                        if (eIdx == MediaCodec.INFO_TRY_AGAIN_LATER) continue;
                        if (eIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                            if (!muxerStarted) {
                                videoTrack = muxer.addTrack(encoder.getOutputFormat());
                                if (audioFormat != null && audioTrackIdx >= 0) audioTrack = muxer.addTrack(audioFormat);
                                muxer.start();
                                muxerStarted = true;
                            }
                            continue;
                        }
                        if (eIdx < 0) continue;
                        ByteBuffer eBuf = encoder.getOutputBuffer(eIdx);
                        if ((encInfo.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) encInfo.size = 0;
                        if (encInfo.size > 0 && muxerStarted) muxer.writeSampleData(videoTrack, eBuf, encInfo);
                        encoder.releaseOutputBuffer(eIdx, false);
                        if ((encInfo.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) { encoderDone = true; break; }
                    }
                    break;
                }
            }

            // 确保最后阶段编码缓冲排空
            if (!encoderDone && muxerStarted) {
                cb.onProgress(99.4, frames, totalFrames, 0, 0, (System.currentTimeMillis() - tStart) / 1000, "正在排空编码器缓存…");
                if (!eosSignaled) { encoder.signalEndOfInputStream(); eosSignaled = true; }
                long drainEnd = System.currentTimeMillis() + 20000;
                while (!encoderDone && System.currentTimeMillis() < drainEnd) {
                    int eIdx = encoder.dequeueOutputBuffer(encInfo, 50000);
                    if (eIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) continue;
                    if (eIdx < 0) continue;
                    ByteBuffer eBuf = encoder.getOutputBuffer(eIdx);
                    if ((encInfo.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) encInfo.size = 0;
                    if (encInfo.size > 0 && muxerStarted) muxer.writeSampleData(videoTrack, eBuf, encInfo);
                    encoder.releaseOutputBuffer(eIdx, false);
                    if ((encInfo.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) { encoderDone = true; break; }
                }
            }

            cb.onProgress(99.6, frames, totalFrames, 0, 0, (System.currentTimeMillis() - tStart) / 1000, "正在写入音轨并封装…");
            cb.onLog("视频流封装完成，开始写入音轨…");

            if (muxerStarted && audioTrack >= 0 && audioExtractor != null) {
                audioExtractor.seekTo(0, MediaExtractor.SEEK_TO_PREVIOUS_SYNC);
                ByteBuffer aBuf = ByteBuffer.allocateDirect(256 * 1024);
                MediaCodec.BufferInfo aInfo = new MediaCodec.BufferInfo();
                long maxAudioPts = Long.MAX_VALUE;
                int aPktCount = 0;
                while (true) {
                    int n = audioExtractor.readSampleData(aBuf, 0);
                    if (n < 0) break;
                    long pts = audioExtractor.getSampleTime();
                    if (pts > maxTimeUs) break;
                    aInfo.set(0, n, pts, audioExtractor.getSampleFlags());
                    muxer.writeSampleData(audioTrack, aBuf, aInfo);
                    aPktCount++;
                    if (aPktCount % 128 == 0) {
                        cb.onProgress(99.7, frames, totalFrames, 0, 0, (System.currentTimeMillis() - tStart) / 1000, "正在写入音轨与封装…");
                    }
                    audioExtractor.advance();
                    maxAudioPts = pts;
                }
            }

            if (muxer != null && muxerStarted) {
                muxer.stop();
                muxer.release();
                muxer = null;
            }
            muxerStarted = false;

            if (decoder != null) { decoder.stop(); decoder.release(); decoder = null; }
            if (encoder != null) { encoder.stop(); encoder.release(); encoder = null; }

            cb.onLog("正在将成品写入相册 Movies/VideoSR …");
            double sizeMB = outFile.length() / 1024.0 / 1024.0;
            String timeStamp = new SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(new Date());
            String fileName = (displayBaseName != null ? displayBaseName : "video") + "_AI超分_" + outW + "x" + outH + "_" + timeStamp + ".mp4";

            ContentValues values = new ContentValues();
            values.put(MediaStore.Video.Media.DISPLAY_NAME, fileName);
            values.put(MediaStore.Video.Media.MIME_TYPE, "video/mp4");
            values.put(MediaStore.Video.Media.TITLE, fileName);
            values.put(MediaStore.Video.Media.DURATION, (long) (effDurSec * 1000));
            if (Build.VERSION.SDK_INT >= 29) {
                values.put(MediaStore.Video.Media.RELATIVE_PATH, Environment.DIRECTORY_MOVIES + "/VideoSR");
                values.put(MediaStore.Video.Media.IS_PENDING, 1);
            }
            Uri collection = MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY);
            Uri item = ctx.getContentResolver().insert(collection, values);
            if (item == null) throw new Exception("MediaStore 创建文件失败");
            try (InputStream in = new FileInputStream(outFile);
                 OutputStream out = ctx.getContentResolver().openOutputStream(item, "w")) {
                if (out == null) throw new Exception("无法写入相册文件");
                byte[] buf = new byte[262144];
                int n;
                while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            }
            if (Build.VERSION.SDK_INT >= 29) {
                ContentValues doneVals = new ContentValues();
                doneVals.put(MediaStore.Video.Media.IS_PENDING, 0);
                ctx.getContentResolver().update(item, doneVals, null, null);
            }

            outFile.delete();
            double elapsed = (System.currentTimeMillis() - tStart) / 1000.0;
            cb.onLog("全部完成！已保存到 相册/视频 与 文件管理/Movies/VideoSR 目录：" + fileName);
            cb.onDone(item, "Movies/VideoSR/" + fileName, frames, elapsed, sizeMB);

        } catch (CancelException ce) {
            cb.onLog("任务已被用户取消。");
            cb.onError("已取消任务");
        } catch (Throwable e) {
            android.util.Log.e("VideoSRApp", "VideoSR 处理异常堆栈", e);
            String msg = (e.getMessage() != null && !e.getMessage().isEmpty()) ? e.getMessage() : e.toString();
            cb.onLog("处理出错：" + msg);
            cb.onError(msg);
        } finally {
            try { if (decoder != null) { decoder.release(); } } catch (Exception ignored) {}
            try { if (encoder != null) { encoder.release(); } } catch (Exception ignored) {}
            try { if (reader != null) reader.close(); } catch (Exception ignored) {}
            try { if (extractor != null) extractor.release(); } catch (Exception ignored) {}
            try { if (audioExtractor != null) audioExtractor.release(); } catch (Exception ignored) {}
            try { if (muxer != null && muxerStarted) muxer.release(); } catch (Exception ignored) {}
            try { if (glSurface != null) glSurface.release(); } catch (Exception ignored) {}
            clearFlag(ctx);
        }
    }
}
