package com.videosr.app;

import android.animation.ValueAnimator;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.RectF;
import android.view.MotionEvent;
import android.view.ScaleGestureDetector;
import android.view.View;
import android.view.animation.DecelerateInterpolator;

/**
 * 原图 / 超分 可拖拽对比组件，或单图放大预览组件：
 * - 双指缩放 1.0x–8.0x（围绕双指焦点缩放），单指拖动：放大后自由移动画面位置，1x 下拖动分割线
 * - 支持平滑动画跳转到指定倍率（1× 2× 4× 8× 快捷档）、位置回中与双击指向放大
 */
public class CompareView extends View {
    private Bitmap orig, sr;
    private String leftLabel = "原图", rightLabel = "AI 超分";
    private float divider = 0.5f;
    private float scale = 1.0f;
    private float panX = 0f, panY = 0f;

    private boolean singleMode = false;
    private String singleLabel = "预览";
    private String placeholderText = "画面实时预览";
    private Bitmap singleBmp = null;

    private final ScaleGestureDetector detector;
    private float pinchBase = 1f;
    private final Paint labelBgPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint labelTextPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint linePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint hintPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private float lastX = 0, lastY = 0;
    private float downX = 0, downY = 0;
    private long lastTapMs = 0;
    private boolean dragDividerMode = false;
    private OnCompareChangeListener listener;
    private ValueAnimator zoomAnimator;

    public interface OnCompareChangeListener {
        void onCompareChanged(float divider, float scale);
    }

    public void setOnCompareChangeListener(OnCompareChangeListener l) { listener = l; }

    public CompareView(Context ctx) {
        super(ctx);
        detector = new ScaleGestureDetector(ctx, new ScaleGestureDetector.SimpleOnScaleGestureListener() {
            @Override public boolean onScaleBegin(ScaleGestureDetector d) { pinchBase = scale; cancelAnimator(); return true; }
            @Override public boolean onScale(ScaleGestureDetector d) {
                float oldScale = Math.max(0.01f, scale);
                float ns = clamp(oldScale * d.getScaleFactor(), 1f, 8f);
                float r = ns / oldScale;
                float fx = d.getFocusX() - getWidth() / 2f;
                float fy = d.getFocusY() - getHeight() / 2f;
                panX = fx * (1f - r) + panX * r;
                panY = fy * (1f - r) + panY * r;
                scale = ns;
                if (scale <= 1.001f) { scale = 1f; panX = 0f; panY = 0f; }
                clampPan();
                notifyChange();
                invalidate();
                return true;
            }
        });
        labelBgPaint.setColor(Color.argb(175, 0, 0, 0));
        labelTextPaint.setColor(Color.WHITE);
        labelTextPaint.setTextSize(dp(11));
        labelTextPaint.setFakeBoldText(true);
        linePaint.setColor(Color.WHITE);
        linePaint.setStrokeWidth(dp(2));
        linePaint.setShadowLayer(dp(2), 0, 0, Color.argb(120, 0, 0, 0));
        hintPaint.setColor(Color.rgb(160, 160, 160));
        hintPaint.setTextSize(dp(11));
        hintPaint.setTextAlign(Paint.Align.CENTER);
        setBackgroundColor(Color.BLACK);
    }

    private int dp(int v) { return Math.round(v * getResources().getDisplayMetrics().density); }
    private float clamp(float v, float lo, float hi) { return Math.max(lo, Math.min(hi, v)); }

    public void setBitmaps(Bitmap o, Bitmap s) { orig = o; sr = s; invalidate(); }
    public void setImages(Bitmap o, Bitmap s) { setBitmaps(o, s); }
    public void setLabels(String l, String r) { leftLabel = l; rightLabel = r; invalidate(); }
    public float getScale() { return scale; }
    public float getDividerRatio() { return divider; }
    public void setDividerRatio(float r) { divider = Math.max(0.03f, Math.min(0.97f, r)); notifyChange(); invalidate(); }
    public float getPanX() { return panX; }
    public float getPanY() { return panY; }
    public boolean isSingleMode() { return singleMode; }

    public void setSingleMode(boolean single, String label, String placeholder) {
        singleMode = single;
        singleLabel = label;
        if (placeholder != null) placeholderText = placeholder;
        resetView(false);
        invalidate();
    }

    public void setSingleBitmap(Bitmap bmp) {
        singleBmp = bmp;
        postInvalidate();
    }

    private void notifyChange() { if (listener != null) listener.onCompareChanged(divider, scale); }

    private void cancelAnimator() { if (zoomAnimator != null) { zoomAnimator.cancel(); zoomAnimator = null; } }

    public void stepZoomBy(float delta) {
        setZoomScale(scale + delta);
    }

    public void setZoomScale(float target) {
        animateTo(min8(target), panX, panY);
    }

    public void recenterPosition() {
        animateTo(scale, 0f, 0f);
    }

    private float min8(float v) { return Math.max(1.0f, Math.min(8.0f, v)); }

    private void animateTo(final float targetScale, float targetPanX, float targetPanY) {
        cancelAnimator();
        final float s0 = scale, px0 = panX, py0 = panY;
        // 预先按目标倍率约束终点偏移范围，避免动画过程反复 clamp 产生弹跳
        float[] bounds = panBounds(targetScale);
        final float ex = Math.max(-bounds[0], Math.min(bounds[0], targetPanX));
        final float ey = Math.max(-bounds[1], Math.min(bounds[1], targetPanY));
        zoomAnimator = ValueAnimator.ofFloat(0f, 1f);
        zoomAnimator.setDuration(190);
        zoomAnimator.setInterpolator(new DecelerateInterpolator());
        zoomAnimator.addUpdateListener(a -> {
            float t = (float) a.getAnimatedValue();
            scale = s0 + (targetScale - s0) * t;
            panX = px0 + (ex - px0) * t;
            panY = py0 + (ey - py0) * t;
            clampPan();
            notifyChange();
            invalidate();
        });
        zoomAnimator.start();
    }

