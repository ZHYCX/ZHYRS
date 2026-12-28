package com.videosr.app;

import android.content.ContentValues;
import android.content.Context;
import android.graphics.Bitmap;
import android.media.Image;
import android.media.ImageReader;
import android.media.MediaCodec;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.media.MediaMetadataRetriever;
import android.media.MediaMuxer;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.provider.MediaStore;
import android.util.Log;

import java.io.File;
import java.io.FileInputStream;
import java.io.OutputStream;
import java.nio.ByteBuffer;
import java.util.Locale;

/**
 * 一键补帧超分（组合引擎）：
 * 1) 逐源帧调用 AI 超分到目标分辨率（每个源帧只推理一次）；
 * 2) 在超分后的帧序列上做运动补偿插值到目标帧率（不产生中间超分视频，零二次有损压缩）；
 * 3) 全程仅编码一次 H.264，收尾用无损封装合入原音轨。
 * 沿用 1.3.1 稳定性保护：常驻推理线程 + GPU 投毒保护 + 独立编码取消检查 + 收尾硬超时 + 无进展熔断 + 失败清理临时文件。
 */
public class ComboProcessor {
    private static volatile boolean cancelFlag = false;
    public static void cancel() { cancelFlag = true; }
    public static boolean isCancelled() { return cancelFlag; }

    public static void run(final Context ctx, final File inputFile, final String displayBaseName,
                           final String modelBase, final int modelScale, final float softening, final boolean forceCpu,
                           final int outShortEdge, final int factor, final double targetFpsOverride,
                           final double maxDurationSec, final int modelProfile, final int motionPct,
                           final VideoProcessor.Callback cb) {
        cancelFlag = false;
        new Thread(() -> runInternal(ctx, inputFile, displayBaseName,
                modelBase, Math.max(1, modelScale), softening, forceCpu,
                outShortEdge, Math.max(1, Math.min(4, factor)), targetFpsOverride, maxDurationSec,
                Math.max(0, Math.min(2, modelProfile)), Math.max(0, Math.min(150, motionPct)), cb)).start();
    }

