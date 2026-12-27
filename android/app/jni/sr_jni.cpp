#include <jni.h>
#include <mutex>
#include <memory>
#include <string>
#include <vector>
#include <cmath>
#include <algorithm>
#include <new>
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
static int g_tile_cap = 256;

// 当前模型路径备份：GPU 推理失败/输出异常时在锁内重建 CPU 网络，只重算当前瓦片而不报废整帧
static std::string g_param_path;
static std::string g_bin_path;
static std::string g_req_in_name = "auto";
static int g_model_scale = 4;

namespace {

struct ScopedUtf {
    JNIEnv* env;
    jstring js;
    const char* s;
    ScopedUtf(JNIEnv* e, jstring j) : env(e), js(j), s(nullptr) {
        if (js) s = env->GetStringUTFChars(js, nullptr);
    }
    ~ScopedUtf() { if (s && js) env->ReleaseStringUTFChars(js, s); }
    std::string str() const { return s ? std::string(s) : std::string(); }
};

bool ensureGpuInstance() {
    if (!g_gpu_inited) {
        try {
            int ret = ncnn::create_gpu_instance();
            LOGI("ncnn create_gpu_instance ret=%d count=%d", ret, ncnn::get_gpu_count());
        } catch (...) {
            LOGE("create_gpu_instance threw exception");
            g_gpu_inited = true;
            return false;
        }
        g_gpu_inited = true;
    }
    return ncnn::get_gpu_count() > 0;
}

// 调用方须已持有 g_mutex。构建新 ncnn 网络（不立即改动全局 g_net，成功后再替换）。
std::unique_ptr<ncnn::Net> buildNet(const std::string& paramPath, const std::string& binPath,
                                    bool gpu, const std::string& reqIn,
                                    std::string& outIn, std::string& outOut, bool& outGpu) {
    outGpu = false;
    if (gpu && !ensureGpuInstance()) gpu = false;

    std::unique_ptr<ncnn::Net> net(new (std::nothrow) ncnn::Net());
    if (!net) return nullptr;
    net->opt.use_vulkan_compute = gpu;
    net->opt.use_fp16_storage = gpu;
    // 关闭 fp16 算术累加：部分 Adreno/Mali 驱动在 Real-ESRGAN 深层累加时 fp16 溢出产生 NaN 或触发 GPU 超时
    net->opt.use_fp16_arithmetic = false;
    net->opt.use_packing_layout = true;
    net->opt.num_threads = 4;

    int r1 = -1, r2 = -1;
    try {
        r1 = net->load_param(paramPath.c_str());
        r2 = net->load_model(binPath.c_str());
    } catch (...) {
        return nullptr;
    }
    LOGI("load_param=%d load_model=%d gpu=%d", r1, r2, (int)gpu);
    if (r1 != 0 || r2 != 0) {
        if (gpu) {
            net->clear();
            net->opt.use_vulkan_compute = false;
            net->opt.use_fp16_storage = false;
            net->opt.use_fp16_arithmetic = false;
            try {
                r1 = net->load_param(paramPath.c_str());
                r2 = net->load_model(binPath.c_str());
            } catch (...) {
                return nullptr;
            }
            if (r1 != 0 || r2 != 0) return nullptr;
            gpu = false;
            LOGI("model gpu load failed, fallback to CPU load ok");
        } else {
            return nullptr;
        }
    }

    outGpu = gpu;
    if (reqIn.empty() || reqIn == "auto") {
        const std::vector<const char*>& ins = net->input_names();
        outIn = (!ins.empty() && ins[0]) ? ins[0] : "data";
    } else {
        outIn = reqIn;
    }
    const std::vector<const char*>& outs = net->output_names();
    outOut = (!outs.empty() && outs[0]) ? outs[0] : "output";
    return net;
}

// 单瓦片推理 + 严格输出校验（通道数、尺寸、NaN/Inf）。返回 0 成功，非 0 失败。
int runTile(ncnn::Mat& tile, int T, ncnn::Mat& out, std::vector<unsigned char>& tileBytes) {
    int er = -1;
    try {
        ncnn::Extractor ex = g_net->create_extractor();
        ex.set_light_mode(true);
        if (ex.input(g_in_name.c_str(), tile) != 0) {
            LOGE("extractor input failed");
            return -3;
        }
        er = ex.extract(g_out_name.c_str(), out);
    } catch (...) {
        return -99;
    }
    if (er != 0) {
        LOGE("extractor extract failed ret=%d", er);
        return -1;
    }
    if (out.empty() || out.c != 3 || out.w < 16 || out.h < 16) {
        LOGE("bad output shape c=%d w=%d h=%d", out.c, out.w, out.h);
        return -4;
    }
    int ow = out.w, oh = out.h;
    int pw = ow * oh;
    for (int q = 0; q < 3; q++) {
        float* ptr = (float*)out.channel(q).data;
        for (int i = 0; i < pw; i++) {
            float v = ptr[i];
            if (!std::isfinite(v)) {
                LOGE("tile output contains NaN/Inf at ch=%d idx=%d", q, i);
                return -2;
            }
            float scaled = v * 255.f;
            ptr[i] = scaled < 0.f ? 0.f : (scaled > 255.f ? 255.f : scaled);
        }
    }
    if ((size_t)ow * (size_t)oh * 3u != tileBytes.size()) tileBytes.resize((size_t)ow * (size_t)oh * 3u);
    out.to_pixels(tileBytes.data(), ncnn::Mat::PIXEL_RGB);
    return 0;
}

int pickTileSizeLocked() {
    if (g_tile_cap >= 320) return 320;
    if (g_tile_cap >= 256) return 256;
    return 192;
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
    int span = len - T;
    int steps = std::max(1, (int)std::ceil((double)span / (double)stride));
    for (int i = 0; i <= steps; i++) {
        out.push_back((int)std::lround((double)i * span / steps));
    }
}

static jbyteArray processFrameInternal(JNIEnv* env, jbyteArray jrgb, jint w, jint h, jint modelW, jint modelH, jint targetW, jint targetH, jfloat softening) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (!g_net || jrgb == nullptr || w <= 0 || h <= 0) return nullptr;

