package com.videosr.app;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Matrix;
import android.graphics.Paint;
import android.graphics.RectF;
import android.view.MotionEvent;
import android.view.ScaleGestureDetector;
import android.view.View;

/**
 * 干净版原图/超分对比预览：画面内只有细对比线与角落小标签（无中央圆钮、无缩放胶囊遮挡）。
 * 外部底部控制条通过 setDividerRatio / stepZoomBy / resetCompare 控制对比线与缩放。
 */
public class CompareView extends View {
    public interface OnCompareChangeListener { void onCompareChanged(float divider, float scale); }

    private Bitmap orig, sr;
    private String leftLabel = "原图", rightLabel = "AI 超分";
    private OnCompareChangeListener changeListener;
    public void setOnCompareChangeListener(OnCompareChangeListener l) { this.changeListener = l; }
    private void notifyChange() { if (changeListener != null) changeListener.onCompareChanged(divider, scale); }

    public void setLabels(String l, String r) { this.leftLabel = l; this.rightLabel = r; postInvalidate(); }
    private float divider = 0.5f;
    private float scale = 1.0f, pinchBase = 1.0f;
    private float panX = 0, panY = 0;

    private float lastX = 0, lastY = 0, downX = 0, downY = 0;
    private boolean dragging = false, pinching = false, dragDividerMode = true;
    private long lastTapTime = 0;

    public float getDividerRatio() { return divider; }
    public float getScaleValue() { return scale; }
    public void setDividerRatio(float r) {
        divider = clamp(r, 0.03f, 0.97f);
        invalidate();
        notifyChange();
    }
    public void stepZoomBy(float delta) { stepZoom(delta); }
    public void resetCompare() { resetView(true); notifyChange(); }

    private final Paint bmpPaint = new Paint(Paint.ANTI_ALIAS_FLAG | Paint.FILTER_BITMAP_FLAG);
    private final Paint fillPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint lineShadowPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint textPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Matrix mBase = new Matrix();

    private final ScaleGestureDetector scaleDetector;

    public CompareView(Context context) {
        super(context);
        setClickable(true);
        lineShadowPaint.setColor(0x55000000);
        lineShadowPaint.setStyle(Paint.Style.FILL);
        scaleDetector = new ScaleGestureDetector(context, new ScaleGestureDetector.SimpleOnScaleGestureListener() {
            @Override public boolean onScaleBegin(ScaleGestureDetector detector) {
                pinching = true;
                pinchBase = scale;
                return true;
            }
            @Override public boolean onScale(ScaleGestureDetector detector) {
                scale = clamp(pinchBase * detector.getScaleFactor(), 1f, 8f);
                clampPan();
                invalidate();
                notifyChange();
                return true;
            }
            @Override public void onScaleEnd(ScaleGestureDetector detector) {
                pinching = false;
                if (scale <= 1.01f) { resetView(false); notifyChange(); }
                invalidate();
            }
        });
        textPaint.setSubpixelText(true);
    }

    public void setImages(Bitmap orig, Bitmap sr) {
        this.orig = orig;
        this.sr = sr;
        postInvalidate();
    }

    private float clamp(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }

    private void clampPan() {
        float w = getWidth(), h = getHeight();
        Bitmap ref = orig != null ? orig : sr;
        if (w <= 0 || h <= 0 || ref == null || ref.getWidth() <= 0 || ref.getHeight() <= 0) { panX = 0; panY = 0; return; }
        float fit = Math.min(w / (float) ref.getWidth(), h / (float) ref.getHeight());
        float mx = Math.max(0, (ref.getWidth() * fit * scale - w) / 2f);
        float my = Math.max(0, (ref.getHeight() * fit * scale - h) / 2f);
        panX = clamp(panX, -mx, mx);
        panY = clamp(panY, -my, my);
    }

    private void resetView(boolean resetDiv) {
        scale = 1f; panX = 0; panY = 0;
        if (resetDiv) divider = 0.5f;
        invalidate();
    }

    private float dp(float v) { return v * getResources().getDisplayMetrics().density; }

