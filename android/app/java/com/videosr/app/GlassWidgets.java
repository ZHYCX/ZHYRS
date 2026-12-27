package com.videosr.app;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.LinearGradient;
import android.graphics.Paint;
import android.graphics.RadialGradient;
import android.graphics.Rect;
import android.graphics.RectF;
import android.graphics.Shader;
import android.graphics.Typeface;
import android.graphics.drawable.Drawable;
import android.view.Choreographer;
import android.view.View;
import android.view.ViewGroup;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.SeekBar;
import android.widget.TextView;
import java.util.WeakHashMap;

/** 液态玻璃控件集合：弹性玻璃透镜分段器、玻璃轨道+玻璃球数值滑块。 */
public class GlassWidgets {
    private static final WeakHashMap<TextView, Boolean> SEL = new WeakHashMap<>();
    private static final WeakHashMap<View, Boolean> CHIPS = new WeakHashMap<>();
    public static void markChip(TextView t, boolean sel) { CHIPS.put(t, Boolean.TRUE); SEL.put(t, sel); }

    public static void setSel(TextView t, boolean sel) { SEL.put(t, sel); }
    public static boolean isSel(TextView t) { return Boolean.TRUE.equals(SEL.get(t)); }

    private static float dpF(Context c, float v) { return v * c.getResources().getDisplayMetrics().density; }
    private static int dp(Context c, float v) { return Math.round(dpF(c, v)); }

    /** 烟灰 / 晶莹 液态玻璃透镜（带多层柔影、顶边镜面高光、渐变玻璃体）。 */
    public static class GlassLensDrawable extends Drawable {
        private final boolean night;
        private final Paint p = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final RectF rf = new RectF();
        private final android.graphics.Path clipP = new android.graphics.Path();
        private float boost = 1f;
        public GlassLensDrawable(boolean night) { this.night = night; }
        public void setBoost(float b) {
            if (Math.abs(this.boost - b) > 0.0008f) { this.boost = b; invalidateSelf(); }
        }
        @Override public void draw(Canvas c) {
            Rect b = getBounds();
            if (b.width() < 4 || b.height() < 4) return;
            float r = b.height() * 0.5f;
            float ds = b.height() / 46f;
            float prism = Math.min(1.4f, 0.22f + Math.max(0f, boost - 1f) * 2.4f);

            // 1. 柔和外投影
            rf.set(b.left + 1.5f*ds, b.top + 3.2f*ds, b.right - 1.5f*ds, b.bottom + 3.2f*ds);
            p.setShader(null); p.setStyle(Paint.Style.FILL); p.setColor(night ? 0x40000000 : 0x1F000000);
            c.drawRoundRect(rf, r, r, p);

            // 2. 半透明液态玻璃体（不是实心白块，能透出底下的背景与材质）
            rf.set(b.left, b.top, b.right, b.bottom);
            p.setShader(new LinearGradient(b.left, b.top, b.left, b.bottom,
                    night ? new int[]{0xE6383942, 0xC42A2B32} : new int[]{0xE6FFFFFF, 0xC4F7F9FF}, null, Shader.TileMode.CLAMP));
            c.drawRoundRect(rf, r, r, p);
            p.setShader(null);

            // 3. 内部色散焦散光带（裁切在胶囊内部，不产生第二个外圈）
            clipP.reset();
            clipP.addRoundRect(rf, r, r, android.graphics.Path.Direction.CW);
            int sc = c.save();
            c.clipPath(clipP);
            float cx = rf.centerX(), cy = rf.centerY();
            float spread = rf.width() * (0.18f + prism * 0.12f);
            float dx = (float) Math.sin(cx * 0.01f) * rf.width() * 0.12f;
            p.setShader(new LinearGradient(cx - rf.width()*0.48f + dx, cy - rf.height()*0.4f, cx - rf.width()*0.48f + spread + dx, cy + rf.height()*0.5f,
                    new int[]{0x00000000, night ? 0x6048D8FF : 0x5048D8FF, night ? 0x58B070FF : 0x48B070FF, night ? 0x50FF68B8 : 0x42FF68B8, 0x00000000, night ? 0x44FFD24D : 0x38FFD24D, 0x00000000},
                    new float[]{0f, 0.14f, 0.25f, 0.36f, 0.48f, 0.72f, 0.96f}, Shader.TileMode.CLAMP));
            c.drawRect(rf, p);
            p.setShader(null);
            c.restoreToCount(sc);

            // 4. 顶部镜面高光弧
            p.setStyle(Paint.Style.STROKE); p.setStrokeWidth(Math.max(1.2f, 1.4f * ds));
            p.setColor(night ? 0x66FFFFFF : 0xB8FFFFFF);
            rf.set(b.left + 3f*ds, b.top + 1.5f*ds, b.right - 3f*ds, b.bottom - 2f*ds);
            c.drawArc(rf, 192f, 156f, false, p);

            // 5. 外缘彩虹色散光纹（SweepGradient 非均匀彩虹弧段，贴在同一胶囊边缘上）
            p.setStrokeWidth(Math.max(2f, (1.8f + prism * 1.2f) * ds));
            android.graphics.SweepGradient sg = new android.graphics.SweepGradient(cx, cy,
                    new int[]{0x00000000, night ? 0xB85CE6FF : 0xA83CD0FF, night ? 0xA8B080FF : 0x95A060FF, night ? 0x9EFF6EC8 : 0x88FF58B0, 0x00000000, 0x00000000, night ? 0x90FFD659 : 0x85FFC840, night ? 0x8046F0B8 : 0x7540E8B0, 0x00000000},
                    new float[]{0f, 0.08f, 0.16f, 0.25f, 0.36f, 0.55f, 0.68f, 0.78f, 1f});
            p.setShader(sg);
            rf.set(b.left + 0.9f, b.top + 0.9f, b.right - 0.9f, b.bottom - 0.9f);
            c.drawRoundRect(rf, r, r, p);
            p.setShader(null); p.setStyle(Paint.Style.FILL);
        }
        @Override public void setAlpha(int alpha) { p.setAlpha(alpha); }
        @Override public void setColorFilter(android.graphics.ColorFilter cf) { p.setColorFilter(cf); }
        @Override public int getOpacity() { return android.graphics.PixelFormat.TRANSLUCENT; }
    }

