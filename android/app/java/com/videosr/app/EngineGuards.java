package com.videosr.app;

import android.app.ActivityManager;
import android.content.ComponentCallbacks2;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.res.Configuration;
import android.os.Looper;

import java.lang.reflect.Method;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;

/**
 * 引擎稳定性底层防护（纯内部逻辑，不含任何界面控件）。
 * 机制思路参考开源项目 ALH Pro 的工程实践，由 ZHYRS 独立实现：
 *  - 固定单常驻原生推理线程（避免 OpenMP root 线程漂移与 Vulkan 线程局部资源跨线程销毁）
 *  - GPU 长耗时/驱动卡死落盘投毒标记（超过 12s 才落盘，正常完成即清除；异常退出后下次自动绕开 GPU）
 *  - 编解码背压截止线（首帧/常规帧/输入结束排空分级超时）与完整发布门禁（拒绝交付残缺成片）
 *  - 可用内存预算瓦片上限与内存紧张回调（只调内部计算分块大小，从不修改用户设定的输出分辨率）
 */
public final class EngineGuards {
    private EngineGuards() {}

    // ------------------------------------------------------------------
    // 1. 常驻单推理线程
    // ------------------------------------------------------------------
    public static final class InferenceThread {
        private static final LinkedBlockingQueue<Runnable> QUEUE = new LinkedBlockingQueue<>();
        private static final Thread WORKER;
        static {
            WORKER = new Thread(() -> {
                while (true) {
                    try {
                        Runnable r = QUEUE.take();
                        try { r.run(); } catch (Throwable t) {
                            android.util.Log.e("VideoSRGuard", "InferenceThread task error", t);
                        }
                    } catch (InterruptedException ignored) {
                        Thread.currentThread().interrupt();
                    }
                }
            }, "ZHYRS-NCNN-Infer");
            WORKER.setDaemon(true);
            WORKER.start();
        }

        private InferenceThread() {}

        public static <T> T invoke(Callable<T> work) throws Exception {
            return invoke(work, 0L);
        }

        public static <T> T invoke(Callable<T> work, long timeoutMs) throws Exception {
            if (Thread.currentThread() == WORKER) return work.call();
            final java.util.concurrent.FutureTask<T> fut = new java.util.concurrent.FutureTask<>(work);
            QUEUE.put(() -> fut.run());
            try {
                if (timeoutMs > 0) return fut.get(timeoutMs, TimeUnit.MILLISECONDS);
                return fut.get();
            } catch (java.util.concurrent.TimeoutException te) {
                fut.cancel(false);
                throw new Exception("原生推理调用超过 " + (timeoutMs / 1000) + " 秒未返回，已中止等待（若为驱动挂起，下次启动将自动回退稳定 CPU）");
            } catch (java.util.concurrent.ExecutionException ee) {
                Throwable c = ee.getCause();
                if (c instanceof Exception) throw (Exception) c;
                if (c instanceof Error) throw (Error) c;
                throw new Exception(String.valueOf(c));
            } catch (InterruptedException ie) {
                Thread.currentThread().interrupt();
                throw new Exception("任务线程被中断");
            }
        }

        public static boolean isWorkerThread() { return Thread.currentThread() == WORKER; }
    }

    // ------------------------------------------------------------------
    // 2. GPU 长耗时/卡死持久化投毒标记（不动用户设置项）
    // ------------------------------------------------------------------
    public static final class GpuWatch {
        private static final String PREF_FILE = "zhyrs_gpu_watch_internal";
        private static final long MARK_DELAY_MS = 12_000L;
        private static final long VALID_WINDOW_MS = 24 * 3600_000L;
        private static final ScheduledExecutorService SCHED = Executors.newSingleThreadScheduledExecutor(r -> {
            Thread t = new Thread(r, "ZHYRS-GpuWatch");
            t.setDaemon(true);
            return t;
        });
        private static final Object LOCK = new Object();
        private static final AtomicLong GEN = new AtomicLong(0);

        private GpuWatch() {}

        private static Context appCtx() { return AppCtx.get(); }

