#include <jni.h>
#include <mutex>
#include <string>
#include <vector>
#include <cmath>
#include <algorithm>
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
static std::string g_out_name = "output";
static int g_scale = 4;

extern "C" JNIEXPORT jstring JNICALL
Java_com_videosr_app_SRNative_initModel(JNIEnv* env, jclass, jstring jparam, jstring jbin, jboolean useGpu, jstring jInName, jint modelScale) {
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
    int r1 = -1, r2 = -1;
    try {
        r1 = net->load_param(cp);
        r2 = net->load_model(cb);
    } catch (...) {
        delete net;
        return nullptr;
    }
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
    std::string reqIn = std::string(cin);
    env->ReleaseStringUTFChars(jInName, cin);
    if (reqIn.empty() || reqIn == "auto") {
        const std::vector<const char*>& ins = net->input_names();
        g_in_name = (!ins.empty() && ins[0]) ? ins[0] : "data";
    } else {
        g_in_name = reqIn;
    }
    const std::vector<const char*>& outs = net->output_names();
    g_out_name = (!outs.empty() && outs[0]) ? outs[0] : "output";
    g_scale = modelScale > 0 ? modelScale : 4;
    LOGI("blob names in=%s out=%s scale=%d", g_in_name.c_str(), g_out_name.c_str(), g_scale);
    return env->NewStringUTF(gpu ? "GPU (Vulkan)" : "CPU (多线程)");
}

static inline int reflectIdx(int i, int n) {
    if (n <= 1) return 0;
    int period = 2 * (n - 1);
    int x = ((i % period) + period) % period;
    return x < n ? x : period - x;
}

static void positionsFor(int len, int T, int stride, std::vector<int>& out) {
    out.clear();
    if (len <= T) { out.push_back(0); return; }
    for (int p = 0; p <= len - T; p += stride) out.push_back(p);
    if (out.back() != len - T) out.push_back(len - T);
}