    private static void runInternal(Context ctx, File inputFile, String displayBaseName,
                                    String modelBase, int modelScale, float softening, boolean forceCpu,
                                    int targetShortEdge, int factor, double targetFpsOverride,
                                    double maxDurationSec, int modelProfile, int motionPct,
                                    VideoProcessor.Callback cb) {
        long tStart = System.currentTimeMillis();
        EngineGuards.AppCtx.set(ctx);
        final int mvBlock = modelProfile == 0 ? 24 : (modelProfile == 2 ? 12 : 16);
        final int mvSearch = modelProfile == 0 ? 64 : (modelProfile == 2 ? 120 : 88);

        MediaCodec decoder = null, encoder = null;
        ImageReader reader = null;
        GlEncoderSurface gl = null;
        FrameInterpProcessor.EncPump pump = null;
        MediaExtractor extractor = new MediaExtractor();
        File outFile = null;
        Uri galleryItem = null;
        boolean delivered = false;

        try {
            cb.onProgress(1, 0, 1, 0, 0, 0, "正在读取视频信息…");
            extractor.setDataSource(inputFile.getAbsolutePath());
            int vTrack = -1;
            MediaFormat vFmt = null;
            for (int i = 0; i < extractor.getTrackCount(); i++) {
                MediaFormat f = extractor.getTrackFormat(i);
                String mime = f.getString(MediaFormat.KEY_MIME);
                if (mime != null && mime.startsWith("video/")) { vTrack = i; vFmt = f; break; }
            }
            if (vTrack < 0) throw new Exception("未找到视频轨道");
            extractor.selectTrack(vTrack);

            MediaMetadataRetriever mmr = new MediaMetadataRetriever();
            mmr.setDataSource(inputFile.getAbsolutePath());
            int rot = 0;
            try { rot = Integer.parseInt(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)); } catch (Exception ignored) {}
            mmr.release();

            double fpsF = 30.0;
            try { fpsF = vFmt.getFloat(MediaFormat.KEY_FRAME_RATE); }
            catch (Exception e1) { try { fpsF = vFmt.getInteger(MediaFormat.KEY_FRAME_RATE); } catch (Exception ignored) {} }
            final double srcFps = fpsF >= 1 ? fpsF : 30.0;
            double outFpsCalc = targetFpsOverride > 0 ? Math.max(1.0, Math.min(240.0, targetFpsOverride))
                    : (factor <= 1 ? srcFps * 2.0 : Math.min(240.0, srcFps * factor));
            if (outFpsCalc <= srcFps + 0.4 && targetFpsOverride <= 0) outFpsCalc = Math.min(240.0, Math.max(srcFps * 2.0, outFpsCalc * 2.0));
            final double outFps = Math.min(240.0, outFpsCalc);
            final boolean isPass = false;

            int codedW = vFmt.getInteger(MediaFormat.KEY_WIDTH) & ~1;
            int codedH = vFmt.getInteger(MediaFormat.KEY_HEIGHT) & ~1;
            boolean r90 = (rot % 180) != 0;
            final int rw0 = (r90 ? codedH : codedW) & ~1, rh0 = (r90 ? codedW : codedH) & ~1;

            int modelW, modelH, outW, outH;
            if (targetShortEdge > 0) {
                double f = (double) targetShortEdge / Math.max(1, Math.min(rw0, rh0));
                outW = Math.max(2, ((int) Math.round(rw0 * f)) & ~1);
                outH = Math.max(2, ((int) Math.round(rh0 * f)) & ~1);
                double idealInSE = Math.max(32.0, Math.round((double) targetShortEdge / modelScale));
                double inSE = Math.min(Math.min(rw0, rh0), idealInSE);
                double fi = inSE / Math.max(1, Math.min(rw0, rh0));
                modelW = Math.max(2, ((int) Math.round(rw0 * fi)) & ~1);
                modelH = Math.max(2, ((int) Math.round(rh0 * fi)) & ~1);
            } else {
                outW = rw0 * modelScale; outH = rh0 * modelScale;
                modelW = rw0; modelH = rh0;
            }
            final int finalOutW = outW, finalOutH = outH;
            final int finalModelW = modelW, finalModelH = modelH;

            long durUs = vFmt.containsKey(MediaFormat.KEY_DURATION) ? vFmt.getLong(MediaFormat.KEY_DURATION) : 0;
            long maxUs = maxDurationSec > 0 ? (long) (maxDurationSec * 1_000_000L) : Long.MAX_VALUE;
            long effDurUs = durUs > 0 ? Math.min(durUs, maxUs) : maxUs;
            final int estSrcTotal = effDurUs != Long.MAX_VALUE ? Math.max(1, (int) Math.round(effDurUs * srcFps / 1_000_000.0)) : 0;
            final int estTotal = effDurUs != Long.MAX_VALUE ? Math.max(1, (int) Math.ceil(effDurUs * outFps / 1_000_000.0)) : 0;

            // 用户设定输出尺寸绝不自动缩小或报错拦截，仅给出非阻断提示
            if (outW * (double) outH > 8_800_000L) {
                cb.onLog(String.format(Locale.US, "提示：输出分辨率较大（%d×%d），处理耗时与内存占用会明显增加", outW, outH));
            }
            cb.onLog(String.format(Locale.US, "一键补帧超分：原始 %d×%d @ %.1ffps → 超分目标 %d×%d → 目标 %.1f fps（模型输入 %d×%d）",
                    rw0, rh0, srcFps, outW, outH, outFps, modelW, modelH));

            // 加载 AI 模型（与超分页同一套模型解析、GPU 投毒自动恢复与瓦片内存保护）
            File[] modelFiles = CustomModelStore.resolveFiles(ctx, modelBase);
            android.app.ActivityManager am = (android.app.ActivityManager) ctx.getSystemService(Context.ACTIVITY_SERVICE);
            boolean isEmu = Build.FINGERPRINT.contains("generic") || Build.FINGERPRINT.contains("emulator")
                    || Build.MODEL.contains("Emulator") || Build.HARDWARE.contains("ranchu") || Build.HARDWARE.contains("goldfish");
            boolean useGpu = !isEmu && !forceCpu;
            boolean gpuRecovered = useGpu && EngineGuards.GpuWatch.recover(SRNative.runWatchTagFor(modelFiles[1].getAbsolutePath()));
            if (gpuRecovered) {
                useGpu = false;
                cb.onLog("稳定保护：检测到该模型上次 GPU 推理未正常结束，本次自动使用稳定 CPU 完成（不更改你的加速设置开关）");
            }
            cb.onProgress(2, 0, 1, 0, 0, 0, "正在加载 AI 超分模型…");
            String backend = SRNative.initModel(modelFiles[0].getAbsolutePath(), modelFiles[1].getAbsolutePath(),
                    useGpu, "auto", modelScale);
            if (backend == null) throw new Exception("AI 超分模型加载失败");
            long usableMem = EngineGuards.MemGuard.usableBytes(ctx, true);
            int tileCap = EngineGuards.MemGuard.tileLimit(modelScale, usableMem);
            SRNative.setTileLimit(tileCap);
            cb.onLog("AI 模型就绪：" + backend + "，采用 " + tileCap + "×" + tileCap + " 动态瓦片（低内存占用）");

            // 只配置一次目标尺寸编码器（在超分后的帧序列上插帧并编码）
            outFile = new File(ctx.getCacheDir(), "combo_" + System.currentTimeMillis() + ".mp4");
            int encFpsInt = Math.max(15, Math.min(240, (int) Math.round(outFps)));
            int bitrate = (int) Math.min(50_000_000L, Math.max(8_000_000L, (long) (outW * (double) outH * outFps * 0.14)));
            VideoProcessor.EncoderPair ep = VideoProcessor.startSurfaceEncoder(outW, outH, encFpsInt, bitrate, encFpsInt, cb);
            encoder = ep.enc;
            gl = new GlEncoderSurface(ep.surf, outW, outH);
            pump = new FrameInterpProcessor.EncPump(encoder,
                    new MediaMuxer(outFile.getAbsolutePath(), MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4),
                    () -> cancelFlag);

            reader = ImageReader.newInstance(codedW, codedH, android.graphics.ImageFormat.YUV_420_888, 4);
            decoder = MediaCodec.createDecoderByType(vFmt.getString(MediaFormat.KEY_MIME));
            decoder.configure(vFmt, reader.getSurface(), null, 0);
            decoder.start();

            MediaCodec.BufferInfo decInfo = new MediaCodec.BufferInfo();
            boolean inputDone = false, decoderEos = false, eosSent = false;
            long firstPtsUs = -1, prevPtsUs = -1, lastDrawnNs = -1, lastDrawnPtsUs = 0;
            byte[] prevSr = null;
            byte[] lastModelIn = null;
            long lastUniquePtsUs = -1, lastDecPtsUs = -1;
            int dupDropped = 0;
            int outFrames = 0, srCount = 0;
            double nextT = 0;
            long eosSentAtMs = 0, lastBeatMs = System.currentTimeMillis();

            while (!pump.finished) {
                if (cancelFlag) throw new InterruptedException("已取消补帧超分");
                if (eosSent) {
                    if (eosSentAtMs == 0) eosSentAtMs = System.currentTimeMillis();
                    else if (System.currentTimeMillis() - eosSentAtMs > 25000) {
                        throw new Exception("编码器收尾超时（25 秒未收到结束标记），已自动中止");
                    }
                }
                long nowMs = System.currentTimeMillis();
                // 超分单帧可能数秒，首帧预热 240s、稳态单帧 90s 熔断（内部推理另有 180s 限时）
                long limitMs = srCount == 0 ? 240_000L : 90_000L;
                if (nowMs - lastBeatMs > limitMs) {
                    throw new Exception("流水线超过 " + (limitMs / 1000) + " 秒无新帧产出，已自动中止防卡死");
                }

                if (!inputDone) {
                    int inIdx = decoder.dequeueInputBuffer(50);
                    if (inIdx >= 0) {
                        ByteBuffer b = decoder.getInputBuffer(inIdx);
                        b.clear();
                        int n = extractor.readSampleData(b, 0);
                        long sUs = extractor.getSampleTime();
                        if (n < 0 || (maxDurationSec > 0 && sUs > maxDurationSec * 1_000_000L) || sUs < 0) {
                            decoder.queueInputBuffer(inIdx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                            inputDone = true;
                        } else {
                            decoder.queueInputBuffer(inIdx, 0, n, sUs, 0);
                            extractor.advance();
                        }
                    }
                }

                int outIdx = decoder.dequeueOutputBuffer(decInfo, 100_000);
                if (outIdx >= 0) {
                    boolean eos = (decInfo.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
                    if (decInfo.size > 0) {
                        decoder.releaseOutputBuffer(outIdx, true);
                        Image img = null;
                        for (int r = 0; r < 20 && img == null; r++) { img = reader.acquireLatestImage(); if (img == null) Thread.sleep(5); }
                        if (img != null) {
                            long ptsUs = decInfo.presentationTimeUs;
                            if (firstPtsUs < 0) firstPtsUs = ptsUs;
                            // 先取出模型输入尺寸的源 RGB 并立即关闭解码帧，避免超分耗时期间占住解码缓冲
                            byte[] modelInRgb = FrameInterpProcessor.yuvToOutRgb(img, finalModelW, finalModelH, rot);
                            img.close();

                            lastDecPtsUs = ptsUs;
                            boolean dropDup = !isPass && lastModelIn != null
                                    && (ptsUs - lastUniquePtsUs) > 0 && (ptsUs - lastUniquePtsUs) < 250_000L
                                    && FrameInterpProcessor.isDuplicateFrame(lastModelIn, modelInRgb, finalModelW, finalModelH);
                            if (dropDup) {
                                dupDropped++;
                            } else {
                                lastModelIn = modelInRgb; lastUniquePtsUs = ptsUs;
                                byte[] srRgb = SRNative.processVideoFrame(modelInRgb, finalModelW, finalModelH,
                                        finalModelW, finalModelH, finalOutW, finalOutH, softening);
                                if (srRgb == null || srRgb.length != finalOutW * finalOutH * 3) {
                                    cb.onLog("提示：第 " + (srCount + 1) + " 帧 AI 推理返回异常，本帧使用原图等比放大保底继续");
                                    srRgb = scaleRgbBilinear(modelInRgb, finalModelW, finalModelH, finalOutW, finalOutH);
                                }
                                srCount++;
                                lastBeatMs = System.currentTimeMillis();

                                // 预览（源图缩略图 + 超分后缩略图）
                                if (srCount == 1 || srCount % 2 == 0) {
                                    try {
                                        Bitmap p0 = FrameInterpProcessor.makeThumb(srRgb, finalOutW, finalOutH, 640);
                                        cb.onPreview(p0, p0, null, null, srCount, finalOutW, finalOutH);
                                    } catch (Throwable ignored) {}
                                }

                                if (prevSr != null) {
                                    double relA = (prevPtsUs - firstPtsUs) / 1_000_000.0;
                                    double relB = (ptsUs - firstPtsUs) / 1_000_000.0;
                                    if (relB <= relA) relB = relA + 1.0 / srcFps;
                                    double spanSec = Math.min(1.0, Math.max(1e-4, relB - relA));

                                    if (isPass) {
                                        long ptsNs = (long) Math.round(relA * 1_000_000_000L);
                                        if (ptsNs <= lastDrawnNs) ptsNs = lastDrawnNs + 100_000L;
                                        lastDrawnNs = ptsNs; lastDrawnPtsUs = ptsNs / 1000L;
                                        gl.drawFrame(prevSr, ptsNs);
                                        outFrames++;
                                        pump.pump(false);
                                    } else {
                                        float[] mvs = null;
                                        boolean mvReady = false;
                                        while (nextT < relB - 1e-6) {
                                            if (cancelFlag) throw new InterruptedException("已取消补帧超分");
                                            if (maxDurationSec > 0 && nextT >= maxDurationSec + 1e-6) break;
                                            double alpha = Math.max(0.0, Math.min(1.0, (nextT - relA) / spanSec));
                                            byte[] outFrame;
                                            float pd = FrameInterpProcessor.tinyMeanDiff(prevSr, srRgb, finalOutW, finalOutH);
                                            if (spanSec > 0.2 || alpha <= 0.001 || pd < 0.2f) outFrame = prevSr;
                                            else if (alpha >= 0.999) outFrame = srRgb;
                                            else if (pd > 65f) outFrame = alpha < 0.5 ? prevSr : srRgb;
                                            else {
                                                if (!mvReady) {
                                                    mvReady = true;
                                                    mvs = FrameInterpProcessor.estimateMotion(prevSr, srRgb, finalOutW, finalOutH, mvBlock, mvSearch);
                                                }
                                                outFrame = FrameInterpProcessor.blendMotion(prevSr, srRgb, finalOutW, finalOutH, alpha, mvs, mvBlock, motionPct / 100.0);
                                            }
                                            long ptsNs = (long) Math.round(nextT * 1_000_000_000L);
                                            if (ptsNs <= lastDrawnNs) ptsNs = lastDrawnNs + (long) (1e9 / Math.max(1.0, outFps) / 2.0);
                                            lastDrawnNs = ptsNs; lastDrawnPtsUs = ptsNs / 1000L;
                                            gl.drawFrame(outFrame, ptsNs);
                                            outFrames++;
                                            lastBeatMs = System.currentTimeMillis();
                                            pump.pump(false);
                                            nextT += 1.0 / Math.max(1.0, outFps);
                                        }
                                    }
                                }
                                prevSr = srRgb; prevPtsUs = ptsUs;

                                double pct = estTotal > 0 ? Math.min(96.5, outFrames * 96.5 / estTotal) : Math.min(96.5, srCount * 1.5);
                                double elapsed = (System.currentTimeMillis() - tStart) / 1000.0;
                                double speed = elapsed > 0 ? srCount / elapsed : 0;
                                double eta = speed > 0 && estSrcTotal > srCount ? (estSrcTotal - srCount) / speed : 0;
                                cb.onProgress(pct, srCount, Math.max(srCount, estSrcTotal), speed, eta, (long) elapsed,
                                        String.format(Locale.US, "AI超分+补帧中 · 源帧%d 输出%d", srCount, outFrames));
                            }
                        }
                    }
                    if (eos) decoderEos = true;
                }

                if (decoderEos && prevSr != null && !eosSent) {
                    // 尾部最后一帧写出（直通或与前一帧按目标帧率铺满剩余时间）
                    double relLast = (Math.max(prevPtsUs, lastDecPtsUs) - firstPtsUs) / 1_000_000.0;
                    long endLimitNs = (long) ((maxDurationSec > 0 ? maxDurationSec : relLast + 1.0 / srcFps) * 1_000_000_000L);
                    while (nextT <= relLast + 1e-6) {
                        if (cancelFlag) throw new InterruptedException("已取消补帧超分");
                        long ptsNs = (long) Math.round(nextT * 1_000_000_000L);
                        if (ptsNs >= endLimitNs) break;
                        if (ptsNs <= lastDrawnNs) ptsNs = lastDrawnNs + (long) (1e9 / Math.max(1.0, outFps));
                        lastDrawnNs = ptsNs; lastDrawnPtsUs = ptsNs / 1000L;
                        gl.drawFrame(prevSr, ptsNs);
                        outFrames++;
                        if (maxDurationSec > 0 && ptsNs / 1e9 >= maxDurationSec) break;
                        nextT += 1.0 / outFps;
                        if (nextT > relLast + 1.0 / srcFps + 1e-4) break;
                    }
                    prevSr = null;
                    encoder.signalEndOfInputStream();
                    eosSent = true;
                    cb.onProgress(99.2, outFrames, Math.max(outFrames, estTotal), 0, 0, (System.currentTimeMillis() - tStart) / 1000, "正在封装视频流…");
                }
                if (decoderEos) { try { Thread.sleep(2); } catch (InterruptedException ignored) {} }
                pump.pump(false);
            }

            pump.stopMuxer();
            pump = null;
            extractor.release();

            if (outFile.length() >= 1024 && outFrames > 0) {
                cb.onProgress(99.6, outFrames, Math.max(outFrames, estTotal), 0, 0, (System.currentTimeMillis() - tStart) / 1000, "正在无损合并原音轨…");
                long vDurLimitUs = lastDrawnPtsUs + (long) (1_000_000.0 / Math.max(1.0, outFps));
                FrameInterpProcessor.muxAudioLossless(inputFile, outFile, ctx.getCacheDir(), vDurLimitUs, cb);
            }
            if (outFile.length() < 1024 || outFrames == 0) throw new Exception("输出为空，已清理临时文件");

            cb.onProgress(99.8, outFrames, outFrames, 0, 0, (System.currentTimeMillis() - tStart) / 1000, "正在写入相册…");
            ContentValues v = new ContentValues();
            String tag = targetFpsOverride > 0 ? String.valueOf((int) Math.round(targetFpsOverride)) + "fps" : factor + "x";
            String fileName = displayBaseName + "_补帧超分" + tag + "_" + System.currentTimeMillis() + ".mp4";
            v.put(MediaStore.Video.Media.DISPLAY_NAME, fileName);
            v.put(MediaStore.Video.Media.MIME_TYPE, "video/mp4");
            if (Build.VERSION.SDK_INT >= 29) {
                v.put(MediaStore.Video.Media.RELATIVE_PATH, Environment.DIRECTORY_MOVIES + "/VideoSR");
                v.put(MediaStore.Video.Media.IS_PENDING, 1);
            }
            Uri collection = MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY);
            galleryItem = ctx.getContentResolver().insert(collection, v);
            if (galleryItem == null) throw new Exception("创建相册记录失败");
            try (OutputStream out = ctx.getContentResolver().openOutputStream(galleryItem, "w");
                 FileInputStream in = new FileInputStream(outFile)) {
                if (out == null) throw new Exception("无法写入相册文件");
                byte[] buf = new byte[262144]; int n;
                while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            }
            if (Build.VERSION.SDK_INT >= 29) {
                ContentValues d = new ContentValues(); d.put(MediaStore.Video.Media.IS_PENDING, 0);
                ctx.getContentResolver().update(galleryItem, d, null, null);
            }
            double sizeMB = outFile.length() / 1048576.0;
            outFile.delete();
            double elapsed = (System.currentTimeMillis() - tStart) / 1000.0;
            delivered = true;
            if (dupDropped > 0) cb.onLog(String.format(Locale.US, "内置抽帧：超分前已抽除重复帧 %d 张，仅对有效画面做 AI 超分并插值", dupDropped));
            cb.onLog(String.format(Locale.US, "全部完成！输出 %d 帧 @ %.1ffps，已保存到相册 Movies/VideoSR", outFrames, outFps));
            cb.onDone(galleryItem, "Movies/VideoSR/" + fileName, outFrames, elapsed, sizeMB);
        } catch (Throwable e) {
            Log.e("VideoSRApp", "补帧超分异常", e);
            boolean userCancel = e instanceof InterruptedException || (e.getMessage() != null && e.getMessage().contains("取消"));
            if (galleryItem != null && !delivered) {
                try { ctx.getContentResolver().delete(galleryItem, null, null); } catch (Throwable ignored) {}
            }
            cb.onError(userCancel ? "已取消补帧超分" : (e.getMessage() != null ? e.getMessage() : e.toString()));
        } finally {
            try { if (gl != null) gl.release(); } catch (Exception ignored) {}
            try { if (decoder != null) decoder.release(); } catch (Exception ignored) {}
            try { if (encoder != null) encoder.release(); } catch (Exception ignored) {}
            try { if (reader != null) reader.close(); } catch (Exception ignored) {}
            try { if (pump != null) pump.stopMuxer(); } catch (Exception ignored) {}
            try { extractor.release(); } catch (Exception ignored) {}
            try { if (!delivered && outFile != null && outFile.exists()) outFile.delete(); } catch (Exception ignored) {}
        }
    }