    /** 磨砂玻璃外轨道（分段器与底栏背景）。 */
    public static class GlassTrackBgDrawable extends Drawable {
        private final boolean night;
        private final Paint p = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final RectF rf = new RectF();
        public GlassTrackBgDrawable(boolean night) { this.night = night; }
        @Override public void draw(Canvas c) {
            Rect b = getBounds();
            if (b.width() < 4 || b.height() < 4) return;
            float r = b.height() * 0.5f;
            rf.set(b.left, b.top, b.right, b.bottom);
            p.setStyle(Paint.Style.FILL);
            p.setColor(night ? 0xFF1A1A1E : 0xFFF2F2F7);
            c.drawRoundRect(rf, r, r, p);
        }
        @Override public void setAlpha(int alpha) { p.setAlpha(alpha); }
        @Override public void setColorFilter(android.graphics.ColorFilter cf) { p.setColorFilter(cf); }
        @Override public int getOpacity() { return android.graphics.PixelFormat.OPAQUE; }
    }

    /** 玻璃胶囊轨道背景（用于 LayerDrawable）。 */
    private static android.graphics.drawable.GradientDrawable pillBg(int top, int bottom, float r) {
        android.graphics.drawable.GradientDrawable g = new android.graphics.drawable.GradientDrawable(
                android.graphics.drawable.GradientDrawable.Orientation.TOP_BOTTOM, new int[]{top, bottom});
        g.setCornerRadius(r);
        return g;
    }

    /** SeekBar 清澈玻璃球拇指。 */
    private static class GlassThumb extends Drawable {
        private final boolean night;
        private final float d;
        private final Paint p = new Paint(Paint.ANTI_ALIAS_FLAG);
        GlassThumb(boolean night, float f) { this.night = night; this.d = f; }
        @Override public int getIntrinsicWidth() { return Math.round(28 * d); }
        @Override public int getIntrinsicHeight() { return Math.round(28 * d); }
        @Override public void draw(Canvas c) {
            Rect b = getBounds();
            float cx = b.centerX(), cy = b.centerY(), rad = 10.8f * d;
            // 玻璃球悬浮柔影
            p.setShader(null);
            p.setColor(0x14000000); c.drawCircle(cx, cy + 2.2f * d, rad + 0.8f * d, p);
            // 清透玻璃球体（折射高光 + 冷蓝环境反射）
            p.setShader(new RadialGradient(cx - 3.5f * d, cy - 4.5f * d, rad * 1.7f,
                    new int[]{0xFFFFFFFF, night ? 0xFFE8E8EC : 0xFFFFFFFF, night ? 0xFFCFCFD6 : 0xFFECECEF}, null, Shader.TileMode.CLAMP));
            c.drawCircle(cx, cy, rad, p);
            p.setShader(null);
            // 高光斑
            p.setColor(0xFFFFFFFF);
            c.drawOval(new RectF(cx - 6.5f * d, cy - 7.4f * d, cx - 1.0f * d, cy - 3.8f * d), p);
            // 底部亮弧与折光外圈
            p.setStyle(Paint.Style.STROKE);
            p.setStrokeWidth(1.5f * d);
            p.setColor(0xD8FFFFFF);
            c.drawArc(new RectF(cx - rad + 3f*d, cy - rad + 3f*d, cx + rad - 3f*d, cy + rad - 3f*d), 22f, 136f, false, p);
            p.setStrokeWidth(1.2f * d);
            p.setColor(0xF0FFFFFF);
            c.drawCircle(cx, cy, rad - 0.7f * d, p);
            p.setStrokeWidth(0.7f * d);
            p.setColor(night ? 0x55FFFFFF : 0x24000000);
            c.drawCircle(cx, cy, rad + 0.2f * d, p);
            p.setStyle(Paint.Style.FILL);
        }
        @Override public void setAlpha(int alpha) { p.setAlpha(alpha); }
        @Override public void setColorFilter(android.graphics.ColorFilter cf) { p.setColorFilter(cf); }
        @Override public int getOpacity() { return android.graphics.PixelFormat.TRANSLUCENT; }
    }