// 瓦片超分 + 无缝拼贴：单次模型推理只在 256x256 小瓦片上跑，显存占用恒定
static jbyteArray processFrameInternal(JNIEnv* env, jbyteArray jrgb, jint w, jint h, jint targetW, jint targetH, jfloat softening) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (!g_net) return nullptr;

    jsize len = env->GetArrayLength(jrgb);
    if (len < (jsize)(w * h * 3)) { LOGE("input size mismatch"); return nullptr; }
    std::vector<unsigned char> buf(len);
    env->GetByteArrayRegion(jrgb, 0, len, reinterpret_cast<jbyte*>(buf.data()));

    // 整帧转为 float RGB (0..1) 便于按任意坐标取瓦片
    ncnn::Mat inFull = ncnn::Mat::from_pixels(buf.data(), ncnn::Mat::PIXEL_RGB, w, h);
    const float mean_vals[3] = {0.f, 0.f, 0.f};
    const float norm_vals[3] = {1 / 255.f, 1 / 255.f, 1 / 255.f};
    inFull.substract_mean_normalize(mean_vals, norm_vals);

    const int s = g_scale;
    const int T = 256, margin = 32, stride = T - 2 * margin; // 192
    const long long nativeW = (long long)w * s, nativeH = (long long)h * s;
    if (w <= 0 || h <= 0 || nativeW * nativeH > 64LL * 1024 * 1024) {
        LOGE("native output too large %lld x %lld", nativeW, nativeH);
        return nullptr;
    }
    std::vector<unsigned char> nativeOut((size_t)nativeW * nativeH * 3, 0);

    std::vector<int> xs, ys;
    positionsFor(w, T, stride, xs);
    positionsFor(h, T, stride, ys);

    ncnn::Mat tile(T, T, 3, (size_t)4u);
    if (tile.empty()) return nullptr;

    std::vector<unsigned char> tileBytes((size_t)T * s * T * s * 3, 0);
    int tileIdx = 0, tileTotal = (int)(xs.size() * ys.size());

    for (size_t iy = 0; iy < ys.size(); iy++) {
        int y0 = ys[iy];
        int vy0 = (iy == 0) ? 0 : margin;
        int vy1 = (iy + 1 == ys.size()) ? T : (T - margin);
        for (size_t ix = 0; ix < xs.size(); ix++) {
            int x0 = xs[ix];
            int vx0 = (ix == 0) ? 0 : margin;
            int vx1 = (ix + 1 == xs.size()) ? T : (T - margin);

            // 组装瓦片输入 (BGR->RGB float CHW)
            for (int c = 0; c < 3; c++) {
                ncnn::Mat ch = tile.channel(c);
                float* dp = (float*)ch.data;
                for (int r = 0; r < T; r++) {
                    int sy = reflectIdx(y0 + r, h);
                    const float* srcRow = (const float*)inFull.channel(c).data + sy * w;
                    float* dstRow = dp + r * T;
                    for (int col = 0; col < T; col++) {
                        int sx = reflectIdx(x0 + col, w);
                        dstRow[col] = srcRow[sx];
                    }
                }
            }

            ncnn::Mat out;
            {
                ncnn::Extractor ex = g_net->create_extractor();
                ex.set_light_mode(true);
                if (ex.input(g_in_name.c_str(), tile) != 0) {
                    LOGE("extractor input failed");
                    return nullptr;
                }
                int er = -1;
                try { er = ex.extract(g_out_name.c_str(), out); } catch (...) { er = -99; }
                if (er != 0) {
                    LOGE("extractor extract failed");
                    return nullptr;
                }
            }

            if (out.empty() || out.c != 3) { LOGE("bad output c=%d", out.c); return nullptr; }

            int ow = out.w, oh = out.h;
            int scaleX = ow / T;  // 模型输出倍率（正常等于 s）
            if (scaleX <= 0) scaleX = s;
            int pw = ow * oh;
            for (int q = 0; q < out.c; q++) {
                float* ptr = (float*)out.channel(q).data;
                for (int i = 0; i < pw; i++) {
                    float v = ptr[i] * 255.f;
                    ptr[i] = v < 0.f ? 0.f : (v > 255.f ? 255.f : v);
                }
            }
            tileBytes.assign((size_t)ow * oh * 3, 0);
            out.to_pixels(tileBytes.data(), ncnn::Mat::PIXEL_RGB);

            // 把有效区域（去掉边缘重叠带）写进原生超分大图
            int dstX0 = x0 + vx0, dstY0 = y0 + vy0;
            int dstW = vx1 - vx0, dstH = vy1 - vy0;
            // 严格 1:1 写回该瓦片的有效区（去掉边缘重叠带，保证相邻块刚好衔接）
            int scaleOut = (T > 0 && ow % T == 0) ? (ow / T) : s;
            int copyW = dstW * scaleOut, copyH = dstH * scaleOut;
            int srcCX0 = vx0 * scaleOut, srcCY0 = vy0 * scaleOut;
            for (int r = 0; r < copyH; r++) {
                int dy = dstY0 * scaleOut + r;
                if (dy >= nativeH || r + srcCY0 >= oh) break;
                unsigned char* dstRow = nativeOut.data() + ((size_t)dy * nativeW + (size_t)dstX0 * scaleOut) * 3;
                const unsigned char* srcRow = tileBytes.data() + ((size_t)(r + srcCY0) * ow + srcCX0) * 3;
                int maxBytes = ow * 3 - srcCX0 * 3;
                int rowBytes = copyW * 3 < maxBytes ? copyW * 3 : maxBytes;
                int availDst = (nativeW - dstX0 * scaleOut) * 3;
                if (rowBytes > availDst) rowBytes = availDst;
                if (rowBytes > 0) memcpy(dstRow, srcRow, rowBytes);
            }
            tileIdx++;
        }
    }

    // 按需缩放到用户选择的目标分辨率
    int outW = targetW > 0 ? targetW : nativeW;
    int outH = targetH > 0 ? targetH : nativeH;
    std::vector<unsigned char> finalRgb((size_t)outW * outH * 3, 0);
    if (outW == nativeW && outH == nativeH) {
        finalRgb.swap(nativeOut);
    } else {
        ncnn::resize_bilinear_c3(nativeOut.data(), nativeW, nativeH, finalRgb.data(), outW, outH);
    }

    // 柔化去锐化过冲：高斯去光晕 + 原图双线性参考回混
    const float soft = std::min(0.85f, std::max(0.f, (float)softening));
    if (soft > 0.001f) {
        const int pixels = outW * outH;
        std::vector<float> srF((size_t)pixels * 3);
        for (int i = 0; i < pixels * 3; i++) srF[i] = (float)finalRgb[i] * (1.f / 255.f);

        const float sigma = 1.05f;
        float kw[7], ksum = 0.f;
        for (int k = 0; k < 7; k++) {
            float d = (float)(k - 3);
            kw[k] = std::exp(-(d * d) / (2.f * sigma * sigma));
            ksum += kw[k];
        }
        for (int k = 0; k < 7; k++) kw[k] /= ksum;

        std::vector<float> tmp((size_t)pixels * 3);
        const int strideF = outW * 3;
        for (int y = 0; y < outH; y++) {
            const float* row = srF.data() + (size_t)y * strideF;
            float* dst = tmp.data() + (size_t)y * strideF;
            for (int x = 0; x < outW; x++) {
                float s0 = 0.f, s1 = 0.f, s2 = 0.f;
                for (int k = 0; k < 7; k++) {
                    int xx = std::min(outW - 1, std::max(0, x + k - 3));
                    const float* p = row + xx * 3;
                    s0 += p[0] * kw[k]; s1 += p[1] * kw[k]; s2 += p[2] * kw[k];
                }
                dst[x * 3] = s0; dst[x * 3 + 1] = s1; dst[x * 3 + 2] = s2;
            }
        }

        const float wb = 0.8f * soft, wo = 0.35f * soft, wr = std::max(0.f, 1.f - wb - wo);
        const float stepX = (float)w / (float)outW, stepY = (float)h / (float)outH;
        for (int y = 0; y < outH; y++) {
            float fy = (y + 0.5f) * stepY - 0.5f;
            int sy0 = std::max(0, std::min(h - 1, (int)std::floor(fy)));
            int sy1 = std::min(h - 1, sy0 + 1);
            float wy = std::max(0.f, std::min(1.f, fy - std::floor(fy)));
            const unsigned char* r0 = buf.data() + (size_t)sy0 * w * 3;
            const unsigned char* r1 = buf.data() + (size_t)sy1 * w * 3;
            unsigned char* dstRow = finalRgb.data() + (size_t)y * outW * 3;
            for (int x = 0; x < outW; x++) {
                const int o = y * strideF + x * 3;
                float b0 = 0.f, b1 = 0.f, b2 = 0.f;
                for (int k = 0; k < 7; k++) {
                    int yy = std::min(outH - 1, std::max(0, y + k - 3));
                    const float* p = tmp.data() + (size_t)yy * strideF + x * 3;
                    b0 += p[0] * kw[k]; b1 += p[1] * kw[k]; b2 += p[2] * kw[k];
                }
                float fx = (x + 0.5f) * stepX - 0.5f;
                int sx0 = std::max(0, std::min(w - 1, (int)std::floor(fx)));
                int sx1 = std::min(w - 1, sx0 + 1);
                float wx = std::max(0.f, std::min(1.f, fx - std::floor(fx)));
                float rS = ((r0[sx0 * 3] * (1 - wx) + r0[sx1 * 3] * wx) * (1 - wy) + (r1[sx0 * 3] * (1 - wx) + r1[sx1 * 3] * wx) * wy) * (1.f / 255.f);
                float gS = ((r0[sx0 * 3 + 1] * (1 - wx) + r0[sx1 * 3 + 1] * wx) * (1 - wy) + (r1[sx0 * 3 + 1] * (1 - wx) + r1[sx1 * 3 + 1] * wx) * wy) * (1.f / 255.f);
                float bS = ((r0[sx0 * 3 + 2] * (1 - wx) + r0[sx1 * 3 + 2] * wx) * (1 - wy) + (r1[sx0 * 3 + 2] * (1 - wx) + r1[sx1 * 3 + 2] * wx) * wy) * (1.f / 255.f);

                float r = wr * srF[o] + wb * b0 + wo * rS;
                float g = wr * srF[o + 1] + wb * b1 + wo * gS;
                float bl = wr * srF[o + 2] + wb * b2 + wo * bS;
                dstRow[x * 3]     = (unsigned char)std::min(255.f, std::max(0.f, r * 255.f + 0.5f));
                dstRow[x * 3 + 1] = (unsigned char)std::min(255.f, std::max(0.f, g * 255.f + 0.5f));
                dstRow[x * 3 + 2] = (unsigned char)std::min(255.f, std::max(0.f, bl * 255.f + 0.5f));
            }
        }
    }

    jbyteArray res = env->NewByteArray((jsize)finalRgb.size());
    if (res) env->SetByteArrayRegion(res, 0, (jsize)finalRgb.size(), reinterpret_cast<const jbyte*>(finalRgb.data()));
    return res;
}