        private static SharedPreferences prefs() {
            Context c = appCtx();
            return c == null ? null : c.getSharedPreferences(PREF_FILE, Context.MODE_PRIVATE);
        }

        public static void begin(final String tag) {
            if (tag == null || tag.isEmpty()) return;
            final long myGen = GEN.incrementAndGet();
            SCHED.schedule(() -> {
                synchronized (LOCK) {
                    if (GEN.get() != myGen) return;
                    SharedPreferences p = prefs();
                    if (p != null) {
                        try {
                            long nowSec = System.currentTimeMillis() / 1000L;
                            p.edit().putLong(key(tag), nowSec).commit();
                            android.util.Log.w("VideoSRGuard", "GPU 调用超过 12 秒未完成，已记录保护标记 tag=" + tag);
                        } catch (Throwable ignored) {}
                    }
                }
            }, MARK_DELAY_MS, TimeUnit.MILLISECONDS);
        }

        public static void end(String tag) {
            if (tag == null || tag.isEmpty()) return;
            GEN.incrementAndGet();
            synchronized (LOCK) {
                SharedPreferences p = prefs();
                if (p != null) {
                    try {
                        String k = key(tag);
                        if (p.contains(k)) p.edit().remove(k).commit();
                    } catch (Throwable ignored) {}
                }
            }
        }

        /** 若上次对应 tag 有未清除的 GPU 进行中标记（24 小时内），返回 true 并消费该标记。 */
        public static boolean recover(String tag) {
            if (tag == null || tag.isEmpty()) return false;
            SharedPreferences p = prefs();
            if (p == null) return false;
            synchronized (LOCK) {
                try {
                    String k = key(tag);
                    long tsSec = p.getLong(k, 0L);
                    if (tsSec <= 0L) return false;
                    p.edit().remove(k).commit();
                    long nowMs = System.currentTimeMillis();
                    long delta = nowMs - tsSec * 1000L;
                    return delta >= -60_000L && delta < VALID_WINDOW_MS;
                } catch (Throwable t) {
                    return false;
                }
            }
        }

        private static String key(String tag) {
            return "pending_gpu_" + tag.replaceAll("[^A-Za-z0-9_.-]", "_");
        }
    }

    // ------------------------------------------------------------------
    // 3. 编解码截止线（区分背压与输入结束排空）与残片拒绝门禁
    // ------------------------------------------------------------------
    public static final class CodecDeadline {
        private long lastProgressMs;
        private long endInputMs = -1L;
        private final long firstLimitMs = 30_000L;
        private final long normalLimitMs = 20_000L;
        private final long eosLimitMs = 20_000L;
        private boolean hasProgress = false;

        public CodecDeadline(long nowMs) { this.lastProgressMs = nowMs; }

        public void onProgress(long nowMs) {
            lastProgressMs = nowMs;
            hasProgress = true;
        }

        public void onEndInput(long nowMs) {
            if (endInputMs < 0) endInputMs = nowMs;
        }

        public void check(boolean cancelled, long nowMs, String stage) throws Exception {
            if (cancelled) throw new InterruptedException("cancelled");
            // 背压不计时：只要有新帧解码产出或编码包写入 muxer 就会刷新 lastProgressMs；
            // 只有整条管线彻底停滞达到阈值（首帧 30s、稳态 20s）才判定超时，绝不误杀慢速 CPU 推理中的正常排空。
            long limit = hasProgress ? normalLimitMs : firstLimitMs;
            if (nowMs - lastProgressMs >= limit) {
                throw new Exception(stage + "超过 " + (limit / 1000) + " 秒无进展，已自动中止防卡死");
            }
        }

        public static void requireComplete(boolean submitted, boolean received, boolean started) {
            if (!submitted || !received || !started) {
                throw new IllegalArgumentException("编码未完整结束，已拒绝发布残缺文件");
            }
        }
    }

    // ------------------------------------------------------------------
    // 4. 可用内存预算与瓦片上限（只改内部分块，不改输出尺寸）
    // ------------------------------------------------------------------
    public static final class MemGuard {
        private static final long MIB = 1L << 20;
        private static long cachedUsable = -1L;
        private static long cachedAtMs = 0L;
        private static volatile long trimUntilMs = 0L;
        private static volatile boolean callbacksRegistered = false;

