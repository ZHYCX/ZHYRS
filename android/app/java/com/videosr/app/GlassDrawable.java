package com.videosr.app;

import android.graphics.Canvas;
import android.graphics.ColorFilter;
import android.graphics.Paint;
import android.graphics.RectF;
import android.graphics.drawable.Drawable;

/**
 * 黑白极简卡片/胶囊绘制：纯白或纯黑底、极细发丝描边，不叠毛玻璃雾层与彩色背景。
 * mode: 0 = 标准；1 = 省电；2 = 扁平（三者视觉统一为干净黑白，保留开关映射）。
 */
public class GlassDrawable extends Drawable {
    private final boolean dark;
    private final boolean isCard;
    private final boolean selected;
    private final int mode;
    private final float radiusPx;

    private final Paint fillPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint strokePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final RectF rect = new RectF();

    public GlassDrawable(boolean dark, boolean isCard, boolean selected, int mode, float radiusDp) {
        this.dark = dark;
        this.isCard = isCard;
        this.selected = selected;
        this.mode = mode;
        this.radiusPx = radiusDp * android.content.res.Resources.getSystem().getDisplayMetrics().density;
    }

    private float dp(float v) {
        return v * android.content.res.Resources.getSystem().getDisplayMetrics().density;
    }

    @Override
    protected void onBoundsChange(android.graphics.Rect bounds) {
        super.onBoundsChange(bounds);
        rect.set(getBounds());
    }

    @Override
    public void draw(Canvas canvas) {
        if (rect.width() <= 0 || rect.height() <= 0) return;
        fillPaint.setStyle(Paint.Style.FILL);
        if (isCard) {
            fillPaint.setColor(dark ? 0xFF000000 : 0xFFFFFFFF);
        } else if (selected) {
            fillPaint.setColor(dark ? 0xFF2E2E32 : 0xFFFFFFFF);
        } else {
            fillPaint.setColor(dark ? 0xFF1A1A1E : 0xFFF2F2F7);
        }
        canvas.drawRoundRect(rect, radiusPx, radiusPx, fillPaint);

        strokePaint.setStyle(Paint.Style.STROKE);
        strokePaint.setStrokeWidth(Math.max(1f, dp(0.8f)));
        strokePaint.setColor(isCard
                ? (dark ? 0x2EFFFFFF : 0x1A000000)
                : (selected ? (dark ? 0x24FFFFFF : 0x0D000000) : (dark ? 0x1FFFFFFF : 0x0A000000)));
        float inset = strokePaint.getStrokeWidth() * 0.5f;
        canvas.drawRoundRect(rect.left + inset, rect.top + inset, rect.right - inset, rect.bottom - inset,
                radiusPx, radiusPx, strokePaint);
    }

    @Override public void setAlpha(int alpha) {}
    @Override public void setColorFilter(ColorFilter colorFilter) {}
    @Override public int getOpacity() { return isCard ? android.graphics.PixelFormat.OPAQUE : android.graphics.PixelFormat.TRANSLUCENT; }

    /** 纯白 / 纯黑画布底。 */
    public static class AmbientBackgroundDrawable extends Drawable {
        private final boolean dark;
        private final Paint base = new Paint(Paint.ANTI_ALIAS_FLAG);
        public AmbientBackgroundDrawable(boolean dark) { this.dark = dark; }

        @Override public void draw(Canvas c) {
            base.setColor(dark ? 0xFF000000 : 0xFFFFFFFF);
            c.drawRect(getBounds(), base);
        }
        @Override public void setAlpha(int alpha) {}
        @Override public void setColorFilter(ColorFilter colorFilter) {}
        @Override public int getOpacity() { return android.graphics.PixelFormat.OPAQUE; }
    }
}
