package com.videosr.app;

public class SRNative {
    static {
        System.loadLibrary("ncnn");
        System.loadLibrary("videosr_sr");
    }
    public static native String initModel(String paramPath, String binPath, boolean useGpu, String inputName, int scale);
    public static native byte[] processFrame(byte[] rgbBytes, int width, int height, int outW, int outH, float softening);
    public static native byte[] processVideoFrame(byte[] rgbBytes, int width, int height, int modelW, int modelH, int outW, int outH, float softening);
    public static native String probeModel(String paramPath, String binPath);
    public static native String backendInfo();
}