    long long needLen = (long long)w * (long long)h * 3LL;
    if (needLen <= 0 || needLen > 512LL * 1024 * 1024) return nullptr;
    jsize len = env->GetArrayLength(jrgb);
    if (len < (jsize)needLen) { LOGE("input size mismatch len=%d need=%lld", len, needLen); return nullptr; }
    std::vector<unsigned char> buf((size_t)needLen);
    env->GetByteArrayRegion(jrgb, 0, (jsize)needLen, reinterpret_cast<jbyte*>(buf.data()));

    int inW = modelW > 0 ? modelW : w;
    int inH = modelH > 0 ? modelH : h;
    long long nativeW = (long long)inW * g_scale, nativeH = (long long)inH * g_scale;
    if (nativeW <= 0 || nativeH <= 0 || nativeW * nativeH > 64LL * 1024 * 1024) {
        LOGE("native output too large %lld x %lld", nativeW, nativeH);
        return nullptr;
    }

    std::vector<unsigned char> modelBuf;
    const unsigned char* modelSrc = buf.data();
    if (inW != w || inH != h) {
        modelBuf.resize((size_t)inW * (size_t)inH * 3u);
        ncnn::resize_bilinear_c3(buf.data(), w, h, modelBuf.data(), inW, inH);
        modelSrc = modelBuf.data();
    }

    ncnn::Mat inFull = ncnn::Mat::from_pixels(modelSrc, ncnn::Mat::PIXEL_RGB, inW, inH);
    if (inFull.empty()) return nullptr;
    const float mean_vals[3] = {0.f, 0.f, 0.f};
    const float norm_vals[3] = {1 / 255.f, 1 / 255.f, 1 / 255.f};
    inFull.substract_mean_normalize(mean_vals, norm_vals);

    const int s = g_scale;
    const int T = pickTileSizeLocked();
    const int margin = 16, stride = T - 2 * margin;
    std::vector<unsigned char> nativeOut((size_t)nativeW * (size_t)nativeH * 3u, 0);

    std::vector<int> xs, ys;
    positionsFor(inW, T, stride, xs);
    positionsFor(inH, T, stride, ys);

    ncnn::Mat tile(T, T, 3, (size_t)4u);
    if (tile.empty()) return nullptr;
    std::vector<unsigned char> tileBytes((size_t)T * s * T * s * 3u);

