package com.videosr.app;

import android.app.ActivityManager;
import android.content.Context;
import android.content.SharedPreferences;
import android.net.Uri;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.ArrayList;
import java.util.Enumeration;
import java.util.List;
import java.util.Locale;
import java.util.UUID;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;

public class CustomModelStore {
    public static final long MAX_BYTES = 2_000_000_000L; // 2GB 上限
    private static final String TAG = "VideoSR_Models";
    private static final String PREF = "vsr_custom_models";
    private static final String KEY_JSON = "records_v1";

    public static class Record {
        public String id;
        public String title;
        public int scale;
        public String inputName;
        public long bytes;
    }

    private static File rootDir(Context ctx) {
        File d = new File(ctx.getFilesDir(), "custom_models");
        if (!d.exists()) d.mkdirs();
        return d;
    }

    public static String formatSize(long bytes) {
        double mb = bytes / 1_000_000.0;
        if (mb >= 1000) return String.format(Locale.US, "%.2f GB", mb / 1000.0);
        if (mb >= 1) return String.format(Locale.US, "%.1f MB", mb);
        return String.format(Locale.US, "%.0f KB", bytes / 1000.0);
    }

    public static synchronized List<Record> list(Context ctx) {
        List<Record> out = new ArrayList<>();
        try {
            SharedPreferences sp = ctx.getSharedPreferences(PREF, Context.MODE_PRIVATE);
            JSONArray arr = new JSONArray(sp.getString(KEY_JSON, "[]"));
            for (int i = 0; i < arr.length(); i++) {
                JSONObject o = arr.getJSONObject(i);
                String id = o.getString("id");
                File p = new File(rootDir(ctx), id + ".param");
                File b = new File(rootDir(ctx), id + ".bin");
                if (!p.exists() || !b.exists()) continue;
                Record r = new Record();
                r.id = id;
                r.title = o.getString("title");
                r.scale = o.getInt("scale");
                r.inputName = o.optString("inputName", "auto");
                r.bytes = o.getLong("bytes");
                out.add(r);
            }
        } catch (Exception e) {
            Log.e(TAG, "load records failed", e);
        }
        return out;
    }

    private static synchronized void saveList(Context ctx, List<Record> list) {
        JSONArray arr = new JSONArray();
        try {
            for (Record r : list) {
                JSONObject o = new JSONObject();
                o.put("id", r.id);
                o.put("title", r.title);
                o.put("scale", r.scale);
                o.put("inputName", r.inputName);
                o.put("bytes", r.bytes);
                arr.put(o);
            }
        } catch (Exception ignored) {}
        ctx.getSharedPreferences(PREF, Context.MODE_PRIVATE).edit().putString(KEY_JSON, arr.toString()).apply();
    }

    public static synchronized void delete(Context ctx, String id) {
        File d = rootDir(ctx);
        new File(d, id + ".param").delete();
        new File(d, id + ".bin").delete();
        List<Record> list = list(ctx);
        List<Record> kept = new ArrayList<>();
        for (Record r : list) if (!r.id.equals(id)) kept.add(r);
        saveList(ctx, kept);
    }

    /** 根据 modelBase 解析出 param/bin 文件；内置模型释放 assets，外部模型直接返回已存路径 */
    public static File[] resolveFiles(Context ctx, String modelBase) throws Exception {
        if (modelBase.startsWith("custom:")) {
            String id = modelBase.substring("custom:".length());
            File p = new File(rootDir(ctx), id + ".param");
            File b = new File(rootDir(ctx), id + ".bin");
            if (!p.exists() || !b.exists()) throw new Exception("找不到自定义模型文件，可能已被删除");
            return new File[]{p, b};
        }
        File modelDir = new File(ctx.getFilesDir(), "models");
        modelDir.mkdirs();
        String[] exts = {".param", ".bin"};
        for (String ext : exts) {
            String assetName = "models/" + modelBase + ext;
            File target = new File(modelDir, modelBase + ext);
            try (InputStream in = ctx.getAssets().open(assetName);
                 FileOutputStream outStream = new FileOutputStream(target)) {
                byte[] buf = new byte[65536];
                int n;
                while ((n = in.read(buf)) > 0) outStream.write(buf, 0, n);
            }
        }
        return new File[]{new File(modelDir, modelBase + ".param"), new File(modelDir, modelBase + ".bin")};
    }

    private static long copyStream(InputStream in, OutputStream out, long limit) throws Exception {
        byte[] buf = new byte[65536];
        long total = 0;
        int n;
        while ((n = in.read(buf)) > 0) {
            total += n;
            if (total > limit) throw new Exception("模型体积超过 2GB 上限");
            out.write(buf, 0, n);
        }
        return total;
    }

    private static boolean isJunkEntry(String name) {
        if (name == null || name.endsWith("/")) return true;
        if (name.startsWith("__MACOSX/") || name.contains("/__MACOSX/")) return true;
        String last = name.substring(name.lastIndexOf('/') + 1);
        return last.startsWith(".");
    }