    private static byte[] scaleRgbBilinear(byte[] src, int sw, int sh, int dw, int dh) {
        byte[] dst = new byte[dw * dh * 3];
        if (src == null || src.length < sw * sh * 3) return dst;
        for (int y = 0; y < dh; y++) {
            float fy = (y + 0.5f) * sh / (float) dh - 0.5f;
            int y0 = Math.max(0, Math.min(sh - 1, (int) Math.floor(fy)));
            int y1 = Math.max(0, Math.min(sh - 1, y0 + 1));
            float wy = Math.max(0f, Math.min(1f, fy - y0));
            for (int x = 0; x < dw; x++) {
                float fx = (x + 0.5f) * sw / (float) dw - 0.5f;
                int x0 = Math.max(0, Math.min(sw - 1, (int) Math.floor(fx)));
                int x1 = Math.max(0, Math.min(sw - 1, x0 + 1));
                float wx = Math.max(0f, Math.min(1f, fx - x0));
                int p00 = (y0 * sw + x0) * 3, p10 = (y0 * sw + x1) * 3;
                int p01 = (y1 * sw + x0) * 3, p11 = (y1 * sw + x1) * 3;
                int o = (y * dw + x) * 3;
                for (int c = 0; c < 3; c++) {
                    float v0 = (src[p00 + c] & 0xff) * (1 - wx) + (src[p10 + c] & 0xff) * wx;
                    float v1 = (src[p01 + c] & 0xff) * (1 - wx) + (src[p11 + c] & 0xff) * wx;
                    dst[o + c] = (byte) Math.max(0, Math.min(255, Math.round(v0 * (1 - wy) + v1 * wy)));
                }
            }
        }
        return dst;
    }
}
