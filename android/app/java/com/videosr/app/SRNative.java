package com.videosr.app;

public class SRNative {
    static {
        System.loadLibrary("ncnn");
        System.loadLibrary("videosr_sr");
    }
    public static native String initModel(String paramPath, String binPath, boolean useGpu, String inputName);
    public static native byte[] processFrame(byte[] rgbBytes, int width, int height);
    public static native String backendInfo();
}