    public static Record importFromZip(Context ctx, Uri zipUri) throws Exception {
        // 内存预检
        ActivityManager am = (ActivityManager) ctx.getSystemService(Context.ACTIVITY_SERVICE);
        long availMem = 0;
        if (am != null) {
            ActivityManager.MemoryInfo mi = new ActivityManager.MemoryInfo();
            am.getMemoryInfo(mi);
            availMem = mi.availMem;
        }

        File tmpZip = new File(ctx.getCacheDir(), "model_import_" + System.currentTimeMillis() + ".zip");
        try (InputStream in = ctx.getContentResolver().openInputStream(zipUri)) {
            if (in == null) throw new Exception("无法读取所选文件");
            try (FileOutputStream out = new FileOutputStream(tmpZip)) {
                copyStream(in, out, MAX_BYTES);
            }
        }

        File stage = new File(rootDir(ctx), "_stage_" + UUID.randomUUID().toString());
        stage.mkdirs();
        try {
            File paramOut = new File(stage, "model.param");
            File binOut = new File(stage, "model.bin");
            String baseNameHint = tmpZip.getName();

            try (ZipFile zf = new ZipFile(tmpZip)) {
                ZipEntry paramEntry = null;
                ZipEntry binEntry = null;
                Enumeration<? extends ZipEntry> en = zf.entries();
                List<ZipEntry> binCandidates = new ArrayList<>();
                while (en.hasMoreElements()) {
                    ZipEntry e = en.nextElement();
                    if (isJunkEntry(e.getName())) continue;
                    String lower = e.getName().toLowerCase(Locale.US);
                    if (lower.endsWith(".param") && paramEntry == null) {
                        paramEntry = e;
                    } else if (lower.endsWith(".bin")) {
                        binCandidates.add(e);
                    }
                }
                if (paramEntry == null) throw new Exception("zip 内没有找到 .param 网络结构文件");
                String pName = paramEntry.getName();
                int slash = pName.lastIndexOf('/');
                String dirPart = slash >= 0 ? pName.substring(0, slash + 1) : "";
                String stem = pName.substring(slash + 1, pName.length() - 6);
                for (ZipEntry b : binCandidates) {
                    String bName = b.getName();
                    if (bName.equals(dirPart + stem + ".bin") || bName.equalsIgnoreCase(dirPart + stem + ".bin")) {
                        binEntry = b;
                        break;
                    }
                }
                if (binEntry == null && binCandidates.size() == 1) binEntry = binCandidates.get(0);
                if (binEntry == null) throw new Exception("zip 内未找到与 .param 同名配对的 .bin 权重文件");

                long expectedSum = 0;
                if (paramEntry.getSize() >= 0) expectedSum += paramEntry.getSize();
                if (binEntry.getSize() >= 0) expectedSum += binEntry.getSize();
                if (expectedSum > MAX_BYTES) throw new Exception("解压后模型体积 " + formatSize(expectedSum) + " 超过 2GB 上限");

                baseNameHint = new File(pName).getName().replaceAll("(?i)\\.param$", "");

                try (InputStream pin = zf.getInputStream(paramEntry);
                     FileOutputStream pout = new FileOutputStream(paramOut)) {
                    copyStream(pin, pout, MAX_BYTES);
                }
                try (InputStream binIn = zf.getInputStream(binEntry);
                     FileOutputStream bout = new FileOutputStream(binOut)) {
                    copyStream(binIn, bout, MAX_BYTES);
                }
            }

            long totalBytes = paramOut.length() + binOut.length();
            if (totalBytes <= 0 || totalBytes > MAX_BYTES) throw new Exception("模型体积异常或超过 2GB 上限");
            long binBytes = binOut.length();
            if (availMem > 0 && binBytes > (long) (availMem * 0.7)) {
                throw new Exception("当前可用内存约 " + formatSize(availMem) + "，不足以安全加载这个 " + formatSize(binBytes) + " 的大模型。请关闭后台其他 App 后重试。");
            }

            // JNI 试跑 64x64 瓦片验证模型算子支持
            String probe = SRNative.probeModel(paramOut.getAbsolutePath(), binOut.getAbsolutePath());
            if (probe == null || !probe.startsWith("OK|")) {
                String msg = probe != null ? probe.replace("ERR:", "") : "模型试跑返回异常";
                throw new Exception(msg);
            }
            String[] parts = probe.split("\\|");
            String inName = parts.length > 1 ? parts[1] : "auto";
            int scale = 4;
            try { scale = Math.max(1, Integer.parseInt(parts[3])); } catch (Exception ignored) {}

            // 提交到正式目录
            String id = UUID.randomUUID().toString().replace("-", "");
            File finalParam = new File(rootDir(ctx), id + ".param");
            File finalBin = new File(rootDir(ctx), id + ".bin");
            if (!paramOut.renameTo(finalParam)) {
                java.nio.file.Files.copy(paramOut.toPath(), finalParam.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING);
            }
            if (!binOut.renameTo(finalBin)) {
                java.nio.file.Files.copy(binOut.toPath(), finalBin.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING);
            }

            Record rec = new Record();
            rec.id = id;
            String clean = baseNameHint.replace("_", " ").trim();
            rec.title = clean.length() > 24 ? clean.substring(0, 24) : clean;
            if (rec.title.isEmpty()) rec.title = "自定义模型";
            rec.scale = scale;
            rec.inputName = inName;
            rec.bytes = totalBytes;
            List<Record> list = list(ctx);
            list.add(rec);
            saveList(ctx, list);
            return rec;
        } finally {
            deleteRecursive(stage);
            tmpZip.delete();
        }
    }

    private static void deleteRecursive(File f) {
        if (f == null || !f.exists()) return;
        if (f.isDirectory()) {
            File[] kids = f.listFiles();
            if (kids != null) for (File k : kids) deleteRecursive(k);
        }
        f.delete();
    }
}