// 导入模型时试跑一次 64x64 瓦片，验证算子兼容性并探测输入/输出名与放大倍率
extern "C" JNIEXPORT jstring JNICALL
Java_com_videosr_app_SRNative_probeModel(JNIEnv* env, jclass, jstring jparam, jstring jbin) {
    ncnn::Net* net = new ncnn::Net();
    net->opt.use_vulkan_compute = false;
    net->opt.use_fp16_arithmetic = false;
    net->opt.use_fp16_storage = false;
    net->opt.use_packing_layout = false;
    net->opt.num_threads = 2;
    const char* cp = env->GetStringUTFChars(jparam, nullptr);
    const char* cb = env->GetStringUTFChars(jbin, nullptr);
    int r1 = -1, r2 = -1;
    try { r1 = net->load_param(cp); r2 = net->load_model(cb); } catch (...) { r1 = -1; }
    env->ReleaseStringUTFChars(jparam, cp);
    env->ReleaseStringUTFChars(jbin, cb);
    if (r1 != 0 || r2 != 0) {
        delete net;
        return env->NewStringUTF("ERR:模型文件加载失败，请确认是正确的 NCNN .param/.bin");
    }
    std::vector<const char*> ins = net->input_names();
    std::vector<const char*> outs = net->output_names();
    std::string inName = (ins.empty() || !ins[0]) ? "data" : ins[0];
    std::string outName = (outs.empty() || !outs[0]) ? "output" : outs[0];
    try {
        ncnn::Mat in(64, 64, 3, (size_t)4u);
        in.fill(0.5f);
        ncnn::Mat out;
        {
            ncnn::Extractor ex = net->create_extractor();
            ex.set_light_mode(true);
            if (ex.input(inName.c_str(), in) != 0) {
                delete net;
                return env->NewStringUTF("ERR:输入层执行失败");
            }
            if (ex.extract(outName.c_str(), out) != 0) {
                delete net;
                return env->NewStringUTF("ERR:模型包含当前推理引擎不支持的算子层");
            }
        }
        if (out.empty() || out.w <= 0 || out.h <= 0) {
            delete net;
            return env->NewStringUTF("ERR:模型输出为空");
        }
        int scale = (int)(out.w / 64.0f + 0.5f);
        if (scale < 1) scale = 1;
        if (scale > 8) scale = 8;
        char buf[512];
        snprintf(buf, sizeof(buf), "OK|%s|%s|%d|%d", inName.c_str(), outName.c_str(), scale, out.w);
        delete net;
        return env->NewStringUTF(buf);
    } catch (...) {
        delete net;
        return env->NewStringUTF("ERR:模型试跑时发生内存或算子异常");
    }
}

// 对外 JNI 包装：任何 C++ 异常（bad_alloc、ncnn 内部异常等）都不让进程崩溃，返回 null 交由 Java 处理
extern "C" JNIEXPORT jbyteArray JNICALL
Java_com_videosr_app_SRNative_processFrame(JNIEnv* env, jclass, jbyteArray jrgb, jint w, jint h, jint targetW, jint targetH, jfloat softening) {
    try {
        return processFrameInternal(env, jrgb, w, h, targetW, targetH, softening);
    } catch (const std::bad_alloc&) {
        LOGE("processFrame caught std::bad_alloc");
        return nullptr;
    } catch (...) {
        LOGE("processFrame caught unknown native exception");
        return nullptr;
    }
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_videosr_app_SRNative_backendInfo(JNIEnv* env, jclass) {
    std::lock_guard<std::mutex> lock(g_mutex);
    return env->NewStringUTF(g_use_gpu ? "GPU (Vulkan)" : "CPU (多线程)");
}
