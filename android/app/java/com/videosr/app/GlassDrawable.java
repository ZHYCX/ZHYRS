package com.videosr.app;

import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.ColorFilter;
import android.graphics.LinearGradient;
import android.graphics.Paint;
import android.graphics.RectF;
import android.graphics.Shader;
import android.graphics.drawable.Drawable;

/**
 * 纯自绘拟态液态玻璃 Drawable（不做每帧实时模糊，Shader 按 bounds 缓存，GPU 开销极低）
 * mode: 0 = 标准液态玻璃（折光边缘高光 + 顶面斜射高光 + 柔和底影）
 *       1 = 省电模式（少一层高光渐变，保留玻璃折光描边）
 *       2 = 扁平黑白（纯色填充 + 细描边，零光效）
 */
public class GlassDrawable extends Drawable {
    private final boolean dark;
    private final boolean isCard;
    private final boolean selected;
    private final int mode;
    private float radiusPx;

    private final Paint fillPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint strokePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint shadowPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint glossPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final RectF rect = new RectF();

    private Shader borderShader;
    private Shader glossShader;
    private int lastW = -1, lastH = -1;

    public GlassDrawable(boolean dark, boolean isCard, boolean selected, int mode, float radiusDp) {
        this.dark = dark;
        this.isCard = isCard;
        this.selected = selected;
        this.mode = mode;
        float d = android.content.res.Resources.getSystem().getDisplayMetrics().density;
        this.radiusPx = radiusDp * d;
    }

    private void ensureShaders(int w, int h) {
        if (w == lastW && h == lastH && borderShader != null) return;
        lastW = w; lastH = h;
        // 折光边框：顶部高亮，左右渐弱，底部微暗 —— 模拟玻璃厚边折射
        int topEdge = dark ? 0x8cffffff : 0xd9ffffff;
        int sideEdge = dark ? 0x2effffff : 0x80ffffff;
        int botEdge = dark ? 0x1affffff : 0x26000000;
        borderShader = new LinearGradient(0, 0, 0, h, new int[]{topEdge, sideEdge, botEdge},
                new float[]{0f, 0.45f, 1f}, Shader.TileMode.CLAMP);

        // 顶面斜射高光（非常克制，不挡内容）
        glossShader = new LinearGradient(0, 0, w * 0.7f, h * 0.85f,
                new int[]{dark ? 0x1affffff : 0x66ffffff, 0x00000000},
                new float[]{0f, 0.55f}, Shader.TileMode.CLAMP);
    }

    @Override
    protected void onBoundsChange(android.graphics.Rect bounds) {
        super.onBoundsChange(bounds);
        rect.set(getBounds());
    }

    @Override
    public void draw(Canvas canvas) {
        int w = getBounds().width(), h = getBounds().height();
        if (w <= 0 || h <= 0) return;
        ensureShaders(w, h);

        // 1. 底色填充（半透玻璃底）
        fillPaint.setShader(null);
        if (mode == 2) {
            fillPaint.setColor(selected ? (dark ? 0x24ffffff : 0x10000000) : (dark ? 0x12ffffff : 0x08ffffff));
        } else if (selected) {
            fillPaint.setColor(dark ? 0x33ffffff : 0x99ffffff);
        } else {
            fillPaint.setColor(dark ? 0x1affffff : 0x6effffff);
        }
        canvas.drawRoundRect(rect, radiusPx, radiusPx, fillPaint);

        // 2. 顶面斜射液态高光（标准模式且非扁平）
        if (mode == 0) {
            glossPaint.setShader(glossShader);
            canvas.drawRoundRect(rect, radiusPx, radiusPx, glossPaint);
            glossPaint.setShader(null);
        }

        // 3. 折光高光描边（核心玻璃质感，不需要模糊背景）
        strokePaint.setStyle(Paint.Style.STROKE);
        if (mode == 2) {
            strokePaint.setShader(null);
            strokePaint.setColor(dark ? 0x2affffff : 0x1f000000);
            strokePaint.setStrokeWidth(dp(0.8f));
            canvas.drawRoundRect(rect.left + 0.5f, rect.top + 0.5f, rect.right - 0.5f, rect.bottom - 0.5f, radiusPx, radiusPx, strokePaint);
        } else {
            strokePaint.setShader(borderShader);
            strokePaint.setStrokeWidth(dp(selected ? 1.3f : 1.0f));
            float inset = strokePaint.getStrokeWidth() / 2f;
            canvas.drawRoundRect(rect.left + inset, rect.top + inset, rect.right - inset, rect.bottom - inset, radiusPx, radiusPx, strokePaint);
            strokePaint.setShader(null);
        }
    }

    private float dp(float v) {
        return v * android.content.res.Resources.getSystem().getDisplayMetrics().density;
    }

    @Override public void setAlpha(int alpha) {}
    @Override public void setColorFilter(ColorFilter colorFilter) {}
    @Override public int getOpacity() { return android.graphics.PixelFormat.TRANSLUCENT; }
}