    public static void styleSeekBar(SeekBar sb, boolean night) {
        if (sb == null) return;
        float d = sb.getContext().getResources().getDisplayMetrics().density;
        sb.setProgressBackgroundTintList(null);
        sb.setProgressTintList(null);
        sb.setSecondaryProgressTintList(null);
        sb.setThumbTintList(null);
        sb.setBackgroundTintList(null);
        sb.setSplitTrack(false);
        sb.setThumb(new GlassThumb(night, d));
        int ins = Math.round(6 * d);
        android.graphics.drawable.Drawable bgLayer = new android.graphics.drawable.InsetDrawable(
                pillBg(night ? 0x30FFFFFF : 0x26000000, night ? 0x22FFFFFF : 0x1C000000, 99f), 0, ins, 0, ins);
        android.graphics.drawable.ClipDrawable progLayer = new android.graphics.drawable.ClipDrawable(
                new android.graphics.drawable.InsetDrawable(
                        pillBg(night ? 0xFFEDEDF0 : 0xFF1A1A1C, night ? 0xFFFFFFFF : 0xFF000000, 99f), 0, ins, 0, ins),
                android.view.Gravity.LEFT, android.graphics.drawable.ClipDrawable.HORIZONTAL);
        android.graphics.drawable.LayerDrawable ld = new android.graphics.drawable.LayerDrawable(new android.graphics.drawable.Drawable[]{bgLayer, progLayer});
        ld.setId(0, android.R.id.background);
        ld.setId(1, android.R.id.progress);
        sb.setProgressDrawable(ld);
        sb.post(() -> { int p = sb.getProgress(); ld.findDrawableByLayerId(android.R.id.progress).setLevel(sb.getMax() > 0 ? Math.round(p * 10000f / sb.getMax()) : 0); sb.invalidate(); });
        sb.setMinimumHeight(Math.round(34 * d));
        sb.setPadding(0, 0, 0, 0);
        sb.invalidate();
    }

    private static class RTag { static int skipId() { return 0x7f0f0991; } }

    public static boolean isChipRow(View v) {
        if (!(v instanceof LinearLayout)) return false;
        LinearLayout ll = (LinearLayout) v;
        if (ll.getOrientation() != LinearLayout.HORIZONTAL || ll.getChildCount() < 2) return false;
        for (int i = 0; i < ll.getChildCount(); i++) {
            View ch = ll.getChildAt(i);
            if (!(ch instanceof TextView)) return false;
            ViewGroup.LayoutParams lp = ch.getLayoutParams();
            if (!Boolean.TRUE.equals(CHIPS.get(ch))) return false;
        }
        return true;
    }

    public static void wrapAllChipRows(View rootView, boolean night) {
        if (!(rootView instanceof ViewGroup)) return;
        ViewGroup g = (ViewGroup) rootView;
        if (!(rootView instanceof GlassSegBar) && isChipRow(rootView) && g.getChildCount() > 0) {
            android.view.ViewParent vp = rootView.getParent();
            if (vp instanceof GlassSegBar) return;
            if (vp instanceof ViewGroup) {
                ViewGroup parent = (ViewGroup) vp;
                int idx = parent.indexOfChild(rootView);
                android.view.ViewGroup.LayoutParams lp = rootView.getLayoutParams();
                if (idx >= 0) {
                    GlassSegBar gsb = new GlassSegBar(rootView.getContext(), (LinearLayout) rootView, night);
                    parent.addView(gsb, idx, lp);
                    gsb.notifyChipState();
                }
            }
            return;
        }
        int n = g.getChildCount();
        View[] snap = new View[n];
        for (int i = 0; i < n; i++) snap[i] = g.getChildAt(i);
        for (int i = 0; i < n; i++) {
            if (snap[i] != null && snap[i].getParent() == g) wrapAllChipRows(snap[i], night);
        }
    }

