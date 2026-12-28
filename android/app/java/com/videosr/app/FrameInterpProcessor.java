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
    public static volatile double lastMeasuredSrcFps = 0, lastMeasuredOutFps = 0;
    public static volatile int lastDupFramesRemoved = 0;

    public static void run(final Context ctx, final File inputFile, final String displayBaseName,
                           final int factor, final double maxDurationSec, final int modelProfile, final int motionPct,
                           final double targetFpsOverride, final int targetShortEdge,
                           final VideoProcessor.Callback cb) {
        cancelFlag = false;
        final int f = Math.max(2, Math.min(4, factor));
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
        final int mvSearch = modelProfile == 0 ? 64 : (modelProfile == 2 ? 120 : 88);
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
            double outFpsCalc = targetFpsOverride > 0 ? Math.max(1.0, Math.min(240.0, targetFpsOverride)) : (factor <= 1 ? srcFps * 2.0 : Math.min(240.0, srcFps * factor));
            if (outFpsCalc <= srcFps + 0.4 && targetFpsOverride <= 0) outFpsCalc = Math.min(240.0, Math.max(srcFps * 2.0, outFpsCalc * 2.0));
            final double outFps = Math.min(240.0, outFpsCalc);
            final boolean isPass = false; // 补帧不做容器帧率直通，统一走内置抽帧+运动补偿插值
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
            int encFpsInt = Math.max(15, Math.min(240, (int) Math.round(outFps))); // KEY_FRAME_RATE 与目标帧率一致，PTS 亦严格按目标步长写入
            int bitrate = (int) Math.min(50_000_000L, Math.max(6_000_000L, (long) (outW * (double) outH * encFpsInt * 0.14)));
            VideoProcessor.EncoderPair ep = VideoProcessor.startSurfaceEncoder(outW, outH, encFpsInt, bitrate, encFpsInt, cb);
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
            int outFrames = 0, lastPrevCb = -100, dupDropped = 0;
            double nextT = 0;
            long lastDrawnNs = -1, lastDrawnPtsUs = 0, firstDrawnNs = -1;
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

                            lastPtsUs = ptsUs;
                            // 内置抽帧：与上一个已保留的有效画面比对，剔除重复帧但保留原时间轴锚点
                            boolean dropDup = !isPass && prevRgb != null
                                    && (ptsUs - prevPtsUs) > 0 && (ptsUs - prevPtsUs) < 250_000L
                                    && isDuplicateFrame(prevRgb, rgb, outW, outH);
                            if (dropDup) {
                                dupDropped++;
                            } else if (prevRgb != null) {
                                double relA = (prevPtsUs - firstPtsUs) / 1_000_000.0;
                                double relB = (ptsUs - firstPtsUs) / 1_000_000.0;
                                if (relB <= relA) relB = relA + 1.0 / srcFps;
                                double spanSec = Math.min(1.0, Math.max(1e-4, relB - relA));

                                if (isPass) {
                                    long ptsNs = (long) Math.round(relA * 1_000_000_000L);
                                    if (ptsNs <= lastDrawnNs) ptsNs = lastDrawnNs + 100_000L;
                                    if (firstDrawnNs < 0) firstDrawnNs = ptsNs; lastDrawnNs = ptsNs; lastDrawnPtsUs = ptsNs / 1000L;
                                    gl.drawFrame(prevRgb, ptsNs);
                                    outFrames++;
                                    pump.pump(false);
                                } else {
                                    float[] mvs = null;
                                    boolean mvReady = false;
                                    float pairDiff = tinyMeanDiff(prevRgb, rgb, outW, outH);
                                    boolean longHold = spanSec > 0.2;
                                    while (nextT < relB - 1e-6) {
                                        if (cancelFlag) { cb.onError("已取消补帧"); return; }
                                        if (maxDurationSec > 0 && nextT >= maxDurationSec + 1e-6) break;
                                        double alpha = Math.max(0.0, Math.min(1.0, (nextT - relA) / spanSec));
                                        byte[] outFrame;
                                        if (longHold) outFrame = prevRgb;
                                        else if (alpha <= 0.001) outFrame = prevRgb;
                                        else if (alpha >= 0.999) outFrame = rgb;
                                        else if (pairDiff < 0.2f) outFrame = prevRgb;
                                        else if (pairDiff > 65f) outFrame = alpha < 0.5 ? prevRgb : rgb;
                                        else {
                                            if (!mvReady) {
                                                mvReady = true;
                                                mvs = estimateMotion(prevRgb, rgb, outW, outH, mvBlock, mvSearch);
                                            }
                                            outFrame = blendMotion(prevRgb, rgb, outW, outH, alpha, mvs, mvBlock, motionPct / 100.0);
                                        }
                                        long ptsNs = (long) Math.round(nextT * 1_000_000_000L);
                                        if (ptsNs <= lastDrawnNs) ptsNs = lastDrawnNs + (long) (1e9 / Math.max(1.0, outFps) / 2.0);
                                        if (firstDrawnNs < 0) firstDrawnNs = ptsNs; lastDrawnNs = ptsNs; lastDrawnPtsUs = ptsNs / 1000L;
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
                            if (!dropDup) {
                                prevRgb = rgb;
                                prevPtsUs = ptsUs;
                            }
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
                        // 片尾若存在被抽除的重复定格段，用最后一张有效画面按目标帧率铺满剩余槽位，保持完整时长与时间戳连续
                        double relEnd = Math.min(maxDurationSec > 0 ? maxDurationSec : Double.MAX_VALUE, (lastPtsUs - firstPtsUs) / 1_000_000.0);
                        int guard = 0, maxGuard = (int) Math.ceil(outFps * 2) + 4;
                        while (nextT <= relEnd + 1e-6 && guard++ < maxGuard) {
                            long ptsNs = (long) Math.round(nextT * 1_000_000_000L);
                            if (ptsNs <= lastDrawnNs) ptsNs = lastDrawnNs + Math.max(100_000L, (long) (1e9 / outFps));
                            if (firstDrawnNs < 0) firstDrawnNs = ptsNs;
                            lastDrawnNs = ptsNs; lastDrawnPtsUs = ptsNs / 1000L;
                            gl.drawFrame(prevRgb, ptsNs);
                            outFrames++;
                            nextT += 1.0 / Math.max(1.0, outFps);
                            pump.pump(false);
                        }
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

            lastMeasuredSrcFps = srcFps;
            lastDupFramesRemoved = dupDropped;
            long spanNs = lastDrawnNs - firstDrawnNs;
            lastMeasuredOutFps = (outFrames > 1 && spanNs > 0) ? (outFrames - 1) * 1e9 / spanNs : outFps;
            if (dupDropped > 0) {
                cb.onLog(String.format(Locale.US, "内置抽帧：已自动抽取并剔除重复帧 %d 张，按原始时间轴直接衔接有效画面插值", dupDropped));
            } else {
                cb.onLog("内置抽帧：已自动扫描，源片无明显重复帧，直接进入运动补偿插值");
            }
            cb.onLog(String.format(Locale.US, "成片实测输出帧率 %.2f fps（源 %.2f fps），共写入 %d 帧", lastMeasuredOutFps, srcFps, outFrames));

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

    private static byte[] toLumaFull(byte[] rgb, int w, int h) {
        byte[] out = new byte[w * h];
        for (int i = 0, p = 0; i < out.length; i++, p += 3) {
            out[i] = (byte) (((rgb[p] & 0xff) * 77 + (rgb[p + 1] & 0xff) * 150 + (rgb[p + 2] & 0xff) * 29) >> 8);
        }
        return out;
    }

    private static byte[] downsampleLuma(byte[] src, int w, int h, int factor, int[] dims) {
        int dw = Math.max(1, w / factor), dh = Math.max(1, h / factor);
        dims[0] = dw; dims[1] = dh;
        byte[] out = new byte[dw * dh];
        for (int y = 0; y < dh; y++) {
            int sy = Math.min(h - 1, y * factor);
            for (int x = 0; x < dw; x++) out[y * dw + x] = src[sy * w + Math.min(w - 1, x * factor)];
        }
        return out;
    }

    private static long sadLuma(byte[] l0, byte[] l1, int w, int h, int x0, int y0, int bw, int bh, int dx, int dy, int step) {
        int xe = Math.min(w, x0 + bw), ye = Math.min(h, y0 + bh);
        long sad = 0;
        for (int y = Math.max(0, y0); y < ye; y += step) {
            int yy1 = Math.min(h - 1, Math.max(0, y + dy));
            int r0 = y * w, r1 = yy1 * w;
            for (int x = Math.max(0, x0); x < xe; x += step) {
                int xx1 = Math.min(w - 1, Math.max(0, x + dx));
                sad += Math.abs((l0[r0 + x] & 0xff) - (l1[r1 + xx1] & 0xff));
            }
        }
        return sad;
    }

    private static int[] refineLuma(byte[] l0, byte[] l1, int w, int h, int x0, int y0, int bw, int bh, int seedX, int seedY, int radius, int step, long biasRefX, long biasRefY) {
        int bestDx = seedX, bestDy = seedY;
        long bestSad = sadLuma(l0, l1, w, h, x0, y0, bw, bh, seedX, seedY, step);
        int xs = Math.max(1, (int) ((long)(Math.min(w, x0+bw) - Math.max(0, x0)) * (Math.min(h, y0+bh) - Math.max(0, y0)) / (step*step) / 4));
        long best = bestSad * 100L + (Math.abs(seedX - biasRefX) + Math.abs(seedY - biasRefY)) * 12L;
        for (int dy = -radius; dy <= radius; dy++) {
            for (int dx = -radius; dx <= radius; dx++) {
                if (dx == 0 && dy == 0) continue;
                int tx = seedX + dx, ty = seedY + dy;
                long sad = sadLuma(l0, l1, w, h, x0, y0, bw, bh, tx, ty, step);
                long sc = sad * 100L + (Math.abs(tx - biasRefX) + Math.abs(ty - biasRefY)) * 12L;
                if (sc < best) { best = sc; bestDx = tx; bestDy = ty; bestSad = sad; }
            }
        }
        return new int[]{bestDx, bestDy, (int) Math.min(Integer.MAX_VALUE, bestSad * 10L / Math.max(1, xs * 10))};
    }


    private static final int[][] HEX_BIG = {{-2,-1},{0,-2},{2,-1},{2,1},{0,2},{-2,1}};
    private static final int[][] HEX_SMALL = {{-1,0},{-1,1},{0,1},{1,0},{1,-1},{0,-1}};

    /** 六边形快速搜索：从预测起点出发，通常 20~60 次匹配即可收敛到全局最优附近 */
    private static int[] hexSearch(byte[] c0, byte[] c1, int cw, int ch, int x0, int y0, int bw, int bh, int initX, int initY, int srMax, long biasRefX, long biasRefY) {
        int bx = Math.max(-srMax, Math.min(srMax, initX)), by = Math.max(-srMax, Math.min(srMax, initY));
        long best = sadLuma(c0, c1, cw, ch, x0, y0, bw, bh, bx, by, 1) * 100L + (Math.abs(bx - biasRefX) + Math.abs(by - biasRefY)) * 6L;
        for (int it = 0; it < 8; it++) {
            boolean moved = false;
            for (int k = 0; k < 6; k++) {
                int tx = bx + HEX_BIG[k][0], ty = by + HEX_BIG[k][1];
                if (Math.abs(tx) > srMax || Math.abs(ty) > srMax) continue;
                long sc = sadLuma(c0, c1, cw, ch, x0, y0, bw, bh, tx, ty, 1) * 100L + (Math.abs(tx - biasRefX) + Math.abs(ty - biasRefY)) * 6L;
                if (sc < best) { best = sc; bx = tx; by = ty; moved = true; }
            }
            if (!moved) break;
        }
        // 菱形小六角精修
        for (int it = 0; it < 3; it++) {
            boolean moved = false;
            for (int k = 0; k < 6; k++) {
                int tx = bx + HEX_SMALL[k][0], ty = by + HEX_SMALL[k][1];
                long sc = sadLuma(c0, c1, cw, ch, x0, y0, bw, bh, tx, ty, 1) * 100L + (Math.abs(tx - biasRefX) + Math.abs(ty - biasRefY)) * 6L;
                if (sc < best) { best = sc; bx = tx; by = ty; moved = true; }
            }
            if (!moved) break;
        }
        return new int[]{bx, by};
    }

    private static int[] diamondRefine(byte[] l0, byte[] l1, int w, int h, int x0, int y0, int bw, int bh, int seedX, int seedY, int radius, int step, long biasRefX, long biasRefY) {
        int bx = seedX, by = seedY;
        long bestSad = sadLuma(l0, l1, w, h, x0, y0, bw, bh, bx, by, step);
        long best = bestSad * 100L;
        for (int it = 0; it < 6; it++) {
            boolean moved = false;
            int[][] dirs = {{0,-radius},{-radius,0},{radius,0},{0,radius},{-radius/2,-radius/2},{radius/2,-radius/2},{radius/2,radius/2},{-radius/2,radius/2}};
            for (int k = 0; k < dirs.length; k++) {
                int tx = bx + dirs[k][0], ty = by + dirs[k][1];
                long sad = sadLuma(l0, l1, w, h, x0, y0, bw, bh, tx, ty, step);
                long sc = sad * 100L + (Math.abs(tx - biasRefX) + Math.abs(ty - biasRefY)) * 3L;
                if (sc < best) { best = sc; bestSad = sad; bx = tx; by = ty; moved = true; }
            }
            if (!moved) break;
        }
        // 最后 3x3 步长 1 微调保证 1 像素精度
        int sx = bx, sy = by;
        for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) {
            long sad = sadLuma(l0, l1, w, h, x0, y0, bw, bh, sx+dx, sy+dy, 1);
            if (sad < bestSad) { bestSad = sad; bx = sx+dx; by = sy+dy; }
        }
        return new int[]{bx, by};
    }
    /** 三级金字塔（1/6 → 1/3 → 1/1 全分辨率）双帧块匹配，输出每块从 rgb0 到 rgb1 的全分辨率像素位移 */
    static float[] estimateMotion(byte[] rgb0, byte[] rgb1, int w, int h, int block, int search) {
        final int cellFull = Math.max(8, block);
        final byte[] f0 = toLumaFull(rgb0, w, h), f1 = toLumaFull(rgb1, w, h);
        final int[] d1 = new int[2], d2 = new int[2];
        final int f1x = Math.max(2, (int) Math.ceil(w / 640.0)); // 中层降采样（约640宽）
        final int f2x = f1x * 2;                                 // 粗层再降一半
        byte[] m0 = downsampleLuma(f0, w, h, f1x, d1), m1 = downsampleLuma(f1, w, h, f1x, d1);
        int mw = d1[0], mh = d1[1];
        byte[] c0 = downsampleLuma(m0, mw, mh, 2, d2), c1 = downsampleLuma(m1, mw, mh, 2, d2);
        int cw = d2[0], ch = d2[1];

        final int gx = (w + cellFull - 1) / cellFull, gy = (h + cellFull - 1) / cellFull;
        final float[] mvs = new float[gx * gy * 2];
        final int srFull = Math.max(search, Math.round(w * 0.06f));
        final int srC = Math.min(12, Math.max(4, Math.round(srFull / (float) (f1x * 2))));

        for (int by = 0; by < gy; by++) {
            for (int bx = 0; bx < gx; bx++) {
                int x0 = bx * cellFull, y0 = by * cellFull;
                int bw = Math.min(cellFull, w - x0), bh = Math.min(cellFull, h - y0);
                // 1) 全分辨率静态块检测：平均绝对误差 < 1.6 直接给 0 矢量
                long s0 = sadLuma(f0, f1, w, h, x0, y0, bw, bh, 0, 0, 2);
                long nSamp = Math.max(1, ((bw + 1) / 2) * ((bh + 1) / 2));
                if (s0 <= nSamp * 3) {
                    mvs[(by * gx + bx) * 2] = 0; mvs[(by * gx + bx) * 2 + 1] = 0;
                    continue;
                }
                // 2) 以左/上邻域和 (0,0) 为预测起点的六边形粗搜 + 中层精修 + 全分辨率菱形精修
                int leftX = bx > 0 ? Math.round(mvs[(by * gx + bx - 1) * 2] / (f1x * 2)) : 0;
                int leftY = bx > 0 ? Math.round(mvs[(by * gx + bx - 1) * 2 + 1] / (f1x * 2)) : 0;
                int upX = by > 0 ? Math.round(mvs[((by - 1) * gx + bx) * 2] / (f1x * 2)) : 0;
                int upY = by > 0 ? Math.round(mvs[((by - 1) * gx + bx) * 2 + 1] / (f1x * 2)) : 0;
                int cx0 = x0 / (f1x * 2), cy0 = y0 / (f1x * 2), cbw = Math.max(2, bw / (f1x * 2)), cbh = Math.max(2, bh / (f1x * 2));
                int[] h0 = hexSearch(c0, c1, cw, ch, cx0, cy0, cbw, cbh, 0, 0, srC, 0, 0);
                int[] bestHex = h0;
                long bestSc = sadLuma(c0, c1, cw, ch, cx0, cy0, cbw, cbh, h0[0], h0[1], 1);
                if (bx > 0) {
                    int[] hl = hexSearch(c0, c1, cw, ch, cx0, cy0, cbw, cbh, leftX, leftY, srC, h0[0], h0[1]);
                    long sc = sadLuma(c0, c1, cw, ch, cx0, cy0, cbw, cbh, hl[0], hl[1], 1);
                    if (sc < bestSc) { bestSc = sc; bestHex = hl; }
                }
                if (by > 0) {
                    int[] hu = hexSearch(c0, c1, cw, ch, cx0, cy0, cbw, cbh, upX, upY, srC, bestHex[0], bestHex[1]);
                    long sc = sadLuma(c0, c1, cw, ch, cx0, cy0, cbw, cbh, hu[0], hu[1], 1);
                    if (sc < bestSc) { bestSc = sc; bestHex = hu; }
                }
                int mx0 = x0 / f1x, my0 = y0 / f1x, mbw = Math.max(2, bw / f1x), mbh = Math.max(2, bh / f1x);
                int[] loc = refineLuma(m0, m1, mw, mh, mx0, my0, mbw, mbh, bestHex[0] * 2, bestHex[1] * 2, 3, 1, bestHex[0] * 2, bestHex[1] * 2);
                int fdx = loc[0] * f1x, fdy = loc[1] * f1x;
                int[] fullR = diamondRefine(f0, f1, w, h, x0, y0, bw, bh, fdx, fdy, Math.max(3, f1x + 1), 1, fdx, fdy);
                int fx = fullR[0], fy = fullR[1];
                mvs[(by * gx + bx) * 2] = fx;
                mvs[(by * gx + bx) * 2 + 1] = fy;
            }
        }
        return mvs;
    }

    private static float mvAt(float[] mvs, int gx, int gy, int bx, int by, int comp) {
        int cx = Math.min(gx - 1, Math.max(0, bx)), cy = Math.min(gy - 1, Math.max(0, by));
        return mvs[(cy * gx + cx) * 2 + comp];
    }

    private static int bilinearCh(byte[] img, int w, int h, double x, double y, int ch) {
        if (x < 0) x = 0; if (x > w - 1.001) x = w - 1.001;
        if (y < 0) y = 0; if (y > h - 1.001) y = h - 1.001;
        int xi = (int) x, yi = (int) y;
        double fx = x - xi, fy = y - yi;
        int wx = (int) (fx * 256), wy = (int) (fy * 256);
        int x1 = Math.min(w - 1, xi + 1), y1 = Math.min(h - 1, yi + 1);
        int i00 = (yi * w + xi) * 3 + ch, i10 = (yi * w + x1) * 3 + ch;
        int i01 = (y1 * w + xi) * 3 + ch, i11 = (y1 * w + x1) * 3 + ch;
        int top = ((img[i00] & 0xff) * (256 - wx) + (img[i10] & 0xff) * wx);
        int bot = ((img[i01] & 0xff) * (256 - wx) + (img[i11] & 0xff) * wx);
        return ((top * (256 - wy) + bot * wy) >> 16);
    }

    /** 双向运动补偿插值：运动矢量场按块中心做双线性平滑插值，对前后帧分别做双线性重采样后按时间权重合成 */
    static byte[] blendMotion(byte[] rgb0, byte[] rgb1, int w, int h, double alpha, float[] mvs, int block, double motionScale) {
        byte[] out = new byte[w * h * 3];
        final int cellFull = Math.max(8, block);
        final int gx = (w + cellFull - 1) / cellFull, gy = (h + cellFull - 1) / cellFull;
        final double invA = 1.0 - alpha;
        for (int y = 0; y < h; y++) {
            double vgy = (y + 0.5) / cellFull - 0.5;
            int by0 = (int) Math.floor(vgy);
            double wy = vgy - by0;
            for (int x = 0; x < w; x++) {
                double vx = 0, vy = 0;
                if (mvs != null) {
                    double vgx = (x + 0.5) / cellFull - 0.5;
                    int bx0 = (int) Math.floor(vgx);
                    double wx = vgx - bx0;
                    float v00x = mvAt(mvs, gx, gy, bx0, by0, 0), v10x = mvAt(mvs, gx, gy, bx0 + 1, by0, 0);
                    float v01x = mvAt(mvs, gx, gy, bx0, by0 + 1, 0), v11x = mvAt(mvs, gx, gy, bx0 + 1, by0 + 1, 0);
                    float v00y = mvAt(mvs, gx, gy, bx0, by0, 1), v10y = mvAt(mvs, gx, gy, bx0 + 1, by0, 1);
                    float v01y = mvAt(mvs, gx, gy, bx0, by0 + 1, 1), v11y = mvAt(mvs, gx, gy, bx0 + 1, by0 + 1, 1);
                    vx = ((v00x * (1 - wx) + v10x * wx) * (1 - wy) + (v01x * (1 - wx) + v11x * wx) * wy) * motionScale;
                    vy = ((v00y * (1 - wx) + v10y * wx) * (1 - wy) + (v01y * (1 - wx) + v11y * wx) * wy) * motionScale;
                }
                double x0 = x - alpha * vx, y0 = y - alpha * vy;
                double x1 = x + invA * vx, y1 = y + invA * vy;
                int po = (y * w + x) * 3;
                for (int c = 0; c < 3; c++) {
                    int v0 = bilinearCh(rgb0, w, h, x0, y0, c);
                    int v1 = bilinearCh(rgb1, w, h, x1, y1, c);
                    out[po + c] = (byte) Math.min(255, Math.max(0, (int) Math.round(v0 * invA + v1 * alpha)));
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

    /** 内置抽帧重复判定：亮度均值差 + 显著变化像素占比 + 微位移对齐测试（抗压缩噪点、不误杀慢速运动） */
    public static boolean isDuplicateFrame(byte[] refRgb, byte[] candRgb, int w, int h) {
        if (refRgb == null || candRgb == null || w < 4 || h < 4) return false;
        int stepY = Math.max(1, h / 90), stepX = Math.max(1, w / 160);
        int sh = Math.max(1, Math.round(w / 480.0f));
        double d0 = 0, chg = 0, cnt = 0;
        for (int y = 0; y < h; y += stepY) {
            int row = y * w;
            for (int x = 0; x < w; x += stepX) {
                int i = (row + x) * 3;
                int la = ((refRgb[i] & 255) * 77 + (refRgb[i + 1] & 255) * 150 + (refRgb[i + 2] & 255) * 29) >> 8;
                int lb = ((candRgb[i] & 255) * 77 + (candRgb[i + 1] & 255) * 150 + (candRgb[i + 2] & 255) * 29) >> 8;
                int d = Math.abs(la - lb);
                d0 += d; if (d > 12) chg += 1; cnt += 1;
            }
        }
        if (cnt <= 0) return false;
        double mean0 = d0 / cnt, chgFrac = chg / cnt;
        if (mean0 >= 3.2 || chgFrac >= 0.06) return false;
        if (mean0 < 1.25 && chgFrac < 0.025) return true;
        int[][] dirs = {{-sh, 0}, {sh, 0}, {0, -sh}, {0, sh}};
        double bestShift = Double.MAX_VALUE;
        for (int[] dir : dirs) {
            int dx = dir[0], dy = dir[1];
            double sd = 0, sc = 0;
            for (int y = 0; y < h; y += stepY) {
                int yy = Math.max(0, Math.min(h - 1, y + dy));
                for (int x = 0; x < w; x += stepX) {
                    int xx = Math.max(0, Math.min(w - 1, x + dx));
                    int i0 = (y * w + x) * 3, i1 = (yy * w + xx) * 3;
                    int la = ((refRgb[i0] & 255) * 77 + (refRgb[i0 + 1] & 255) * 150 + (refRgb[i0 + 2] & 255) * 29) >> 8;
                    int lb = ((candRgb[i1] & 255) * 77 + (candRgb[i1 + 1] & 255) * 150 + (candRgb[i1 + 2] & 255) * 29) >> 8;
                    sd += Math.abs(la - lb); sc += 1;
                }
            }
            if (sc > 0) bestShift = Math.min(bestShift, sd / sc);
        }
        return bestShift > mean0 * 0.86;
    }

    static float tinyMeanDiff(byte[] a, byte[] b, int w, int h) {
        long sum = 0; int n = 0;
        int stepY = Math.max(1, h / 90), stepX = Math.max(1, w / 120);
        for (int y = 0; y < h; y += stepY) {
            int row = y * w;
            for (int x = 0; x < w; x += stepX) {
                int i = (row + x) * 3;
                int la = ((a[i] & 255) * 77 + (a[i+1] & 255) * 150 + (a[i+2] & 255) * 29) >> 8;
                int lb = ((b[i] & 255) * 77 + (b[i+1] & 255) * 150 + (b[i+2] & 255) * 29) >> 8;
                sum += Math.abs(la - lb);
                n++;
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