    for (size_t iy = 0; iy < ys.size(); iy++) {
        int y0 = ys[iy];
        int vy0 = (iy == 0) ? 0 : margin;
        int vy1 = (iy + 1 == ys.size()) ? T : (T - margin);
        for (size_t ix = 0; ix < xs.size(); ix++) {
            int x0 = xs[ix];
            int vx0 = (ix == 0) ? 0 : margin;
            int vx1 = (ix + 1 == xs.size()) ? T : (T - margin);

            for (int c = 0; c < 3; c++) {
                ncnn::Mat ch = tile.channel(c);
                float* dp = (float*)ch.data;
                const float* srcCh = (const float*)inFull.channel(c).data;
                for (int r = 0; r < T; r++) {
                    int sy = reflectIdx(y0 + r, inH);
                    const float* srcRow = srcCh + (size_t)sy * inW;
                    float* dstRow = dp + (size_t)r * T;
                    for (int col = 0; col < T; col++) {
                        int sx = reflectIdx(x0 + col, inW);
                        dstRow[col] = srcRow[sx];
                    }
                }
            }

            ncnn::Mat out;
            int tr = runTile(tile, T, out, tileBytes);
            if (tr != 0 && g_use_gpu) {
                LOGE("GPU tile fault (code=%d) -> rebuilding CPU backend and recomputing current tile", tr);
                std::string newIn, newOut;
                bool cpuGpuFlag = false;
                std::unique_ptr<ncnn::Net> cpuNet = buildNet(g_param_path, g_bin_path, false,
                                                             g_req_in_name, newIn, newOut, cpuGpuFlag);
                if (!cpuNet) {
                    LOGE("CPU fallback rebuild failed");
                    return nullptr;
                }
                if (g_net) { g_net->clear(); delete g_net; }
                g_net = cpuNet.release();
                g_use_gpu = false;
                g_in_name = newIn;
                g_out_name = newOut;
                LOGI("CPU fallback active: in=%s out=%s", g_in_name.c_str(), g_out_name.c_str());
                out.release();
                tr = runTile(tile, T, out, tileBytes);
            }
            if (tr != 0) return nullptr;

            int ow = out.w, oh = out.h;
            int dstX0 = x0 + vx0, dstY0 = y0 + vy0;
            int dstW = vx1 - vx0, dstH = vy1 - vy0;
            int scaleOut = (T > 0 && ow % T == 0) ? (ow / T) : s;
            int copyW = dstW * scaleOut, copyH = dstH * scaleOut;
            int srcCX0 = vx0 * scaleOut, srcCY0 = vy0 * scaleOut;
            if (srcCX0 >= ow || srcCY0 >= oh || dstX0 >= nativeW || dstY0 >= nativeH) continue;
            for (int r = 0; r < copyH; r++) {
                long long dy = (long long)dstY0 * scaleOut + r;
                if (dy >= nativeH || r + srcCY0 >= oh) break;
                long long dxStart = (long long)dstX0 * scaleOut;
                if (dxStart >= nativeW) break;
                unsigned char* dstRow = nativeOut.data() + ((size_t)dy * nativeW + (size_t)dxStart) * 3u;
                const unsigned char* srcRow = tileBytes.data() + ((size_t)(r + srcCY0) * ow + srcCX0) * 3u;
                int maxBytes = ow * 3 - srcCX0 * 3;
                int rowBytes = copyW * 3 < maxBytes ? copyW * 3 : maxBytes;
                long long availDstLL = (nativeW - dxStart) * 3LL;
                int availDst = availDstLL > INT32_MAX ? INT32_MAX : (int)availDstLL;
                if (rowBytes > availDst) rowBytes = availDst;
                if (rowBytes > 0) memcpy(dstRow, srcRow, (size_t)rowBytes);
            }
        }
    }
    inFull.release();
    std::vector<unsigned char>().swap(modelBuf);

    int outW = targetW > 0 ? targetW : (int)nativeW;
    int outH = targetH > 0 ? targetH : (int)nativeH;
    long long outPixels = (long long)outW * (long long)outH;
    if (outPixels <= 0 || outPixels > 200LL * 1024 * 1024) return nullptr;

    std::vector<unsigned char> finalRgb;
    if (outW == (int)nativeW && outH == (int)nativeH) {
        finalRgb.swap(nativeOut);
        std::vector<unsigned char>().swap(nativeOut);
    } else {
        finalRgb.resize((size_t)outPixels * 3u);
        ncnn::resize_bilinear_c3(nativeOut.data(), (int)nativeW, (int)nativeH, finalRgb.data(), outW, outH);
        std::vector<unsigned char>().swap(nativeOut);
    }