    @Override
    public boolean onTouchEvent(MotionEvent ev) {
        scaleDetector.onTouchEvent(ev);
        int idx = ev.getActionIndex();
        switch (ev.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                downX = lastX = ev.getX(idx);
                downY = lastY = ev.getY(idx);
                dragDividerMode = (scale <= 1.01f || Math.abs(lastX - getWidth() * divider) <= dp(28));
                dragging = true;
                if (getParent() != null) getParent().requestDisallowInterceptTouchEvent(true);
                break;
            case MotionEvent.ACTION_POINTER_DOWN:
                dragging = false;
                if (getParent() != null) getParent().requestDisallowInterceptTouchEvent(true);
                break;
            case MotionEvent.ACTION_MOVE:
                if (!pinching && dragging && ev.getPointerCount() == 1) {
                    float x = ev.getX(0), y = ev.getY(0);
                    float dx = x - lastX, dy = y - lastY;
                    if (!dragDividerMode && scale > 1.01f) {
                        panX += dx; panY += dy;
                        clampPan();
                    } else if (Math.abs(x - downX) > dp(2) || Math.abs(y - downY) > dp(2)) {
                        divider = clamp(divider + dx / Math.max(1f, getWidth()), 0.03f, 0.97f);
                        notifyChange();
                    }
                    lastX = x; lastY = y;
                    invalidate();
                }
                break;
            case MotionEvent.ACTION_POINTER_UP:
                if (ev.getPointerCount() <= 2) {
                    int rem = ev.getActionIndex() == 0 ? 1 : 0;
                    lastX = downX = ev.getX(rem); lastY = downY = ev.getY(rem);
                    dragging = true;
                    if (dragDividerMode) dragDividerMode = (scale <= 1.01f);
                }
                break;
            case MotionEvent.ACTION_UP:
                if (getParent() != null) getParent().requestDisallowInterceptTouchEvent(false);
                float ux = ev.getX(), uy = ev.getY();
                double move = Math.hypot(ux - downX, uy - downY);
                if (move < dp(10)) {
                    long now = System.currentTimeMillis();
                    if (now - lastTapTime < 320) {
                        if (scale > 1.05f) { resetView(false); }
                        else { scale = 2.5f; panX = 0; panY = 0; clampPan(); }
                        invalidate();
                        notifyChange();
                        lastTapTime = 0;
                        return true;
                    }
                    lastTapTime = now;
                    // 1x 下单击画面直接把对比线移到点击处，放大时单击不移动画面
                    if (scale <= 1.01f && getWidth() > 0) {
                        divider = clamp(ux / getWidth(), 0.03f, 0.97f);
                        invalidate();
                        notifyChange();
                    }
                }
                dragging = false;
                break;
            case MotionEvent.ACTION_CANCEL:
                dragging = false; pinching = false;
                if (getParent() != null) getParent().requestDisallowInterceptTouchEvent(false);
                break;
        }
        return true;
    }

    private void stepZoom(float delta) {
        scale = clamp(scale + delta, 1f, 8f);
        if (scale <= 1.01f) { scale = 1f; panX = 0; panY = 0; }
        clampPan();
        invalidate();
        notifyChange();
    }

    @Override
    protected void onDraw(Canvas canvas) {
        super.onDraw(canvas);
        float w = getWidth(), h = getHeight();
        canvas.drawColor(Color.BLACK);

        // 底层：超分图（右侧显示），顶层：原图（裁切左侧 divider 区域）
        drawLayer(canvas, sr, w, h, false);
        canvas.save();
        canvas.clipRect(0, 0, w * divider, h);
        drawLayer(canvas, orig, w, h, true);
        canvas.restore();
        if (orig == null && sr == null) {
            textPaint.setColor(0xFF999999);
            textPaint.setTextSize(dp(12));
            textPaint.setTextAlign(Paint.Align.CENTER);
            canvas.drawText("超分画面实时预览", w / 2f, h / 2f + dp(4), textPaint);
        }

        // 细对比线（带柔和暗边，浅色画面下同样清晰，无圆钮不挡视野）
        float x = w * divider;
        canvas.drawRect(x - dp(2.2f), 0, x + dp(2.2f), h, lineShadowPaint);
        fillPaint.setColor(Color.WHITE);
        fillPaint.setStyle(Paint.Style.FILL);
        canvas.drawRect(x - dp(1.1f), 0, x + dp(1.1f), h, fillPaint);

        // 标签
        drawBadge(canvas, leftLabel, dp(8), dp(8), true);
        drawBadgeRight(canvas, rightLabel, w - dp(8), dp(8));
    }

    private void drawLayer(Canvas canvas, Bitmap bmp, float w, float h, boolean isLeft) {
        if (bmp != null && !bmp.isRecycled() && bmp.getWidth() > 0) {
            float bw = bmp.getWidth(), bh = bmp.getHeight();
            float fit = Math.min(w / bw, h / bh);
            mBase.reset();
            mBase.setScale(fit * scale, fit * scale);
            float dx = (w - bw * fit) / 2f + panX;
            float dy = (h - bh * fit) / 2f + panY;
            mBase.postTranslate(dx, dy);
            canvas.drawBitmap(bmp, mBase, bmpPaint);
        } else {
            textPaint.setColor(0xFF999999);
            textPaint.setTextSize(dp(11));
            textPaint.setTextAlign(Paint.Align.CENTER);
            if (isLeft) {
                String msg = "超分画面实时预览";
                canvas.drawText(msg, w / 2f, h / 2f + dp(4), textPaint);
            }
        }
    }

    private void drawBadge(Canvas canvas, String s, float x, float y, boolean darkBg) {
        textPaint.setTextSize(dp(10));
        textPaint.setFakeBoldText(true);
        textPaint.setTextAlign(Paint.Align.LEFT);
        float tw = textPaint.measureText(s);
        RectF r = new RectF(x - dp(6), y - dp(2), x + tw + dp(6), y + dp(19));
        fillPaint.setColor(darkBg ? 0xaa000000 : 0xe6ffffff);
        canvas.drawRoundRect(r, dp(10), dp(10), fillPaint);
        textPaint.setColor(darkBg ? Color.WHITE : Color.BLACK);
        canvas.drawText(s, x, y + dp(13), textPaint);
        textPaint.setFakeBoldText(false);
    }

    private void drawBadgeRight(Canvas canvas, String s, float right, float y) {
        textPaint.setTextSize(dp(10));
        float tw = textPaint.measureText(s);
        drawBadge(canvas, s, right - tw - dp(6), y, false);
        textPaint.setTextAlign(Paint.Align.LEFT);
    }
}
