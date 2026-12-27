package com.videosr.app;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Matrix;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.RectF;
import android.view.MotionEvent;
import android.view.ScaleGestureDetector;
import android.view.View;

public class CompareView extends View {
    private Bitmap orig, sr;
    private String leftLabel = "原图", rightLabel = "AI 超分";

    public void setLabels(String l, String r) { this.leftLabel = l; this.rightLabel = r; postInvalidate(); }
    private float divider = 0.5f;
    private float scale = 1.0f, pinchBase = 1.0f;
    private float panX = 0, panY = 0;

    private float lastX = 0, lastY = 0, downX = 0, downY = 0;
    private boolean dragging = false, pinching = false, dragDividerMode = true;
    private long lastTapTime = 0;

    private final Paint bmpPaint = new Paint(Paint.ANTI_ALIAS_FLAG | Paint.FILTER_BITMAP_FLAG);
    private final Paint fillPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint textPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Matrix mBase = new Matrix();
    private final Matrix mDraw = new Matrix();

    private final RectF minusRect = new RectF(), plusRect = new RectF(), resetRect = new RectF(), pctRect = new RectF();
    private final RectF minusTap = new RectF(), plusTap = new RectF(), resetTap = new RectF();

    private final ScaleGestureDetector scaleDetector;

    public CompareView(Context context) {
        super(context);
        setClickable(true);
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
                return true;
            }
            @Override public void onScaleEnd(ScaleGestureDetector detector) {
                pinching = false;
                if (scale <= 1.01f) resetView(false);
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
                dragDividerMode = (scale <= 1.01f || Math.abs(lastX - getWidth() * divider) <= dp(22));
                dragging = true;
                getParent().requestDisallowInterceptTouchEvent(true);
                break;
            case MotionEvent.ACTION_POINTER_DOWN:
                dragging = false;
                getParent().requestDisallowInterceptTouchEvent(true);
                break;
            case MotionEvent.ACTION_MOVE:
                if (!pinching && dragging && ev.getPointerCount() == 1) {
                    float x = ev.getX(0), y = ev.getY(0);
                    float dx = x - lastX, dy = y - lastY;
                    if (!dragDividerMode && scale > 1.01f) {
                        panX += dx; panY += dy;
                        clampPan();
                    } else {
                        divider = clamp(divider + dx / Math.max(1f, getWidth()), 0.03f, 0.97f);
                    }
                    lastX = x; lastY = y;
                    invalidate();
                }
                break;
            case MotionEvent.ACTION_POINTER_UP:
                if (ev.getPointerCount() <= 2) {
                    // 双指松开一根后剩余手指立即可继续平移/拖线，不用重新抬手触摸
                    int rem = ev.getActionIndex() == 0 ? 1 : 0;
                    lastX = downX = ev.getX(rem); lastY = downY = ev.getY(rem);
                    dragging = true;
                    if (dragDividerMode) dragDividerMode = (scale <= 1.01f);
                }
                break;
            case MotionEvent.ACTION_UP:
                getParent().requestDisallowInterceptTouchEvent(false);
                float ux = ev.getX(), uy = ev.getY();
                double move = Math.hypot(ux - downX, uy - downY);
                if (move < dp(10)) {
                    if (minusTap.contains(ux, uy)) { stepZoom(-0.5f); return true; }
                    if (plusTap.contains(ux, uy)) { stepZoom(0.5f); return true; }
                    if (resetTap.contains(ux, uy)) { resetView(true); return true; }
                    long now = System.currentTimeMillis();
                    if (now - lastTapTime < 320) {
                        if (scale > 1.05f) resetView(false);
                        else { scale = 2.5f; panX = 0; panY = 0; invalidate(); }
                        lastTapTime = 0;
                        return true;
                    }
                    lastTapTime = now;
                }
                dragging = false;
                break;
            case MotionEvent.ACTION_CANCEL:
                dragging = false; pinching = false;
                getParent().requestDisallowInterceptTouchEvent(false);
                break;
        }
        return true;
    }

    private void stepZoom(float delta) {
        scale = clamp(scale + delta, 1f, 8f);
        if (scale <= 1.01f) { scale = 1f; panX = 0; panY = 0; }
        clampPan();
        invalidate();
    }

    @Override
    protected void onDraw(Canvas canvas) {
        super.onDraw(canvas);
        float w = getWidth(), h = getHeight();
        canvas.drawColor(Color.BLACK);

        // 底层：超分图（右侧显示），顶层：原图（裁切左侧 divider 区域）
        drawLayer(canvas, sr, null, w, h, false);
        canvas.save();
        canvas.clipRect(0, 0, w * divider, h);
        drawLayer(canvas, orig, null, w, h, true);
        canvas.restore();

        // 分割线与手柄
        float x = w * divider;
        fillPaint.setColor(Color.WHITE);
        fillPaint.setStyle(Paint.Style.FILL);
        canvas.drawRect(x - dp(1.2f), 0, x + dp(1.2f), h, fillPaint);

        float r = dp(15);
        canvas.drawCircle(x, h / 2f, r + dp(1.5f), fillPaint);
        fillPaint.setColor(0xeeffffff);
        canvas.drawCircle(x, h / 2f, r, fillPaint);

        fillPaint.setColor(Color.BLACK);
        fillPaint.setStyle(Paint.Style.STROKE);
        fillPaint.setStrokeWidth(dp(1.6f));
        fillPaint.setStrokeCap(Paint.Cap.ROUND);
        float chH = dp(3.2f), chW = dp(2.2f), cy = h / 2f;
        float lx = x - dp(3.5f), rx = x + dp(3.5f);
        canvas.drawLine(lx + chW, cy - chH, lx - chW, cy, fillPaint);
        canvas.drawLine(lx - chW, cy, lx + chW, cy + chH, fillPaint);
        canvas.drawLine(rx - chW, cy - chH, rx + chW, cy, fillPaint);
        canvas.drawLine(rx + chW, cy, rx - chW, cy + chH, fillPaint);
        fillPaint.setStyle(Paint.Style.FILL);

        // 标签
        drawBadge(canvas, leftLabel, dp(8), dp(8), true);
        drawBadgeRight(canvas, rightLabel, w - dp(8), dp(8));

        // 右下紧凑缩放控制条（内置在画布内，不占额外布局高度）
        float bw = dp(124), bh = dp(28);
        float bx = w - dp(8) - bw, by = h - dp(8) - bh;
        fillPaint.setColor(0xeeffffff);
        RectF bar = new RectF(bx, by, bx + bw, by + bh);
        canvas.drawRoundRect(bar, bh / 2, bh / 2, fillPaint);

        textPaint.setColor(Color.BLACK);
        textPaint.setTextSize(dp(12));
        textPaint.setFakeBoldText(true);
        textPaint.setTextAlign(Paint.Align.CENTER);
        float ty = by + bh * 0.68f;
        canvas.drawText("−", bx + dp(15), ty, textPaint);
        textPaint.setTextSize(dp(10));
        canvas.drawText(Math.round(scale * 100) + "%", bx + dp(46), ty - dp(0.5f), textPaint);
        textPaint.setTextSize(dp(12));
        canvas.drawText("+", bx + dp(78), ty, textPaint);
        canvas.drawText("↺", bx + dp(106), ty, textPaint);
        textPaint.setFakeBoldText(false);

        minusTap.set(bx - dp(2), by, bx + dp(28), by + bh);
        pctRect.set(bx + dp(28), by, bx + dp(62), by + bh);
        plusTap.set(bx + dp(62), by, bx + dp(94), by + bh);
        resetTap.set(bx + dp(94), by, bx + bw + dp(2), by + bh);
    }

    private void drawLayer(Canvas canvas, Bitmap bmp, String placeholder, float w, float h, boolean isLeft) {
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
            String msg = isLeft ? "原图待载入" : "超分画面实时预览";
            canvas.drawText(msg, w / 2f, h / 2f + dp(4), textPaint);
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