    // 柔化去锐化过冲：可分离高斯 + 原图双线性回混（与原公式逐元素一致）。
    // 用 7 行环形水平模糊缓存替代原先两份全图 float 缓冲（4K 从 ~199MB 降到 ~0.3MB）。
    const float soft = std::min(0.85f, std::max(0.f, (float)softening));
    if (soft > 0.001f) {
        const float sigma = 1.05f;
        float kw[7], ksum = 0.f;
        for (int k = 0; k < 7; k++) {
            float d = (float)(k - 3);
            kw[k] = std::exp(-(d * d) / (2.f * sigma * sigma));
            ksum += kw[k];
        }
        for (int k = 0; k < 7; k++) kw[k] /= ksum;

        const int strideF = outW * 3;
        std::vector<float> hbuf((size_t)7 * strideF);
        std::vector<int> htag(7, -1);

        auto ensureRow = [&](int r) {
            int slot = r % 7;
            if (htag[slot] == r) return;
            float* dst = hbuf.data() + (size_t)slot * strideF;
            const unsigned char* src = finalRgb.data() + (size_t)r * strideF;
            for (int x = 0; x < outW; x++) {
                const int xx[7] = {
                    std::max(0, x - 3), std::max(0, x - 2), std::max(0, x - 1),
                    x,
                    std::min(outW - 1, x + 1), std::min(outW - 1, x + 2), std::min(outW - 1, x + 3)
                };
                for (int ch = 0; ch < 3; ch++) {
                    float s = 0.f;
                    for (int k = 0; k < 7; k++) s += (float)src[xx[k] * 3 + ch] * (1.f / 255.f) * kw[k];
                    dst[x * 3 + ch] = s;
                }
            }
            htag[slot] = r;
        };

        std::vector<int> sx0Tab(outW), sx1Tab(outW);
        std::vector<float> wxTab(outW);
        const float stepX = (float)w / (float)outW, stepY = (float)h / (float)outH;
        for (int x = 0; x < outW; x++) {
            float fx = (x + 0.5f) * stepX - 0.5f;
            int a = std::max(0, std::min(w - 1, (int)std::floor(fx)));
            int b = std::min(w - 1, a + 1);
            sx0Tab[x] = a * 3; sx1Tab[x] = b * 3;
            wxTab[x] = std::max(0.f, std::min(1.f, fx - std::floor(fx)));
        }

        const float wb = 0.8f * soft, wo = 0.35f * soft, wr = std::max(0.f, 1.f - wb - wo);
        int computedUpTo = -1;
        for (int y = 0; y < outH; y++) {
            int wantMax = std::min(outH - 1, y + 3);
            while (computedUpTo < wantMax) {
                computedUpTo++;
                ensureRow(computedUpTo);
            }
            const float* pr[7];
            for (int k = 0; k < 7; k++) {
                int yy = std::min(outH - 1, std::max(0, y + k - 3));
                pr[k] = hbuf.data() + (size_t)(yy % 7) * strideF;
            }
            float fy = (y + 0.5f) * stepY - 0.5f;
            int sy0 = std::max(0, std::min(h - 1, (int)std::floor(fy)));
            int sy1 = std::min(h - 1, sy0 + 1);
            float wy = std::max(0.f, std::min(1.f, fy - std::floor(fy)));
            const unsigned char* r0 = buf.data() + (size_t)sy0 * w * 3;
            const unsigned char* r1 = buf.data() + (size_t)sy1 * w * 3;
            unsigned char* dstRow = finalRgb.data() + (size_t)y * strideF;

            for (int x = 0; x < outW; x++) {
                const int o = x * 3;
                float sr0 = (float)dstRow[o] * (1.f / 255.f);
                float sg0 = (float)dstRow[o + 1] * (1.f / 255.f);
                float sb0 = (float)dstRow[o + 2] * (1.f / 255.f);
                float b0 = pr[0][o]*kw[0] + pr[1][o]*kw[1] + pr[2][o]*kw[2] + pr[3][o]*kw[3] + pr[4][o]*kw[4] + pr[5][o]*kw[5] + pr[6][o]*kw[6];
                float b1 = pr[0][o+1]*kw[0] + pr[1][o+1]*kw[1] + pr[2][o+1]*kw[2] + pr[3][o+1]*kw[3] + pr[4][o+1]*kw[4] + pr[5][o+1]*kw[5] + pr[6][o+1]*kw[6];
                float b2 = pr[0][o+2]*kw[0] + pr[1][o+2]*kw[1] + pr[2][o+2]*kw[2] + pr[3][o+2]*kw[3] + pr[4][o+2]*kw[4] + pr[5][o+2]*kw[5] + pr[6][o+2]*kw[6];
                const int o0 = sx0Tab[x], o1 = sx1Tab[x];
                const float wx = wxTab[x], iwx = 1.f - wx, iwy = 1.f - wy;
                float rS = ((r0[o0] * iwx + r0[o1] * wx) * iwy + (r1[o0] * iwx + r1[o1] * wx) * wy) * (1.f / 255.f);
                float gS = ((r0[o0 + 1] * iwx + r0[o1 + 1] * wx) * iwy + (r1[o0 + 1] * iwx + r1[o1 + 1] * wx) * wy) * (1.f / 255.f);
                float bS = ((r0[o0 + 2] * iwx + r0[o1 + 2] * wx) * iwy + (r1[o0 + 2] * iwx + r1[o1 + 2] * wx) * wy) * (1.f / 255.f);

                float r = wr * sr0 + wb * b0 + wo * rS;
                float g = wr * sg0 + wb * b1 + wo * gS;
                float bl = wr * sb0 + wb * b2 + wo * bS;
                dstRow[o]     = (unsigned char)std::min(255.f, std::max(0.f, r * 255.f + 0.5f));
                dstRow[o + 1] = (unsigned char)std::min(255.f, std::max(0.f, g * 255.f + 0.5f));
                dstRow[o + 2] = (unsigned char)std::min(255.f, std::max(0.f, bl * 255.f + 0.5f));
            }
        }
    }