    private static final WeakHashMap<TextView, Boolean> LAST_SEL = new WeakHashMap<>();
    private static boolean isSelChanged(TextView t, boolean sel) {
        Boolean prev = LAST_SEL.get(t);
        LAST_SEL.put(t, sel);
        return prev == null || prev.booleanValue() != sel;
    }
    public static void styleChipInGlass(TextView t, boolean sel, boolean night) {
        t.setBackgroundColor(Color.TRANSPARENT);
        int tc = sel ? (night ? 0xFFFFFFFF : 0xFF000000) : (night ? 0xFF9E9EA4 : 0xFF6E6E73);
        if (t.getWidth() > 0 && isSelChanged(t, sel)) {
            android.animation.ValueAnimator cv = android.animation.ValueAnimator.ofObject(new android.animation.ArgbEvaluator(), t.getCurrentTextColor(), tc);
            cv.setDuration(200);
            cv.addUpdateListener(a -> t.setTextColor((Integer) a.getAnimatedValue()));
            cv.start();
        } else { t.setTextColor(tc); }
        t.setTypeface(sel ? Typeface.DEFAULT_BOLD : Typeface.DEFAULT);
        t.setElevation(0f);
    }

    private static float tWidthRatio(float curW, float tgtW) {
        if (tgtW <= 1f) return 1f;
        return Math.max(0.66f, Math.min(1.5f, curW / tgtW));
    }

    /** 双弹簧液态透镜分段器：左右边缘独立弹簧跟随，产生滑动拉长与回弹。 */
    public static class GlassSegBar extends FrameLayout {
        private final LinearLayout row;
        private final View lens;
        private final boolean night;
        private TextView targetChip = null;
        private float curL = 0, curR = 0, vL = 0, vR = 0, tgtL = 0, tgtR = 0;
        private boolean placed = false, animating = false, attached = false;
        private long lastNs = 0;
        private final int pad;

        private final Choreographer.FrameCallback frameCb = new Choreographer.FrameCallback() {
            @Override public void doFrame(long frameTimeNanos) {
                if (!animating) return;
                float dt = (frameTimeNanos - lastNs) / 1e9f;
                lastNs = frameTimeNanos;
                if (dt <= 0f) dt = 1f / 60f;
                if (dt > 0.034f) dt = 0.034f;
                // 4 子步半隐式欧拉积分，保证高刷屏稳定
                float h = dt / 4f;
                // 前进方向前缘更紧、后缘滞后拉伸，形成液滴尾迹与回弹（与原生 glassEffectID 形变观感一致）
                float dir = ((tgtL + tgtR) - (curL + curR)) >= 0f ? 1f : -1f;
                float kL, cL, kR, cR;
                if (dir > 0f) { kR = 580f; cR = 40f; kL = 380f; cL = 29f; }
                else { kL = 580f; cL = 40f; kR = 380f; cR = 29f; }
                for (int i = 0; i < 4; i++) {
                    float aL = -kL * (curL - tgtL) - cL * vL;
                    float aR = -kR * (curR - tgtR) - cR * vR;
                    vL += aL * h; curL += vL * h;
                    vR += aR * h; curR += vR * h;
                }
                float minW = dp(getContext(), 20);
                if (curR - curL < minW) { float mid = (curL + curR) * 0.5f; curL = mid - minW * 0.5f; curR = mid + minW * 0.5f; vL = vR = 0; }
                applyBounds();
                if (Math.abs(tgtL - curL) < 0.22f && Math.abs(tgtR - curR) < 0.22f
                        && Math.abs(vL) < 6f && Math.abs(vR) < 6f) {
                    curL = tgtL; curR = tgtR; vL = vR = 0f;
                    lens.setScaleX(1f); lens.setScaleY(1f);
                    applyBounds();
                    animating = false;
                    Choreographer.getInstance().removeFrameCallback(frameCb);
                } else {
                    Choreographer.getInstance().postFrameCallback(this);
                }
            }
        };