        private MemGuard() {}

        public static void ensureRegistered(Context ctx) {
            if (callbacksRegistered || ctx == null) return;
            synchronized (MemGuard.class) {
                if (callbacksRegistered) return;
                try {
                    ctx.getApplicationContext().registerComponentCallbacks(new ComponentCallbacks2() {
                        @Override public void onTrimMemory(int level) { notifyTrim(level); }
                        @Override public void onConfigurationChanged(Configuration newConfig) {}
                        @Override public void onLowMemory() { trimUntilMs = System.currentTimeMillis() + 15000L; }
                    });
                    callbacksRegistered = true;
                } catch (Throwable ignored) {}
            }
        }

        public static void notifyTrim(int level) {
            // TRIM_MEMORY_RUNNING_LOW(5)/CRITICAL(10)、BACKGROUND(40) 及以上触发紧张窗口
            if ((level >= 5 && level < 20) || level >= 40) {
                trimUntilMs = System.currentTimeMillis() + 15000L;
            }
        }

        public static boolean trimRequested() {
            return System.currentTimeMillis() < trimUntilMs;
        }

        /** 可用预算 = availMem - threshold - clamp(totalMem/32, 96MB, 256MB)，500ms 缓存。 */
        public static long usableBytes(Context ctx, boolean refresh) {
            long now = System.currentTimeMillis();
            if (!refresh && now - cachedAtMs < 500L) return cachedUsable;
            cachedAtMs = now;
            cachedUsable = -1L;
            try {
                Context c = ctx != null ? ctx : appCtxSafe();
                if (c == null) return -1L;
                ActivityManager am = (ActivityManager) c.getSystemService(Context.ACTIVITY_SERVICE);
                if (am == null) return -1L;
                ActivityManager.MemoryInfo mi = new ActivityManager.MemoryInfo();
                am.getMemoryInfo(mi);
                if (mi.lowMemory) {
                    cachedUsable = 0L;
                    return 0L;
                }
                long reserve = Math.max(96 * MIB, Math.min(256 * MIB, mi.totalMem / 32L));
                cachedUsable = Math.max(0L, mi.availMem - Math.max(0L, mi.threshold) - reserve);
            } catch (Throwable ignored) {}
            return cachedUsable;
        }

        /**
         * 返回内部瓦片边长上限：只取 {192, 256, 320}（均为 32 倍数，兼容 NCNN packing）。
         * 降低瓦片尺寸只减少单块中间张量峰值内存，最终输出像素仍严格按用户目标尺寸缩放拼贴。
         */
        public static int tileLimit(int modelScale, long usableBytes) {
            boolean low = trimRequested() || (usableBytes >= 0 && usableBytes < 512 * MIB);
            if (low) return 192;
            if (usableBytes < 0) return 256;
            long g = 1024 * MIB;
            if (modelScale >= 4) {
                if (usableBytes >= 4 * g) return 320;
                if (usableBytes >= 1536 * MIB) return 256;
                return 192;
            }
            if (usableBytes >= 3 * g) return 320;
            if (usableBytes >= 1536 * MIB) return 256;
            return 192;
        }

        private static Context appCtxSafe() { return AppCtx.get(); }
    }

    // ------------------------------------------------------------------
    // 内部工具：取 Application Context（无需修改 Activity 或 Application 声明）
    // ------------------------------------------------------------------
    public static final class AppCtx {
        private static volatile Context cached;
        private AppCtx() {}
        public static Context get() {
            if (cached != null) return cached;
            try {
                Class<?> at = Class.forName("android.app.ActivityThread");
                Method m = at.getMethod("currentApplication");
                Object app = m.invoke(null);
                if (app instanceof Context) {
                    cached = ((Context) app).getApplicationContext();
                    if (cached != null) MemGuard.ensureRegistered(cached);
                    return cached;
                }
            } catch (Throwable ignored) {}
            return null;
        }
        public static void set(Context c) {
            if (c != null) {
                cached = c.getApplicationContext();
                MemGuard.ensureRegistered(cached);
            }
        }
    }
}