    jbyteArray res = env->NewByteArray((jsize)finalRgb.size());
    if (res) env->SetByteArrayRegion(res, 0, (jsize)finalRgb.size(), reinterpret_cast<const jbyte*>(finalRgb.data()));
    return res;
}

} // namespace

extern "C" JNIEXPORT jstring JNICALL
Java_com_videosr_app_SRNative_nativeInitModel(JNIEnv* env, jclass, jstring jparam, jstring jbin, jboolean useGpu, jstring jInName, jint modelScale) {
    std::lock_guard<std::mutex> lock(g_mutex);
    try {
        ScopedUtf sp(env, jparam), sb(env, jbin), si(env, jInName);
        std::string paramPath = sp.str(), binPath = sb.str(), reqIn = si.str();
        if (paramPath.empty() || binPath.empty()) return nullptr;

        std::string outIn, outOut;
        bool gpuUsed = false;
        bool wantGpu = useGpu && ensureGpuInstance();
        std::unique_ptr<ncnn::Net> net = buildNet(paramPath, binPath, wantGpu, reqIn, outIn, outOut, gpuUsed);
        if (!net) {
            LOGE("initModel failed");
            return nullptr;
        }
        if (g_net) {
            g_net->clear();
            delete g_net;
            g_net = nullptr;
        }
        g_net = net.release();
        g_use_gpu = gpuUsed;
        g_in_name = outIn;
        g_out_name = outOut;
        g_scale = modelScale > 0 ? modelScale : 4;
        g_model_scale = g_scale;
        g_param_path = paramPath;
        g_bin_path = binPath;
        g_req_in_name = reqIn;
        g_tile_cap = 256;
        LOGI("initModel ok in=%s out=%s scale=%d gpu=%d", g_in_name.c_str(), g_out_name.c_str(), g_scale, (int)g_use_gpu);
        return env->NewStringUTF(g_use_gpu ? "GPU (Vulkan)" : "CPU (多线程)");
    } catch (const std::bad_alloc&) {
        return nullptr;
    } catch (...) {
        return nullptr;
    }
}

extern "C" JNIEXPORT jbyteArray JNICALL
Java_com_videosr_app_SRNative_nativeProcessFrame(JNIEnv* env, jclass, jbyteArray jrgb, jint w, jint h, jint targetW, jint targetH, jfloat softening) {
    try {
        return processFrameInternal(env, jrgb, w, h, w, h, targetW, targetH, softening);
    } catch (const std::bad_alloc&) {
        LOGE("processFrame caught std::bad_alloc");
        return nullptr;
    } catch (...) {
        LOGE("processFrame caught unknown native exception");
        return nullptr;
    }
}

