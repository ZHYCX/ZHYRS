#include <jni.h>
#include <mutex>
#include <string>
#include <vector>
#include <android/log.h>

#include "net.h"
#include "gpu.h"
#include "mat.h"

#define LOG_TAG "VideoSR_JNI"
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)

static ncnn::Net* g_net = nullptr;
static std::mutex g_mutex;
static bool g_gpu_inited = false;
static bool g_use_gpu = false;
static std::string g_in_name = "data";

extern "C" JNIEXPORT jstring JNICALL
Java_com_videosr_app_SRNative_initModel(JNIEnv* env, jclass, jstring jparam, jstring jbin, jboolean useGpu, jstring jInName) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (useGpu && !g_gpu_inited) {
        int ret = ncnn::create_gpu_instance();
        LOGI("ncnn create_gpu_instance ret=%d count=%d", ret, ncnn::get_gpu_count());
        g_gpu_inited = true;
    }
    if (g_net) {
        g_net->clear();
        delete g_net;
        g_net = nullptr;
    }

    ncnn::Net* net = new ncnn::Net();
    bool gpu = useGpu && (ncnn::get_gpu_count() > 0);
    net->opt.use_vulkan_compute = gpu;
    net->opt.use_fp16_arithmetic = gpu;
    net->opt.use_fp16_storage = gpu;
    net->opt.use_packing_layout = true;
    net->opt.num_threads = 4;

    const char* cp = env->GetStringUTFChars(jparam, nullptr);
    const char* cb = env->GetStringUTFChars(jbin, nullptr);
    int r1 = net->load_param(cp);
    int r2 = net->load_model(cb);
    LOGI("load_param=%d load_model=%d gpu=%d", r1, r2, (int)gpu);
    env->ReleaseStringUTFChars(jparam, cp);
    env->ReleaseStringUTFChars(jbin, cb);

    if (r1 != 0 || r2 != 0) {
        delete net;
        return nullptr;
    }
    g_net = net;
    g_use_gpu = gpu;
    const char* cin = env->GetStringUTFChars(jInName, nullptr);
    g_in_name = std::string(cin);
    env->ReleaseStringUTFChars(jInName, cin);
    return env->NewStringUTF(gpu ? "GPU (Vulkan)" : "CPU (多线程)");
}

extern "C" JNIEXPORT jbyteArray JNICALL
Java_com_videosr_app_SRNative_processFrame(JNIEnv* env, jclass, jbyteArray jrgb, jint w, jint h) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (!g_net) return nullptr;

    jsize len = env->GetArrayLength(jrgb);
    if (len < w * h * 3) return nullptr;
    std::vector<unsigned char> buf(len);
    env->GetByteArrayRegion(jrgb, 0, len, reinterpret_cast<jbyte*>(buf.data()));

    ncnn::Mat in = ncnn::Mat::from_pixels(buf.data(), ncnn::Mat::PIXEL_RGB, w, h);
    const float mean_vals[3] = {0.f, 0.f, 0.f};
    const float norm_vals[3] = {1 / 255.f, 1 / 255.f, 1 / 255.f};
    in.substract_mean_normalize(mean_vals, norm_vals);

    ncnn::Mat out;
    {
        ncnn::Extractor ex = g_net->create_extractor();
        ex.set_light_mode(true);
        if (ex.input(g_in_name.c_str(), in) != 0) {
            LOGE("extractor input failed");
            return nullptr;
        }
        if (ex.extract("output", out) != 0) {
            LOGE("extractor extract failed");
            return nullptr;
        }
    }

    const int pw = out.w * out.h;
    for (int q = 0; q < out.c; q++) {
        ncnn::Mat ch = out.channel(q);
        float* ptr = (float*)ch.data;
        for (int i = 0; i < pw; i++) {
            float v = ptr[i] * 255.f;
            ptr[i] = v < 0.f ? 0.f : (v > 255.f ? 255.f : v);
        }
    }

    std::vector<unsigned char> outRgb((size_t)out.w * out.h * 3);
    out.to_pixels(outRgb.data(), ncnn::Mat::PIXEL_RGB);

    jbyteArray res = env->NewByteArray((jsize)outRgb.size());
    if (res) {
        env->SetByteArrayRegion(res, 0, (jsize)outRgb.size(), reinterpret_cast<const jbyte*>(outRgb.data()));
    }
    return res;
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_videosr_app_SRNative_backendInfo(JNIEnv* env, jclass) {
    std::lock_guard<std::mutex> lock(g_mutex);
    return env->NewStringUTF(g_use_gpu ? "GPU (Vulkan)" : "CPU (多线程)");
}