    private float[] panBounds(float sc) {
        Bitmap b = (sr != null) ? sr : orig;
        if (singleMode) b = (singleBmp != null) ? singleBmp : (orig != null ? orig : sr);
        int w = getWidth(), h = getHeight();
        if (b == null || b.getWidth() <= 0 || w <= 0 || h <= 0) return new float[]{0f, 0f};
        float fit = Math.min(w / (float) b.getWidth(), h / (float) b.getHeight());
        float bw = b.getWidth() * fit, bh = b.getHeight() * fit;
        return new float[]{Math.max(0f, (bw * sc - w) / 2f), Math.max(0f, (bh * sc - h) / 2f)};
    }

    public void resetCompare() {
        cancelAnimator();
        resetView(true);
        notifyChange();
        invalidate();
    }

    private void resetView(boolean notify) {
        scale = 1f; panX = 0f; panY = 0f;
        divider = 0.5f;
        if (notify) notifyChange();
    }

    @Override public boolean onTouchEvent(MotionEvent e) {
        detector.onTouchEvent(e);
        if (detector.isInProgress()) return true;
        switch (e.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                cancelAnimator();
                lastX = e.getX(); lastY = e.getY();
                downX = lastX; downY = lastY;
                // 放大后任意位置拖动都移动画面（仅紧贴分割线 14dp 内才允许微调分割线）；
                // 1x 下拖动改变分割线（单图模式无分割线，1x 下拖动不动作）
                dragDividerMode = !singleMode && (scale <= 1.01f || Math.abs(lastX - getWidth() * divider) <= dp(14));
                break;
            case MotionEvent.ACTION_MOVE:
                if (!dragDividerMode && scale > 1.01f) {
                    panX += (e.getX() - lastX);
                    panY += (e.getY() - lastY);
                    clampPan();
                    invalidate();
                } else if (!singleMode) {
                    divider = clamp(e.getX() / Math.max(1, getWidth()), 0.03f, 0.97f);
                    notifyChange();
                    invalidate();
                }
                lastX = e.getX(); lastY = e.getY();
                break;
            case MotionEvent.ACTION_UP: {
                float move = Math.abs(e.getX() - downX) + Math.abs(e.getY() - downY);
                long now = System.currentTimeMillis();
                if (move < dp(10)) {
                    if (now - lastTapMs < 320) {
                        lastTapMs = 0;
                        if (scale > 1.05f) {
                            animateTo(1f, 0f, 0f);
                        } else {
                            float target = 2.5f;
                            float fx = e.getX() - getWidth() / 2f;
                            float fy = e.getY() - getHeight() / 2f;
                            float r = target / Math.max(0.01f, scale);
                            animateTo(target, fx * (1f - r) + panX * r, fy * (1f - r) + panY * r);
                        }
                    } else lastTapMs = now;
                }
                break;
            }
            case MotionEvent.ACTION_POINTER_UP:
                break;
        }
        return true;
    }

    private void clampPan() {
        float[] b = panBounds(scale);
        panX = Math.max(-b[0], Math.min(b[0], panX));
        panY = Math.max(-b[1], Math.min(b[1], panY));
    }

    @Override protected void onDraw(Canvas c) {
        int w = getWidth(), h = getHeight();
        if (w == 0 || h == 0) return;
        if (singleMode) {
            Bitmap b = (singleBmp != null) ? singleBmp : orig;
            if (b != null) {
                drawLayer(c, b, w, h);
            } else {
                c.drawText(placeholderText, w / 2f, h / 2f, hintPaint);
            }
            drawLabel(c, singleLabel, dp(8), dp(8));
            return;
        }
        Bitmap base = (sr != null) ? sr : orig;
        drawLayer(c, base, w, h);
        int save = c.save();
        c.clipRect(0, 0, w * divider, h);
        drawLayer(c, orig != null ? orig : base, w, h);
        c.restoreToCount(save);
        c.drawLine(w * divider, 0, w * divider, h, linePaint);
        drawLabel(c, leftLabel, dp(8), dp(8));
        String rt = rightLabel;
        float tw = labelTextPaint.measureText(rt) + dp(16);
        drawLabel(c, rt, w - tw - dp(8), dp(8));
    }

    private void drawLayer(Canvas c, Bitmap b, int w, int h) {
        if (b == null) return;
        float fit = Math.min(w / (float) b.getWidth(), h / (float) b.getHeight());
        float bw = b.getWidth() * fit, bh = b.getHeight() * fit;
        float sc = fit * scale;
        float left = (w - bw * scale) / 2f + panX;
        float top = (h - bh * scale) / 2f + panY;
        c.drawBitmap(b, null, new RectF(left, top, left + bw * scale, top + bh * scale), null);
    }

    private void drawLabel(Canvas c, String s, float x, float y) {
        float tw = labelTextPaint.measureText(s) + dp(16);
        RectF r = new RectF(x, y, x + tw, y + dp(22));
        c.drawRoundRect(r, dp(11), dp(11), labelBgPaint);
        c.drawText(s, x + dp(8), y + dp(15), labelTextPaint);
    }
}