extern "C" JNIEXPORT jbyteArray JNICALL
Java_com_videosr_app_SRNative_nativeProcessVideoFrame(JNIEnv* env, jclass, jbyteArray jrgb, jint w, jint h, jint modelW, jint modelH, jint targetW, jint targetH, jfloat softening) {
    try {
        return processFrameInternal(env, jrgb, w, h, modelW, modelH, targetW, targetH, softening);
    } catch (const std::bad_alloc&) {
        LOGE("processVideoFrame caught std::bad_alloc");
        return nullptr;
    } catch (...) {
        LOGE("processVideoFrame caught unknown native exception");
        return nullptr;
    }
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_videosr_app_SRNative_nativeProbeModel(JNIEnv* env, jclass, jstring jparam, jstring jbin) {
    // 加 g_mutex 串行化：模型导入试跑绝不与正在运行的超分推理并发抢占 OpenMP/内存
    std::lock_guard<std::mutex> lock(g_mutex);
    try {
        ScopedUtf sp(env, jparam), sb(env, jbin);
        std::unique_ptr<ncnn::Net> net(new (std::nothrow) ncnn::Net());
        if (!net) return env->NewStringUTF("ERR:内存不足");
        net->opt.use_vulkan_compute = false;
        net->opt.use_fp16_arithmetic = false;
        net->opt.use_fp16_storage = false;
        net->opt.use_packing_layout = false;
        net->opt.num_threads = 2;
        int r1 = net->load_param(sp.str().c_str());
        int r2 = net->load_model(sb.str().c_str());
        if (r1 != 0 || r2 != 0) {
            return env->NewStringUTF("ERR:模型文件加载失败，请确认是正确的 NCNN .param/.bin");
        }
        std::vector<const char*> ins = net->input_names();
        std::vector<const char*> outs = net->output_names();
        std::string inName = (ins.empty() || !ins[0]) ? "data" : ins[0];
        std::string outName = (outs.empty() || !outs[0]) ? "output" : outs[0];
        {
            ncnn::Mat in(64, 64, 3, (size_t)4u);
            if (in.empty()) return env->NewStringUTF("ERR:试跑内存分配失败");
            in.fill(0.5f);
            ncnn::Mat out;
            ncnn::Extractor ex = net->create_extractor();
            ex.set_light_mode(true);
            if (ex.input(inName.c_str(), in) != 0) {
                return env->NewStringUTF("ERR:输入层执行失败");
            }
            if (ex.extract(outName.c_str(), out) != 0) {
                return env->NewStringUTF("ERR:模型包含当前推理引擎不支持的算子层");
            }
            if (out.empty() || out.w <= 0 || out.h <= 0) {
                return env->NewStringUTF("ERR:模型输出为空");
            }
            int scale = (int)(out.w / 64.0f + 0.5f);
            if (scale < 1) scale = 1;
            if (scale > 8) scale = 8;
            char buf[512];
            snprintf(buf, sizeof(buf), "OK|%s|%s|%d|%d", inName.c_str(), outName.c_str(), scale, out.w);
            return env->NewStringUTF(buf);
        }
    } catch (const std::bad_alloc&) {
        return env->NewStringUTF("ERR:模型试跑内存不足");
    } catch (...) {
        return env->NewStringUTF("ERR:模型试跑时发生内存或算子异常");
    }
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_videosr_app_SRNative_nativeBackendInfo(JNIEnv* env, jclass) {
    std::lock_guard<std::mutex> lock(g_mutex);
    return env->NewStringUTF(g_use_gpu ? "GPU (Vulkan)" : "CPU (多线程)");
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_videosr_app_SRNative_nativeIsGpu(JNIEnv* env, jclass) {
    std::lock_guard<std::mutex> lock(g_mutex);
    return g_use_gpu ? JNI_TRUE : JNI_FALSE;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_videosr_app_SRNative_nativeSetTileLimit(JNIEnv* env, jclass, jint tileEdge) {
    std::lock_guard<std::mutex> lock(g_mutex);
    int v = 256;
    if (tileEdge <= 192) v = 192;
    else if (tileEdge <= 256) v = 256;
    else v = 320;
    g_tile_cap = v;
    return v;
}