        public GlassSegBar(Context ctx, LinearLayout childRow, boolean night) {
            super(ctx);
            this.row = childRow;
            this.night = night;
            this.pad = dp(ctx, 3);
            setPadding(pad, pad, pad, pad);
            setBackground(new GlassTrackBgDrawable(night));
            ViewParentHelper.detach(row);
            FrameLayout.LayoutParams lp = new FrameLayout.LayoutParams(-1, -2);
            addView(row, lp);
            lens = new View(ctx);
            lens.setBackground(new GlassLensDrawable(night));
            lens.setVisibility(View.INVISIBLE);
            lens.setClickable(false);
            addView(lens, 0, new FrameLayout.LayoutParams(0, 0));
            styleAllChildren();
        }

        private static class ViewParentHelper {
            static void detach(View v) {
                if (v.getParent() instanceof ViewGroup) ((ViewGroup) v.getParent()).removeView(v);
            }
        }

        private void styleAllChildren() {
            TextView found = null;
            for (int i = 0; i < row.getChildCount(); i++) {
                View ch = row.getChildAt(i);
                if (ch instanceof TextView) {
                    TextView t = (TextView) ch;
                    boolean s = isSel(t);
                    styleChipInGlass(t, s, night);
                    if (s) found = t;
                }
            }
            if (found != null) targetChip = found;
        }

        public void notifyChipState() {
            TextView found = null;
            for (int i = 0; i < row.getChildCount(); i++) {
                View ch = row.getChildAt(i);
                if (ch instanceof TextView) {
                    TextView t = (TextView) ch;
                    styleChipInGlass(t, isSel(t), night);
                    if (isSel(t)) found = t;
                }
            }
            if (found != null) {
                targetChip = found;
                requestLensTo(found, !placed || getWidth() == 0);
            }
        }

        private void computeTargets(TextView t) {
            if (t.getWidth() <= 0) return;
            tgtL = row.getLeft() + t.getLeft();
            tgtR = tgtL + t.getWidth();
        }

        private void applyBounds() {
            int left = Math.round(curL), right = Math.round(curR);
            int top = row.getTop();
            int bottom = row.getBottom();
            if (right > left && bottom > top) {
                lens.layout(left, top, right, bottom);
                // 透镜宽度已由双边缘弹簧自然拉伸/回弹，纵向微压按面积守恒，收敛时严格 1.0
                float ratio = tWidthRatio(curR - curL, tgtR - tgtL);
                float sy = Math.max(0.90f, Math.min(1.04f, 1f / (float) Math.sqrt(ratio)));
                lens.setPivotX(lens.getWidth() * 0.5f);
                lens.setPivotY(lens.getHeight() * 0.5f);
                lens.setScaleX(1f);
                lens.setScaleY(sy);
                lens.setVisibility(View.VISIBLE);
            }
        }

        private void requestLensTo(TextView t, boolean immediate) {
            if (t.getWidth() <= 0 || row.getHeight() <= 0) {
                postDelayed(() -> { if (t.getWidth() > 0 && row.getHeight() > 0) requestLensTo(t, !placed); }, 60);
                return;
            }
            computeTargets(t);
            if (immediate || !placed) {
                curL = tgtL; curR = tgtR; vL = 0; vR = 0;
                placed = true;
                applyBounds();
                return;
            }
            if (!animating) {
                animating = true;
                lastNs = System.nanoTime();
                Choreographer.getInstance().postFrameCallback(frameCb);
            }
        }

        @Override protected void onAttachedToWindow() {
            super.onAttachedToWindow();
            attached = true;
            post(() -> { styleAllChildren(); if (targetChip != null) requestLensTo(targetChip, !placed); });
        }

        @Override protected void onDetachedFromWindow() {
            attached = false;
            animating = false;
            Choreographer.getInstance().removeFrameCallback(frameCb);
            super.onDetachedFromWindow();
        }

        @Override protected void onSizeChanged(int w, int h, int oldw, int oldh) {
            super.onSizeChanged(w, h, oldw, oldh);
            if (w > 0 && h > 0) {
                if (targetChip != null && !animating) {
                    computeTargets(targetChip);
                    if (targetChip.getWidth() > 0) {
                        curL = tgtL; curR = tgtR; vL = vR = 0;
                        placed = true;
                        applyBounds();
                    } else {
                        postDelayed(() -> notifyChipState(), 50);
                    }
                }
            }
        }

        @Override protected void onLayout(boolean changed, int l, int t, int r, int b) {
            super.onLayout(changed, l, t, r, b);
            if (targetChip != null && targetChip.getWidth() > 0) {
                computeTargets(targetChip);
                if (!placed || !animating) {
                    curL = tgtL; curR = tgtR; vL = vR = 0;
                    placed = true;
                }
            }
            if (placed) applyBounds();
        }
    }
}
