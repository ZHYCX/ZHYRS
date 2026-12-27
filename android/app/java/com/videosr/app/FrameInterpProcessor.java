package com.videosr.app;

import android.content.ContentValues;
import android.content.Context;
import android.graphics.Bitmap;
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
import android.util.Log;

import java.io.File;
import java.io.FileInputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.ByteBuffer;
import java.util.Locale;

/** 安卓 1–4× 视频补帧：亮度块匹配运动估计 + 双向运动插值 + MediaCodec 硬件编码 */
public class FrameInterpProcessor {
    private static volatile boolean cancelFlag = false;
    public static void cancel() { cancelFlag = true; }

    public static void run(final Context ctx, final File inputFile, final String displayBaseName,
                           final int factor, final double maxDurationSec, final int modelProfile, final int motionPct,
                           final double targetFpsOverride, final int targetShortEdge,
                           final VideoProcessor.Callback cb) {
        cancelFlag = false;
        final int f = Math.max(1, Math.min(4, factor));
        final int mp = Math.max(0, Math.min(2, modelProfile));
        final int mpct = Math.max(0, Math.min(150, motionPct));
        new Thread(() -> runInternal(ctx, inputFile, displayBaseName, f, maxDurationSec, mp, mpct, targetFpsOverride, targetShortEdge, cb)).start();
    }

    /** 封装器状态管理（单实例维护 started / track / 结束标记，绝不错乱） */
    static class EncPump {
        final MediaCodec encoder;
        final MediaMuxer muxer;
        final MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        private final java.util.concurrent.Callable<Boolean> cancelCheck;
        boolean started = false;
        boolean finished = false;
        int track = -1;

        EncPump(MediaCodec enc, MediaMuxer m) { this(enc, m, null); }
        EncPump(MediaCodec enc, MediaMuxer m, java.util.concurrent.Callable<Boolean> cc) {
            encoder = enc; muxer = m; cancelCheck = cc;
        }

        private boolean isCancelled() throws Exception {
            return cancelCheck != null ? Boolean.TRUE.equals(cancelCheck.call()) : cancelFlag;
        }

