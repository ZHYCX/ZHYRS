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
                           final VideoProcessor.Callback cb) {
        cancelFlag = false;
        final int f = Math.max(1, Math.min(4, factor));
        final int mp = Math.max(0, Math.min(2, modelProfile));
        final int mpct = Math.max(0, Math.min(150, motionPct));
        new Thread(() -> runInternal(ctx, inputFile, displayBaseName, f, maxDurationSec, mp, mpct, cb)).start();
    }

    /** 封装器状态管理（单实例维护 started / track / 结束标记，绝不错乱） */
    private static class EncPump {
        final MediaCodec encoder;
        final MediaMuxer muxer;
        final MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        boolean started = false;
        boolean finished = false;
        int track = -1;

        EncPump(MediaCodec enc, MediaMuxer m) { encoder = enc; muxer = m; }

        void pump(boolean block) throws Exception {
            long pumpStart = System.currentTimeMillis();
            while (!finished) {
                if (block && System.currentTimeMillis() - pumpStart > 20000) {
                    throw new Exception("补帧编码器缓冲等待超时");
                }
                int idx = encoder.dequeueOutputBuffer(info, block ? 20000 : 0);
                if (idx == MediaCodec.INFO_TRY_AGAIN_LATER) {
                    if (!block) break;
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
                if (!block) continue;
            }
        }

        void stopMuxer() {
            try { muxer.stop(); } catch (Exception ignored) {}
            try { muxer.release(); } catch (Exception ignored) {}
        }
    }

    private static void runInternal(Context ctx, File inputFile, String displayBaseName, int factor, double maxDurationSec, int modelProfile, int motionPct, VideoProcessor.Callback cb) {
        long tStart = System.currentTimeMillis();
        final int mvBlock = modelProfile == 0 ? 24 : (modelProfile == 2 ? 12 : 16);
        final int mvSearch = modelProfile == 0 ? 10 : (modelProfile == 2 ? 18 : 12);
        MediaCodec decoder = null, encoder = null;
        ImageReader reader = null;
        GlEncoderSurface gl = null;
        EncPump pump = null;
        MediaExtractor extractor = new MediaExtractor();
        File outFile = null;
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
            double outFps = factor == 1 ? srcFps : Math.min(120.0, srcFps * factor);
            int codedW = vFmt.getInteger(MediaFormat.KEY_WIDTH) & ~1;
            int codedH = vFmt.getInteger(MediaFormat.KEY_HEIGHT) & ~1;
            boolean r90 = (rot % 180) != 0;
            final int outW = (r90 ? codedH : codedW) & ~1;
            final int outH = (r90 ? codedW : codedH) & ~1;
            if (outW * outH > 8_800_000) throw new Exception("补帧源视频分辨率过大，请先用较低分辨率素材");

            long durUs = vFmt.containsKey(MediaFormat.KEY_DURATION) ? vFmt.getLong(MediaFormat.KEY_DURATION) : 0;
            long maxUs = maxDurationSec > 0 ? (long) (maxDurationSec * 1_000_000L) : Long.MAX_VALUE;
            long effDurUs = durUs > 0 ? Math.min(durUs, maxUs) : maxUs;
            int estTotal = effDurUs != Long.MAX_VALUE ? (int) Math.ceil(effDurUs * outFps / 1_000_000.0) : 0;

            cb.onLog(String.format(Locale.US, "补帧参数：%d×%d 原 %.1f fps → 目标 %.1f fps（%d×）", outW, outH, srcFps, outFps, factor));

            outFile = new File(ctx.getCacheDir(), "interp_" + System.currentTimeMillis() + ".mp4");
            int encFpsInt = Math.max(15, Math.min(120, (int) Math.round(outFps)));
            int bitrate = (int) Math.min(45_000_000L, Math.max(6_000_000L, (long) (outW * (double) outH * encFpsInt * 0.14)));
            MediaFormat ef = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, outW, outH);
            ef.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
            ef.setInteger(MediaFormat.KEY_BIT_RATE, bitrate);
            ef.setInteger(MediaFormat.KEY_FRAME_RATE, encFpsInt);
            ef.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1);
            encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
            encoder.configure(ef, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            gl = new GlEncoderSurface(encoder.createInputSurface(), outW, outH);
            encoder.start();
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
            long eosSentAtMs = 0;

            while (!pump.finished) {
                if (eosSent) {
                    if (eosSentAtMs == 0) eosSentAtMs = System.currentTimeMillis();
                    else if (System.currentTimeMillis() - eosSentAtMs > 45000) {
                        throw new Exception("补帧编码器收尾超时（45 秒未收到结束标记），已自动中止");
                    }
                }
                if (cancelFlag) { cb.onError("已取消补帧"); return; }

                if (!inputDone) {
                    int inIdx = decoder.dequeueInputBuffer(2000);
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

                int outIdx = decoder.dequeueOutputBuffer(decInfo, 10000);
                if (outIdx >= 0) {
                    boolean eos = (decInfo.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
                    if (decInfo.size > 0) {
                        decoder.releaseOutputBuffer(outIdx, true);
                        Image img = null;
                        for (int r = 0; r < 20 && img == null; r++) { img = reader.acquireLatestImage(); if (img == null) Thread.sleep(5); }
                        if (img != null) {
                            byte[] full = yuvToRgb(img);
                            int iw = img.getWidth(), ih = img.getHeight();
                            img.close();
                            byte[] rgb = cropRotate(full, iw, ih, outW, outH, rot);
                            long ptsUs = decInfo.presentationTimeUs;
                            if (firstPtsUs < 0) firstPtsUs = ptsUs;

                            if (prevRgb != null) {
                                double dtSec = (ptsUs > prevPtsUs) ? (ptsUs - prevPtsUs) / 1_000_000.0 : 1.0 / srcFps;
                                if (dtSec <= 0 || dtSec > 1.0) dtSec = 1.0 / srcFps;
                                long baseNs = (long) ((prevPtsUs - firstPtsUs) * 1000L);
                                int[] mvs = factor > 1 ? estimateMotion(prevRgb, outW, outH, mvBlock, mvSearch) : null;

                                for (int k = 0; k < factor; k++) {
                                    if (cancelFlag) { cb.onError("已取消补帧"); return; }
                                    byte[] outFrame;
                                    if (k == 0) {
                                        outFrame = prevRgb;
                                    } else {
                                        outFrame = blendMotion(prevRgb, rgb, outW, outH, (double) k / factor, mvs, mvBlock, motionPct / 100.0);
                                    }
                                    gl.drawFrame(outFrame, baseNs + (long) (k * dtSec / factor * 1_000_000_000L));
                                    outFrames++;
                                    pump.pump(false);
                                    if (outFrames % 4 == 0) {
                                        double el = (System.currentTimeMillis() - tStart) / 1000.0;
                                        double fpsO = el > 0 ? outFrames / el : 0;
                                        double pct = estTotal > 0 ? Math.min(99.0, outFrames * 100.0 / estTotal) : 0;
                                        cb.onProgress(pct, outFrames, estTotal, fpsO, 0, (long) el, "光流补偿插帧中");
                                    }
                                    if (outFrames - lastPrevCb >= 8) {
                                        lastPrevCb = outFrames;
                                        cb.onPreview(makeThumb(outFrame, outW, outH, 640), null, null, null, outFrames, outW, outH);
                                    }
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
                        gl.drawFrame(prevRgb, (long) ((lastPtsUs - firstPtsUs + 1000000.0 / outFps) * 1000L));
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

            if (outFile.length() < 1024 || outFrames == 0) throw new Exception("补帧输出为空");

            cb.onProgress(99, outFrames, estTotal, 0, 0, (System.currentTimeMillis() - tStart) / 1000, "正在写入相册…");
            ContentValues v = new ContentValues();
            String fileName = displayBaseName + "_补帧" + factor + "x_" + System.currentTimeMillis() + ".mp4";
            v.put(MediaStore.Video.Media.DISPLAY_NAME, fileName);
            v.put(MediaStore.Video.Media.MIME_TYPE, "video/mp4");
            if (Build.VERSION.SDK_INT >= 29) {
                v.put(MediaStore.Video.Media.RELATIVE_PATH, Environment.DIRECTORY_MOVIES + "/VideoSR");
                v.put(MediaStore.Video.Media.IS_PENDING, 1);
            }
            Uri collection = MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY);
            Uri item = ctx.getContentResolver().insert(collection, v);
            if (item == null) throw new Exception("创建相册记录失败");
            OutputStream out = ctx.getContentResolver().openOutputStream(item, "w");
            FileInputStream in = new FileInputStream(outFile);
            byte[] buf = new byte[262144]; int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            in.close(); out.close();
            if (Build.VERSION.SDK_INT >= 29) {
                ContentValues d = new ContentValues(); d.put(MediaStore.Video.Media.IS_PENDING, 0);
                ctx.getContentResolver().update(item, d, null, null);
            }
            double sizeMB = outFile.length() / 1048576.0;
            outFile.delete();
            double elapsed = (System.currentTimeMillis() - tStart) / 1000.0;
            cb.onLog("全部完成！已保存到相册 Movies/VideoSR：" + fileName);
            cb.onDone(item, "Movies/VideoSR/" + fileName, outFrames, elapsed, sizeMB);
        } catch (Throwable e) {
            Log.e("VideoSRApp", "补帧异常", e);
            cb.onError(e.getMessage() != null ? e.getMessage() : e.toString());
        } finally {
            try { if (decoder != null) decoder.release(); } catch (Exception ignored) {}
            try { if (encoder != null) encoder.release(); } catch (Exception ignored) {}
            try { if (reader != null) reader.close(); } catch (Exception ignored) {}
            try { if (gl != null) gl.release(); } catch (Exception ignored) {}
            try { if (pump != null) pump.stopMuxer(); } catch (Exception ignored) {}
            try { extractor.release(); } catch (Exception ignored) {}
        }
    }

    private static int[] estimateMotion(byte[] rgb0, int w, int h, int block, int search) {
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

    private static byte[] blendMotion(byte[] rgb0, byte[] rgb1, int w, int h, double alpha, int[] mvs, int block, double motionScale) {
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

    private static Bitmap makeThumb(byte[] rgb, int w, int h, int maxW) {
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
}
