package com.videosr.app;

import android.content.ContentValues;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.net.Uri;
import android.os.Build;
import android.provider.MediaStore;
import android.util.Log;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;

/** 图片无损放大：严格仅接受图片（拒绝视频），用 NCNN 超分模型推理并输出无损 PNG */
public class ImageUpscaleProcessor {
    public interface DoneCallback {
        void onDone(Uri mediaUri, String filePath, Bitmap origPreview, Bitmap srPreview, int outW, int outH, double sizeMB);
        void onError(String message);
    }

    public static Bitmap loadImageOnly(Context ctx, Uri uri) throws Exception {
        String name = queryName(ctx, uri).toLowerCase();
        if (name.endsWith(".mp4") || name.endsWith(".mov") || name.endsWith(".mkv") || name.endsWith(".avi") || name.endsWith(".webm")) {
            throw new Exception("图片放大只能放入图片，不能放视频");
        }
        String mime = ctx.getContentResolver().getType(uri);
        if (mime != null && !mime.toLowerCase().startsWith("image/")) {
            throw new Exception("图片放大只能放入图片，不能放视频（检测到 " + mime + "）");
        }
        BitmapFactory.Options bounds = new BitmapFactory.Options();
        bounds.inJustDecodeBounds = true;
        try (InputStream in = ctx.getContentResolver().openInputStream(uri)) {
            BitmapFactory.decodeStream(in, null, bounds);
        }
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) {
            throw new Exception("无法读取为图片，请确认选择的是图片而非视频或损坏文件");
        }
        int maxDim = Math.max(bounds.outWidth, bounds.outHeight);
        int sample = 1;
        while (maxDim / (sample * 2) > 1800) sample *= 2;
        BitmapFactory.Options opts = new BitmapFactory.Options();
        opts.inSampleSize = sample;
        opts.inPreferredConfig = Bitmap.Config.ARGB_8888;
        try (InputStream in = ctx.getContentResolver().openInputStream(uri)) {
            Bitmap bmp = BitmapFactory.decodeStream(in, null, opts);
            if (bmp == null) throw new Exception("图片解码失败");
            return bmp;
        }
    }

    public static void run(final Context ctx, final Uri imageUri, final String modelBase, final int modelScale,
                           final double outMult, final boolean forceCpu, final float softening, final DoneCallback cb) {
        runInternal(ctx, imageUri, null, modelBase, modelScale, outMult, forceCpu, softening, cb);
    }

    /** 复用已解码在内存中的图片，避免二次解码与主线程/重复 IO；不回收调用方持有的 bitmap */
    public static void runWithBitmap(final Context ctx, final Bitmap externalSrc, final String modelBase, final int modelScale,
                                     final double outMult, final boolean forceCpu, final float softening, final DoneCallback cb) {
        runInternal(ctx, null, externalSrc, modelBase, modelScale, outMult, forceCpu, softening, cb);
    }

    private static void runInternal(final Context ctx, final Uri imageUri, final Bitmap externalSrc, final String modelBase, final int modelScale,
                                    final double outMult, final boolean forceCpu, final float softening, final DoneCallback cb) {
        EngineGuards.AppCtx.set(ctx);
        new Thread(() -> {
            Uri pendingItem = null;
            try {
                Bitmap src = externalSrc != null ? externalSrc : loadImageOnly(ctx, imageUri);
                int w = src.getWidth() & ~1, h = src.getHeight() & ~1;
                if (w < 4 || h < 4) throw new Exception("图片尺寸过小");

                double scale = outMult > 0 ? outMult : modelScale;
                double tw = w * scale, th = h * scale;
                if (tw * th > 12_000_000.0) {
                    android.util.Log.i("VideoSRApp", "提示：图片输出约 " + String.format(java.util.Locale.US, "%.1f", tw * th / 1e6) + "MP，尺寸较大，按用户原设定继续输出");
                }
                final int outW = Math.max(2, (int) Math.round(tw) & ~1);
                final int outH = Math.max(2, (int) Math.round(th) & ~1);

                int[] srcPix = new int[w * h];
                src.getPixels(srcPix, 0, w, 0, 0, w, h);
                byte[] rgb = new byte[w * h * 3];
                for (int i = 0; i < w * h; i++) {
                    int p = srcPix[i];
                    rgb[i * 3] = (byte) ((p >> 16) & 0xff);
                    rgb[i * 3 + 1] = (byte) ((p >> 8) & 0xff);
                    rgb[i * 3 + 2] = (byte) (p & 0xff);
                }
                srcPix = null;

                boolean isEmu = isEmulator();
                File[] mf = CustomModelStore.resolveFiles(ctx, modelBase);
                boolean wantGpu = !forceCpu && !isEmu;
                boolean gpuRecovered = wantGpu && EngineGuards.GpuWatch.recover(SRNative.runWatchTagFor(mf[1].getAbsolutePath()));
                if (gpuRecovered) wantGpu = false;
                String backend = SRNative.initModel(mf[0].getAbsolutePath(), mf[1].getAbsolutePath(), wantGpu, "auto", Math.max(1, modelScale));
                if (backend == null) throw new Exception("AI 模型加载失败，请尝试切换其他模型");

                // 与视频超分一致的低内存策略：模型输入按「目标尺寸 / 模型倍率」规划，避免把大图原尺寸硬塞给模型
                double inScale = Math.min(1.0, ((double) outW / Math.max(1, modelScale)) / w);
                inScale = Math.min(inScale, ((double) outH / Math.max(1, modelScale)) / h);
                int mw = Math.max(16, (int) Math.round(w * inScale));
                int mh = Math.max(16, (int) Math.round(h * inScale));
                int tileCap = EngineGuards.MemGuard.tileLimit(modelScale, EngineGuards.MemGuard.usableBytes(ctx, true));
                SRNative.setTileLimit(tileCap);
                long t0 = System.currentTimeMillis();
                byte[] srRgb = SRNative.processVideoFrame(rgb, w, h, mw, mh, outW, outH, softening);
                if (srRgb == null || srRgb.length != (long) outW * outH * 3) throw new Exception("超分推理返回异常");

                // 分条带转像素（不分配整幅 int[]，大图峰值内存降低约 1/3；输出尺寸严格保持用户设定）
                Bitmap srBmp = Bitmap.createBitmap(outW, outH, Bitmap.Config.ARGB_8888);
                int stripH = 64;
                int[] strip = new int[outW * stripH];
                for (int y = 0; y < outH; y += stripH) {
                    int rows = Math.min(stripH, outH - y);
                    int base = y * outW;
                    for (int i = 0, n = rows * outW; i < n; i++) {
                        int p = (base + i) * 3;
                        strip[i] = 0xff000000 | ((srRgb[p] & 0xff) << 16) | ((srRgb[p + 1] & 0xff) << 8) | (srRgb[p + 2] & 0xff);
                    }
                    srBmp.setPixels(strip, 0, outW, 0, y, outW, rows);
                }
                strip = null;
                srRgb = null;

                // 保存无损 PNG 到相册 Pictures/ZHYRS
                ContentValues v = new ContentValues();
                String name = "ZHYRS_图片超分_" + String.format("%.1f", scale).replaceAll("\\.0$", "") + "x_" + System.currentTimeMillis() + ".png";
                v.put(MediaStore.Images.Media.DISPLAY_NAME, name);
                v.put(MediaStore.Images.Media.MIME_TYPE, "image/png");
                if (Build.VERSION.SDK_INT >= 29) {
                    v.put(MediaStore.Images.Media.RELATIVE_PATH, "Pictures/ZHYRS");
                    v.put(MediaStore.Images.Media.IS_PENDING, 1);
                }
                Uri collection = MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY);
                Uri item = ctx.getContentResolver().insert(collection, v);
                if (item == null) throw new Exception("创建相册图片记录失败");
                pendingItem = item;
                try (OutputStream out = ctx.getContentResolver().openOutputStream(item, "w")) {
                    if (out == null) throw new Exception("无法写入 PNG 文件");
                    if (!srBmp.compress(Bitmap.CompressFormat.PNG, 100, out)) throw new Exception("PNG 编码失败");
                }
                if (Build.VERSION.SDK_INT >= 29) {
                    ContentValues done = new ContentValues();
                    done.put(MediaStore.Images.Media.IS_PENDING, 0);
                    ctx.getContentResolver().update(item, done, null, null);
                }
                pendingItem = null;

                long sizeBytes = (long) (itemBytes(ctx, item));
                double sizeMB = sizeBytes / 1048576.0;
                // 始终生成独立副本，避免 src 尺寸 <= 800 时返回原引用后被 recycle 掉
                Bitmap origP = independentCopy(src, 800);
                Bitmap srP = independentCopy(srBmp, 800);
                if (externalSrc == null) src.recycle();
                srBmp.recycle();
                Log.i("VideoSRApp", "图片放大完成 " + outW + "x" + outH + " 耗时 " + (System.currentTimeMillis() - t0) + "ms 后端 " + backend);
                cb.onDone(item, "相册 Pictures/ZHYRS", origP, srP, outW, outH, sizeMB);
            } catch (Throwable e) {
                if (pendingItem != null) {
                    try { ctx.getContentResolver().delete(pendingItem, null, null); } catch (Exception ignored) {}
                }
                String m = e.getMessage() != null ? e.getMessage() : e.toString();
                cb.onError(m);
            }
        }).start();
    }

    private static String queryName(Context ctx, Uri uri) {
        try (android.database.Cursor c = ctx.getContentResolver().query(uri, new String[]{MediaStore.MediaColumns.DISPLAY_NAME}, null, null, null)) {
            if (c != null && c.moveToFirst()) return c.getString(0) != null ? c.getString(0) : "";
        } catch (Exception ignored) {}
        return "";
    }

    private static long itemBytes(Context ctx, Uri item) {
        try (android.database.Cursor c = ctx.getContentResolver().query(item, new String[]{MediaStore.Images.Media.SIZE}, null, null, null)) {
            if (c != null && c.moveToFirst()) return c.getLong(0);
        } catch (Exception ignored) {}
        return 0;
    }

    private static Bitmap independentCopy(Bitmap b, int maxW) {
        if (b.getWidth() <= maxW) return b.copy(Bitmap.Config.ARGB_8888, false);
        int w = maxW, h = Math.max(2, Math.round(b.getHeight() * (w / (float) b.getWidth())));
        return Bitmap.createScaledBitmap(b, w, h, true);
    }

    public static boolean isEmulator() {
        String f = android.os.Build.FINGERPRINT, m = android.os.Build.MODEL, p = android.os.Build.PRODUCT;
        return (f != null && (f.contains("generic") || f.contains("emulator"))) ||
                (m != null && (m.contains("sdk_gphone") || m.contains("Emulator"))) ||
                (p != null && (p.contains("sdk") || p.contains("emulator")));
    }
}