        void pump(boolean block) throws Exception {
            long pumpStart = System.currentTimeMillis();
            int burst = 0;
            while (!finished) {
                if (isCancelled()) throw new Exception("已取消补帧");
                if (block && System.currentTimeMillis() - pumpStart > 20000) {
                    throw new Exception("补帧编码器缓冲等待超时");
                }
                int idx = encoder.dequeueOutputBuffer(info, block ? 20000 : 0);
                if (idx == MediaCodec.INFO_TRY_AGAIN_LATER) {
                    if (!block) break;
                    if (System.currentTimeMillis() - pumpStart > 20000) throw new Exception("补帧编码器缓冲等待超时");
                    continue;
                }
                if (idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    if (started) throw new Exception("编码器格式二次变更");
                    track = muxer.addTrack(encoder.getOutputFormat());
                    muxer.start();
                    started = true;
                    continue;
                }
                if (idx < 0) continue;
                ByteBuffer buf = encoder.getOutputBuffer(idx);
                if ((info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) info.size = 0;
                if (info.size > 0 && started && track >= 0) {
                    muxer.writeSampleData(track, buf, info);
                }
                boolean eos = (info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
                encoder.releaseOutputBuffer(idx, false);
                if (eos) { finished = true; break; }
                if (!block && ++burst >= 32) break;
            }
        }

        void stopMuxer() {
            try { muxer.stop(); } catch (Exception ignored) {}
            try { muxer.release(); } catch (Exception ignored) {}
        }
    }

    private static void runInternal(Context ctx, File inputFile, String displayBaseName, int factor, double maxDurationSec, int modelProfile, int motionPct, double targetFpsOverride, int targetShortEdge, VideoProcessor.Callback cb) {
        long tStart = System.currentTimeMillis();
        final int mvBlock = modelProfile == 0 ? 24 : (modelProfile == 2 ? 12 : 16);
        final int mvSearch = modelProfile == 0 ? 10 : (modelProfile == 2 ? 18 : 12);
        MediaCodec decoder = null, encoder = null;
        ImageReader reader = null;
        GlEncoderSurface gl = null;
        EncPump pump = null;
        MediaExtractor extractor = new MediaExtractor();
        File outFile = null;
        boolean interpDelivered = false;
        try {
            cb.onLog("正在读取视频信息…");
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
            double srcFps = fpsF >= 1 ? fpsF : 30.0;
            double outFps = targetFpsOverride > 0 ? Math.max(1.0, Math.min(240.0, targetFpsOverride)) : (factor == 1 ? srcFps : Math.min(240.0, srcFps * factor));
            final boolean isPass = (targetFpsOverride <= 0 && factor == 1) || Math.abs(outFps - srcFps) < 0.4;
            int codedW = vFmt.getInteger(MediaFormat.KEY_WIDTH) & ~1;
            int codedH = vFmt.getInteger(MediaFormat.KEY_HEIGHT) & ~1;
            boolean r90 = (rot % 180) != 0;
            final int rw0 = (r90 ? codedH : codedW) & ~1, rh0 = (r90 ? codedW : codedH) & ~1;
            final double sOut = (targetShortEdge > 0 && Math.min(rw0, rh0) > targetShortEdge) ? (double) targetShortEdge / Math.min(rw0, rh0) : 1.0;
            final int outW = Math.max(2, ((int) Math.round(rw0 * sOut)) & ~1);
            final int outH = Math.max(2, ((int) Math.round(rh0 * sOut)) & ~1);
            if (outW * outH > 8_800_000) throw new Exception("补帧源视频分辨率过大，请改用较低画质档输出");

            long durUs = vFmt.containsKey(MediaFormat.KEY_DURATION) ? vFmt.getLong(MediaFormat.KEY_DURATION) : 0;
            long maxUs = maxDurationSec > 0 ? (long) (maxDurationSec * 1_000_000L) : Long.MAX_VALUE;
            long effDurUs = durUs > 0 ? Math.min(durUs, maxUs) : maxUs;
            int estTotal = effDurUs != Long.MAX_VALUE ? (int) Math.ceil(effDurUs * outFps / 1_000_000.0) : 0;

            cb.onLog(String.format(Locale.US, "补帧参数：%d×%d 原 %.1f fps → 目标 %.1f fps%s", outW, outH, srcFps, outFps, isPass ? "（原帧直通）" : "（按时间戳插值）"));

            outFile = new File(ctx.getCacheDir(), "interp_" + System.currentTimeMillis() + ".mp4");
            int encFpsInt = Math.max(15, Math.min(120, (int) Math.round(outFps))); // 编码器提示上限120，成片帧率由真实PTS驱动
            int bitrate = (int) Math.min(45_000_000L, Math.max(6_000_000L, (long) (outW * (double) outH * encFpsInt * 0.14)));
            VideoProcessor.EncoderPair ep = VideoProcessor.startSurfaceEncoder(outW, outH, outFps > 120 ? 120 : Math.max(1, (int) Math.round(outFps)), bitrate, encFpsInt, cb);
            encoder = ep.enc;
            gl = new GlEncoderSurface(ep.surf, outW, outH);
            pump = new EncPump(encoder, new MediaMuxer(outFile.getAbsolutePath(), MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4));

            reader = ImageReader.newInstance(codedW, codedH, android.graphics.ImageFormat.YUV_420_888, 4);
            decoder = MediaCodec.createDecoderByType(vFmt.getString(MediaFormat.KEY_MIME));
            decoder.configure(vFmt, reader.getSurface(), null, 0);
            decoder.start();

            MediaCodec.BufferInfo decInfo = new MediaCodec.BufferInfo();
            boolean inputDone = false, decoderEos = false, eosSent = false;
            long firstPtsUs = -1, prevPtsUs = -1, lastPtsUs = -1;
            byte[] prevRgb = null;
            int outFrames = 0, lastPrevCb = -100;
            double nextT = 0;
            long lastDrawnNs = -1, lastDrawnPtsUs = 0;
            long eosSentAtMs = 0;
            long lastOutBeatMs = System.currentTimeMillis();


            while (!pump.finished) {
                if (eosSent) {
                    if (eosSentAtMs == 0) eosSentAtMs = System.currentTimeMillis();
                    else if (System.currentTimeMillis() - eosSentAtMs > 25000) {
                        throw new Exception("补帧编码器收尾超时（25 秒未收到结束标记），已自动中止");
                    }
                }
                if (cancelFlag) throw new InterruptedException("已取消补帧");
                long nowMs = System.currentTimeMillis();
                // 全局无进展截止线：首帧前 45s（含初始化预热），稳态 30s（Java 运动估计大单帧亦有余量）
                if (nowMs - lastOutBeatMs > (outFrames == 0 ? 45000L : 30000L)) {
                    throw new Exception("补帧流水线超过 " + (outFrames == 0 ? 45 : 30) + " 秒无新帧产出，已自动中止防卡死");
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

                int outIdx = decoder.dequeueOutputBuffer(decInfo, 200_000);
                if (outIdx >= 0) {
                    boolean eos = (decInfo.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
                    if (decInfo.size > 0) {
                        decoder.releaseOutputBuffer(outIdx, true);
                        lastOutBeatMs = System.currentTimeMillis();
                        Image img = null;
                        for (int r = 0; r < 20 && img == null; r++) { img = reader.acquireLatestImage(); if (img == null) Thread.sleep(5); }
                        if (img != null) {
                            byte[] rgb = yuvToOutRgb(img, outW, outH, rot);
                            img.close();
                            long ptsUs = decInfo.presentationTimeUs;
                            if (firstPtsUs < 0) firstPtsUs = ptsUs;

                            if (prevRgb != null) {
                                double relA = (prevPtsUs - firstPtsUs) / 1_000_000.0;
                                double relB = (ptsUs - firstPtsUs) / 1_000_000.0;
                                if (relB <= relA) relB = relA + 1.0 / srcFps;
                                double spanSec = Math.min(1.0, Math.max(1e-4, relB - relA));

                                if (isPass) {
                                    long ptsNs = (long) Math.round(relA * 1_000_000_000L);
                                    if (ptsNs <= lastDrawnNs) ptsNs = lastDrawnNs + 100_000L;
                                    lastDrawnNs = ptsNs; lastDrawnPtsUs = ptsNs / 1000L;
                                    gl.drawFrame(prevRgb, ptsNs);
                                    outFrames++;
                                    pump.pump(false);
                                } else {
                                    int[] mvs = null;
                                    boolean mvReady = false;
                                    while (nextT < relB - 1e-6) {
                                        if (cancelFlag) { cb.onError("已取消补帧"); return; }
                                        if (maxDurationSec > 0 && nextT >= maxDurationSec + 1e-6) break;
                                        double alpha = Math.max(0.0, Math.min(1.0, (nextT - relA) / spanSec));
                                        byte[] outFrame;
                                        if (alpha <= 0.001) outFrame = prevRgb;
                                        else if (alpha >= 0.999) outFrame = rgb;
                                        else {
                                            if (!mvReady) {
                                                mvReady = true;
                                                mvs = tinyMeanDiff(prevRgb, rgb, outW, outH) < 1.5f ? null : estimateMotion(prevRgb, outW, outH, mvBlock, mvSearch);
                                            }
                                            outFrame = blendMotion(prevRgb, rgb, outW, outH, alpha, mvs, mvBlock, motionPct / 100.0);
                                        }
                                        long ptsNs = (long) Math.round(nextT * 1_000_000_000L);
                                        if (ptsNs <= lastDrawnNs) ptsNs = lastDrawnNs + (long) (1e9 / Math.max(1.0, outFps) / 2.0);
                                        lastDrawnNs = ptsNs; lastDrawnPtsUs = ptsNs / 1000L;
                                        gl.drawFrame(outFrame, ptsNs);
                                        outFrames++;
                                        pump.pump(false);
                                        nextT += 1.0 / outFps;
                                        if (outFrames % 4 == 0) {
                                            double el = (System.currentTimeMillis() - tStart) / 1000.0;
                                            double fpsO = el > 0 ? outFrames / el : 0;
                                            double pct = estTotal > 0 ? Math.min(99.0, outFrames * 100.0 / estTotal) : 0;
                                            cb.onProgress(pct, outFrames, estTotal, fpsO, 0, (long) el, "目标帧率插值计算中");
                                        }
                                        if (outFrames - lastPrevCb >= 8) {
                                            lastPrevCb = outFrames;
                                            cb.onPreview(makeThumb(outFrame, outW, outH, 640), null, null, null, outFrames, outW, outH);
                                        }
                                    }
                                    if (isPass || outFrames == 0) continue;
                                }
                            }
                            prevRgb = rgb;
                            prevPtsUs = ptsUs;
                            lastPtsUs = ptsUs;
                        }
                    } else {
                        decoder.releaseOutputBuffer(outIdx, false);
                    }
                    if (eos) decoderEos = true;
                } else if (decoderEos) {
                    // 排空解码尾部没有 size 的帧
                }

                if (decoderEos && !eosSent) {
                    if (prevRgb != null && lastPtsUs >= firstPtsUs) {
                        // 写出最后一帧保持时长完整
                        long finNs = (long) Math.round((lastPtsUs - firstPtsUs + 1000000.0 / outFps) * 1000L);
                        if (finNs <= lastDrawnNs) finNs = lastDrawnNs + Math.max(100_000L, (long) (1e9 / outFps));
                        lastDrawnNs = finNs; lastDrawnPtsUs = finNs / 1000L;
                        gl.drawFrame(prevRgb, finNs);
                        outFrames++;
                        prevRgb = null;
                    }
                    encoder.signalEndOfInputStream();
                    eosSent = true;
                    cb.onProgress(99.3, outFrames, estTotal, 0, 0, (System.currentTimeMillis() - tStart) / 1000, "正在封装补帧成片…");
                }
                if (decoderEos) {
                    try { Thread.sleep(2); } catch (InterruptedException ignored) {}
                }
                pump.pump(false);
            }
            cb.onProgress(99.7, outFrames, estTotal, 0, 0, (System.currentTimeMillis() - tStart) / 1000, "视频流封装完成，正在生成文件…");

            pump.stopMuxer();
            pump = null;
            extractor.release();

            if (outFile.length() >= 1024 && outFrames > 0) {
                cb.onProgress(99.5, outFrames, estTotal, 0, 0, (System.currentTimeMillis() - tStart) / 1000, "正在无损合并原音轨…");
                long vDurLimitUs = lastDrawnPtsUs + (long) (1_000_000.0 / Math.max(1.0, outFps));
                muxAudioLossless(inputFile, outFile, ctx.getCacheDir(), vDurLimitUs, cb);
            }

            if (outFile.length() < 1024 || outFrames == 0) throw new Exception("补帧输出为空");

            cb.onProgress(99, outFrames, estTotal, 0, 0, (System.currentTimeMillis() - tStart) / 1000, "正在写入相册…");
            ContentValues v = new ContentValues();
            String fileName = displayBaseName + (targetFpsOverride > 0 ? "_补帧" + (int) Math.round(targetFpsOverride) + "fps_" : "_补帧" + factor + "x_") + System.currentTimeMillis() + ".mp4";
            v.put(MediaStore.Video.Media.DISPLAY_NAME, fileName);
            v.put(MediaStore.Video.Media.MIME_TYPE, "video/mp4");
            if (Build.VERSION.SDK_INT >= 29) {
                v.put(MediaStore.Video.Media.RELATIVE_PATH, Environment.DIRECTORY_MOVIES + "/VideoSR");
                v.put(MediaStore.Video.Media.IS_PENDING, 1);
            }
            Uri collection = MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY);
            Uri item = ctx.getContentResolver().insert(collection, v);
            if (item == null) throw new Exception("创建相册记录失败");
            try (OutputStream out = ctx.getContentResolver().openOutputStream(item, "w");
                 FileInputStream in = new FileInputStream(outFile)) {
                if (out == null) throw new Exception("无法写入相册文件");
                byte[] buf = new byte[262144]; int n;
                while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            }
            if (Build.VERSION.SDK_INT >= 29) {
                ContentValues d = new ContentValues(); d.put(MediaStore.Video.Media.IS_PENDING, 0);
                ctx.getContentResolver().update(item, d, null, null);
            }
            double sizeMB = outFile.length() / 1048576.0;
            outFile.delete();
            double elapsed = (System.currentTimeMillis() - tStart) / 1000.0;
            cb.onLog("全部完成！已保存到相册 Movies/VideoSR：" + fileName);
            interpDelivered = true;
            cb.onDone(item, "Movies/VideoSR/" + fileName, outFrames, elapsed, sizeMB);
        } catch (Throwable e) {
            Log.e("VideoSRApp", "补帧异常", e);
            cb.onError(e.getMessage() != null ? e.getMessage() : e.toString());
        } finally {
            try { if (gl != null) gl.release(); } catch (Exception ignored) {}
            try { if (decoder != null) decoder.release(); } catch (Exception ignored) {}
            try { if (encoder != null) encoder.release(); } catch (Exception ignored) {}
            try { if (reader != null) reader.close(); } catch (Exception ignored) {}
            try { if (pump != null) pump.stopMuxer(); } catch (Exception ignored) {}
            try { extractor.release(); } catch (Exception ignored) {}
            try { if (!interpDelivered && outFile != null && outFile.exists()) outFile.delete(); } catch (Exception ignored) {}
        }
    }

    static int[] estimateMotion(byte[] rgb0, int w, int h, int block, int search) {
        int gx = Math.max(1, w / block), gy = Math.max(1, h / block);
        int[] luma = new int[w * h];
        for (int i = 0; i < w * h; i++) {
            int p = i * 3;
            luma[i] = ((rgb0[p] & 0xff) * 30 + (rgb0[p + 1] & 0xff) * 59 + (rgb0[p + 2] & 0xff) * 11) >> 6;
        }
        int[] out = new int[gx * gy * 2];
        for (int by = 0; by < gy; by++) {
            int baseY = by * block;
            for (int bx = 0; bx < gx; bx++) {
                int baseX = bx * block;
                int bestCost = Integer.MAX_VALUE, bestDx = 0, bestDy = 0;
                for (int dy = -search; dy <= search; dy += 2) {
                    int yy = Math.min(h - block, Math.max(0, baseY + dy));
                    for (int dx = -search; dx <= search; dx += 2) {
                        int xx = Math.min(w - block, Math.max(0, baseX + dx));
                        int cost = 0;
                        for (int sy = 0; sy < block; sy += 4) {
                            int r0 = (baseY + sy) * w + baseX, r1 = (yy + sy) * w + xx;
                            for (int sx = 0; sx < block; sx += 4) cost += Math.abs(luma[r0 + sx] - luma[r1 + sx]);
                        }
                        cost += (Math.abs(dx) + Math.abs(dy)) * 2;
                        if (cost < bestCost) { bestCost = cost; bestDx = xx - baseX; bestDy = yy - baseY; }
                    }
                }
                out[(by * gx + bx) * 2] = bestDx;
                out[(by * gx + bx) * 2 + 1] = bestDy;
            }
        }
        return out;
    }

    static byte[] blendMotion(byte[] rgb0, byte[] rgb1, int w, int h, double alpha, int[] mvs, int block, double motionScale) {
        byte[] out = new byte[w * h * 3];
        int gx = Math.max(1, w / block), gyMax = Math.max(0, h / block - 1), gxMax = Math.max(0, gx - 1);
        for (int y = 0; y < h; y++) {
            int gy = Math.min(gyMax, y / block);
            for (int x = 0; x < w; x++) {
                int bx = Math.min(gxMax, x / block);
                double vx = 0, vy = 0;
                if (mvs != null) { int mi = (gy * gx + bx) * 2; vx = mvs[mi] * motionScale; vy = mvs[mi + 1] * motionScale; }
                int x0 = clampI((int) Math.round(x - alpha * vx), 0, w - 1);
                int y0 = clampI((int) Math.round(y - alpha * vy), 0, h - 1);
                int x1 = clampI((int) Math.round(x + (1 - alpha) * vx), 0, w - 1);
                int y1 = clampI((int) Math.round(y + (1 - alpha) * vy), 0, h - 1);
                int p0 = (y0 * w + x0) * 3, p1 = (y1 * w + x1) * 3, po = (y * w + x) * 3;
                for (int c = 0; c < 3; c++) {
                    int v0 = rgb0[p0 + c] & 0xff, v1 = rgb1[p1 + c] & 0xff;
                    out[po + c] = (byte) (v0 + (int) Math.round((v1 - v0) * alpha));
                }
            }
        }
        return out;
    }

    private static int clampI(int v, int lo, int hi) { return v < lo ? lo : (v > hi ? hi : v); }

    private static byte[] cropRotate(byte[] src, int sw, int sh, int outW, int outH, int rot) {
        byte[] out = new byte[outW * outH * 3];
        for (int y = 0; y < outH; y++) {
            for (int x = 0; x < outW; x++) {
                int sx = x, sy = y;
                if (rot == 90) { sx = y; sy = sh - 1 - x; }
                else if (rot == 180) { sx = sw - 1 - x; sy = sh - 1 - y; }
                else if (rot == 270) { sx = sw - 1 - y; sy = x; }
                sx = clampI(sx, 0, sw - 1); sy = clampI(sy, 0, sh - 1);
                System.arraycopy(src, (sy * sw + sx) * 3, out, (y * outW + x) * 3, 3);
            }
        }
        return out;
    }

    private static byte[] yuvToRgb(Image image) {
        int w = image.getWidth(), h = image.getHeight();
        byte[] out = new byte[w * h * 3];
        Image.Plane yp = image.getPlanes()[0], up = image.getPlanes()[1], vp = image.getPlanes()[2];
        ByteBuffer yb = yp.getBuffer(), ub = up.getBuffer(), vb = vp.getBuffer();
        int yr = yp.getRowStride(), ur = up.getRowStride(), vr = vp.getRowStride();
        int upix = up.getPixelStride(), vpix = vp.getPixelStride();
        int pos = 0;
        for (int y = 0; y < h; y++) {
            int yo = y * yr, uo = (y / 2) * ur, vo = (y / 2) * vr;
            for (int x = 0; x < w; x++) {
                int yv = (yb.get(yo + x) & 0xff) - 16;
                if (yv < 0) yv = 0;
                int u = (ub.get(uo + (x / 2) * upix) & 0xff) - 128;
                int v = (vb.get(vo + (x / 2) * vpix) & 0xff) - 128;
                int r = yv + ((359 * v) >> 8), g = yv - ((88 * u + 183 * v) >> 8), b = yv + ((454 * u) >> 8);
                out[pos++] = (byte) (r < 0 ? 0 : (r > 255 ? 255 : r));
                out[pos++] = (byte) (g < 0 ? 0 : (g > 255 ? 255 : g));
                out[pos++] = (byte) (b < 0 ? 0 : (b > 255 ? 255 : b));
            }
        }
        return out;
    }

    static Bitmap makeThumb(byte[] rgb, int w, int h, int maxW) {
        int tw = Math.min(maxW, w);
        int th = Math.max(2, Math.round(h * (tw / (float) w)));
        int[] pix = new int[tw * th];
        for (int y = 0; y < th; y++) {
            int sy = Math.min(h - 1, (int) (y * (h / (float) th)));
            for (int x = 0; x < tw; x++) {
                int sx = Math.min(w - 1, (int) (x * (w / (float) tw)));
                int p = (sy * w + sx) * 3;
                pix[y * tw + x] = 0xff000000 | ((rgb[p] & 0xff) << 16) | ((rgb[p + 1] & 0xff) << 8) | (rgb[p + 2] & 0xff);
            }
        }
        return Bitmap.createBitmap(pix, tw, th, Bitmap.Config.ARGB_8888);
    }

    static float tinyMeanDiff(byte[] a, byte[] b, int w, int h) {
        long sum = 0; int n = 0;
        for (int gy = 0; gy < 12; gy++) {
            int y = gy * h / 12;
            for (int gx = 0; gx < 16; gx++) {
                int x = gx * w / 16, i = (y * w + x) * 3;
                sum += Math.abs((a[i] & 255) - (b[i] & 255)) + Math.abs((a[i+1] & 255) - (b[i+1] & 255)) + Math.abs((a[i+2] & 255) - (b[i+2] & 255));
                n += 3;
            }
        }
        return n > 0 ? (float) sum / n : 100f;
    }

    /** 单趟 YUV -> 旋转 + 等比缩放目标尺寸 RGB，省去全尺寸 RGB 中间缓冲与二次搬运 */
    static byte[] yuvToOutRgb(Image image, int outW, int outH, int rot) {
        int iw = image.getWidth(), ih = image.getHeight();
        byte[] out = new byte[outW * outH * 3];
        Image.Plane yp = image.getPlanes()[0], up = image.getPlanes()[1], vp = image.getPlanes()[2];
        ByteBuffer yb = yp.getBuffer(), ub = up.getBuffer(), vb = vp.getBuffer();
        int yr = yp.getRowStride(), ur = up.getRowStride(), vr = vp.getRowStride();
        int upix = up.getPixelStride(), vpix = vp.getPixelStride();
        int rw = (rot == 90 || rot == 270) ? ih : iw, rh = (rot == 90 || rot == 270) ? iw : ih;
        for (int y = 0; y < outH; y++) {
            int ry = clampI((int) ((long) y * rh / outH), 0, rh - 1);
            for (int x = 0; x < outW; x++) {
                int rx = clampI((int) ((long) x * rw / outW), 0, rw - 1);
                int sx, sy;
                if (rot == 90) { sx = ry; sy = ih - 1 - rx; }
                else if (rot == 180) { sx = iw - 1 - rx; sy = ih - 1 - ry; }
                else if (rot == 270) { sx = iw - 1 - ry; sy = rx; }
                else { sx = rx; sy = ry; }
                sx = clampI(sx, 0, iw - 1); sy = clampI(sy, 0, ih - 1);
                int yv = (yb.get(sy * yr + sx) & 0xff) - 16;
                if (yv < 0) yv = 0;
                int u = (ub.get((sy / 2) * ur + (sx / 2) * upix) & 0xff) - 128;
                int v = (vb.get((sy / 2) * vr + (sx / 2) * vpix) & 0xff) - 128;
                int r = yv + ((359 * v) >> 8), g = yv - ((88 * u + 183 * v) >> 8), b = yv + ((454 * u) >> 8);
                int po = (y * outW + x) * 3;
                out[po] = (byte) (r < 0 ? 0 : (r > 255 ? 255 : r));
                out[po + 1] = (byte) (g < 0 ? 0 : (g > 255 ? 255 : g));
                out[po + 2] = (byte) (b < 0 ? 0 : (b > 255 ? 255 : b));
            }
        }
        return out;
    }

    /** 纯封装拷贝（不解码/不重编码）：把原视频音轨按视频时长混入纯画面 MP4；失败保底保留纯画面 */
    static void muxAudioLossless(File origInput, File videoOnly, File cacheDir, long videoMaxUs, VideoProcessor.Callback cb) {
        MediaExtractor vEx = new MediaExtractor(), aEx = new MediaExtractor();
        MediaMuxer mm = null;
        File tmp = new File(cacheDir, "remux_" + System.currentTimeMillis() + ".mp4");
        try {
            vEx.setDataSource(videoOnly.getAbsolutePath());
            int vIdx = -1; MediaFormat vf = null;
            for (int i = 0; i < vEx.getTrackCount(); i++) {
                String m = vEx.getTrackFormat(i).getString(MediaFormat.KEY_MIME);
                if (m != null && m.startsWith("video/")) { vIdx = i; vf = vEx.getTrackFormat(i); break; }
            }
            if (vIdx < 0) throw new Exception("临时文件无视频轨");
            vEx.selectTrack(vIdx);

            int aIdx = -1; MediaFormat af = null;
            aEx.setDataSource(origInput.getAbsolutePath());
            for (int i = 0; i < aEx.getTrackCount(); i++) {
                String m = aEx.getTrackFormat(i).getString(MediaFormat.KEY_MIME);
                if (m != null && m.startsWith("audio/")) { aIdx = i; af = aEx.getTrackFormat(i); break; }
            }
            mm = new MediaMuxer(tmp.getAbsolutePath(), MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4);
            int vOut = mm.addTrack(vf), aOut = -1;
            if (aIdx >= 0) { aEx.selectTrack(aIdx); aOut = mm.addTrack(af); }
            mm.start();

            ByteBuffer vBuf = ByteBuffer.allocateDirect(4 * 1024 * 1024), aBuf = ByteBuffer.allocateDirect(2 * 1024 * 1024);
            MediaCodec.BufferInfo vi = new MediaCodec.BufferInfo(), ai = new MediaCodec.BufferInfo();
            boolean vEof = false, aEof = (aIdx < 0);
            long lastAPts = -1;
            int aWritten = 0;
            Log.i("VideoSRApp", "muxDiag start aIdx=" + aIdx + " videoMaxUs=" + videoMaxUs + " aFirstT=" + (aIdx >= 0 ? aEx.getSampleTime() : -999) + " aFmt=" + af);

            while (!vEof || !aEof) {
                if (!vEof) {
                    vBuf.clear();
                    int n = vEx.readSampleData(vBuf, 0);
                    if (n < 0) { vEof = true; } else {
                        vi.offset = 0; vi.size = n; vi.presentationTimeUs = Math.max(0, vEx.getSampleTime());
                        vi.flags = (vEx.getSampleFlags() & MediaExtractor.SAMPLE_FLAG_SYNC) != 0 ? MediaCodec.BUFFER_FLAG_KEY_FRAME : 0;
                    }
                }
                if (!aEof) {
                    aBuf.clear();
                    int n = aEx.readSampleData(aBuf, 0);
                    long t = aEx.getSampleTime();
                    if (n < 0 || t > videoMaxUs) { aEof = true; } else {
                        long cp = Math.max(Math.max(0L, t), lastAPts + 1);
                        ai.offset = 0; ai.size = n; ai.presentationTimeUs = cp;
                        ai.flags = 0;
                        lastAPts = cp;
                    }
                }
                if (vEof && aEof) break;
                if (vEof) {
                    mm.writeSampleData(aOut, aBuf, ai); aEx.advance(); aWritten++;
                } else if (aEof) {
                    mm.writeSampleData(vOut, vBuf, vi); vEx.advance();
                } else if (vi.presentationTimeUs <= ai.presentationTimeUs) {
                    mm.writeSampleData(vOut, vBuf, vi); vEx.advance();
                } else {
                    mm.writeSampleData(aOut, aBuf, ai); aEx.advance(); aWritten++;
                }
            }
            Log.i("VideoSRApp", "muxDiag end aWritten=" + aWritten + " lastAPts=" + lastAPts);
            try { mm.stop(); } catch (Exception ignored) {}
            mm.release(); mm = null;
            vEx.release(); aEx.release();
            if (tmp.length() > 1024) {
                if (videoOnly.delete()) {
                    if (tmp.renameTo(videoOnly)) {
                        cb.onLog(aIdx >= 0 ? "已无损合入原音轨（时长与画面一致）" : "原视频无音轨，已直接输出纯画面");
                        return;
                    }
                }
            }
        } catch (Throwable e) {
            Log.w("VideoSRApp", "无损合音轨跳过，保留纯画面：", e);
        } finally {
            try { vEx.release(); } catch (Exception ignored) {}
            try { aEx.release(); } catch (Exception ignored) {}
            if (mm != null) { try { mm.stop(); } catch (Exception ignored) {} try { mm.release(); } catch (Exception ignored) {} }
            try { if (tmp.exists()) tmp.delete(); } catch (Exception ignored) {}
        }
        cb.onLog("音轨直封不兼容，已保底输出纯画面成片");
    }
}
