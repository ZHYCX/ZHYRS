package com.videosr.app;

/**
 * JNI 超分接口的 Java 包装层（保持对外方法签名不变）。
 * 所有 NCNN 调用统一经由唯一常驻推理线程执行，避免 OpenMP root 线程随临时 Thread 退出而失效；
 * GPU 模式下自动挂接 12 秒落盘投毒标记，驱动异常卡死导致进程被杀时下次自动切 CPU。
 */
public class SRNative {
    static {
        System.loadLibrary("ncnn");
        System.loadLibrary("videosr_sr");
    }

    private static volatile boolean gpuActive = false;
    private static volatile String currentWatchTag = "";

    private static native String nativeInitModel(String paramPath, String binPath, boolean useGpu, String inputName, int scale);
    private static native byte[] nativeProcessFrame(byte[] rgbBytes, int width, int height, int outW, int outH, float softening);
    private static native byte[] nativeProcessVideoFrame(byte[] rgbBytes, int width, int height, int modelW, int modelH, int outW, int outH, float softening);
    private static native String nativeProbeModel(String paramPath, String binPath);
    private static native String nativeBackendInfo();
    private static native boolean nativeIsGpu();
    private static native int nativeSetTileLimit(int tileEdge);

    public static String initModel(final String paramPath, final String binPath, final boolean useGpu,
                                  final String inputName, final int scale) {
        final String tag = watchTagOf(binPath);
        final boolean watchThis = useGpu;
        try {
            return EngineGuards.InferenceThread.invoke(() -> {
                String tagForWatch = "init_" + tag;
                if (watchThis) EngineGuards.GpuWatch.begin(tagForWatch);
                try {
                    String res = nativeInitModel(paramPath, binPath, useGpu, inputName, scale);
                    gpuActive = nativeIsGpu();
                    currentWatchTag = "run_" + tag;
                    return res;
                } finally {
                    if (watchThis) EngineGuards.GpuWatch.end(tagForWatch);
                }
            }, 180_000L);
        } catch (Throwable t) {
            gpuActive = false;
            return null;
        }
    }

    public static byte[] processFrame(final byte[] rgbBytes, final int width, final int height,
                                      final int outW, final int outH, final float softening) {
        try {
            return EngineGuards.InferenceThread.invoke(() -> runWatchedFrame(() -> nativeProcessFrame(rgbBytes, width, height, outW, outH, softening)), 180_000L);
        } catch (Throwable t) {
            android.util.Log.e("VideoSRGuard", "processFrame failed", t);
            return null;
        }
    }

    public static byte[] processVideoFrame(final byte[] rgbBytes, final int width, final int height,
                                           final int modelW, final int modelH, final int outW, final int outH, final float softening) {
        try {
            return EngineGuards.InferenceThread.invoke(() -> runWatchedFrame(() -> nativeProcessVideoFrame(rgbBytes, width, height, modelW, modelH, outW, outH, softening)), 180_000L);
        } catch (Throwable t) {
            android.util.Log.e("VideoSRGuard", "processVideoFrame failed", t);
            return null;
        }
    }

    private interface FrameCall { byte[] run(); }

    private static byte[] runWatchedFrame(FrameCall call) {
        boolean watch = gpuActive && !currentWatchTag.isEmpty();
        String tag = currentWatchTag;
        if (watch) EngineGuards.GpuWatch.begin(tag);
        try {
            byte[] r = call.run();
            boolean stillGpu;
            try { stillGpu = nativeIsGpu(); } catch (Throwable ignored) { stillGpu = false; }
            gpuActive = stillGpu;
            return r;
        } finally {
            if (watch) EngineGuards.GpuWatch.end(tag);
        }
    }

    public static String probeModel(final String paramPath, final String binPath) {
        try {
            return EngineGuards.InferenceThread.invoke(() -> nativeProbeModel(paramPath, binPath), 60_000L);
        } catch (Throwable t) {
            return "ERR:模型试跑超时或异常：" + t.getMessage();
        }
    }

    public static String backendInfo() {
        try {
            return EngineGuards.InferenceThread.invoke(SRNative::nativeBackendInfo, 15_000L);
        } catch (Throwable t) {
            return gpuActive ? "GPU (Vulkan)" : "CPU (多线程)";
        }
    }

    /** 设置后续帧内部瓦片边长上限（不影响当前正在拼贴的帧，也不改变最终输出分辨率）。 */
    public static void setTileLimit(final int tileEdge) {
        if (tileEdge <= 0) return;
        try {
            if (EngineGuards.InferenceThread.isWorkerThread()) {
                nativeSetTileLimit(tileEdge);
            } else {
                EngineGuards.InferenceThread.invoke(() -> nativeSetTileLimit(tileEdge), 10_000L);
            }
        } catch (Throwable ignored) {}
    }

    /** 与运行时 GPU 投毒标记一致的外部查询 key（供下次启动自动绕过问题模型 GPU）。 */
    public static String runWatchTagFor(String binPath) {
        return "run_" + watchTagOf(binPath);
    }

    private static String watchTagOf(String binPath) {
        if (binPath == null) return "default";
        int i = binPath.lastIndexOf('/');
        String s = (i >= 0) ? binPath.substring(i + 1) : binPath;
        return s.length() > 60 ? s.substring(s.length() - 60) : s;
    }
}
