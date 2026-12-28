package com.videosr.app;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.res.Configuration;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.media.MediaMetadataRetriever;
import android.net.Uri;
import android.os.Bundle;
import android.provider.MediaStore;
import android.text.TextUtils;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.io.File;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

public class MainActivity extends Activity {
    private static final int REQ_SR_ALBUM = 2001;
    private static final int REQ_SR_FILE = 2002;
    private static final int REQ_MODEL_ZIP = 2003;
    private static final int REQ_INT_ALBUM = 2004;
    private static final int REQ_INT_FILE = 2005;
    private static final int REQ_IMG_ALBUM = 2006;
    private static final int REQ_IMG_FILE = 2007;
    private static final int REQ_COMBO_ALBUM = 2008;
    private static final int REQ_COMBO_FILE = 2009;

    private boolean isNight;
    private int TEXT, SUB, BG, CARD, CHIP_BG, BORDER, PRIMARY_BG, PRIMARY_TEXT;
    private SharedPreferences prefs;

    // 底部 4 个功能标签（0超分 / 1补帧 / 2图片超分 / 3补帧超分）+ 第 4 号设置页（右上角齿轮进入）
    private static final int TAB_COUNT = 4;
    private static final int PAGE_COUNT = 5;
    private int lastMainTab = 0;
    private FrameLayout pageContainer;
    private final View[] pages = new View[PAGE_COUNT];
    private final TextView[] tabViews = new TextView[TAB_COUNT];
    private View srCompareBar;
    private View tabPill, tabBarFrame, tabRow;
    private android.animation.ValueAnimator tabStretchAnim;
    private float pillCurL = 0f, pillCurR = 0f, pillVL = 0f, pillVR = 0f, pillTgtL = 0f, pillTgtR = 0f;
    private float pillTargetCenter = 0f, pillBaseW = 60f;
    private float pillBoost = 1f, pillBoostV = 0f, pillBoostTarget = 1f;
    private boolean pillLongPressFired = false;
    private Runnable pillLongPressTask = null;
    private boolean pillPlaced = false, pillAnimating = false, pillDragging = false;
    private long pillLastNs = 0L;
    // 阻尼弹簧物理曲线（过冲约 14% 后回落再贴合 1.0），用于 Q 弹切换与按钮回弹
    private static final android.animation.TimeInterpolator Q_SPRING = t -> {
        if (t <= 0f) return 0f;
        if (t >= 1f) return 1f;
        return (float) (1.0 - Math.exp(-6.5 * t) * Math.cos(11.0 * t));
    };
    private double imgCustomMult = 1.5, intMotionStrength = 1.0;
    private android.widget.SeekBar imgMultSeek, intMotionSeek;
    private TextView imgMultValTv, intMotionValTv;
    private int currentTab = 0;

    // 模型数据
    private static final String[][] BUILTIN_MODELS = {
            {"realesr-general-x4v3", "4", "通用高清（首选）", "大多数视频选它就行：速度快、省电，画质清晰"},
            {"realesr-animevideov3-x4", "4", "动漫卡通专用", "适合动画视频：线条干净，处理速度快"},
            {"realesr-animevideov3-x2", "2", "快速放大（2倍省电）", "只放大 2 倍，速度最快，适合快速出片"},
            {"realesrgan-x4plus-anime", "4", "动漫精修（二次元）", "二次元插画精细放大，边缘细节更锐利"},
            {"realesrgan-x4plus", "4", "照片极致精修（图片）", "适合照片放大：还原真实纹理与边缘细节"},
    };
    private final List<String[]> modelItems = new ArrayList<>();

    // 超分页状态与控件
    private Uri srVideoUri = null;
    private File srDirectFile = null;
    private String srDisplayBase = "video";
    private int srSrcW = 1920, srSrcH = 1080, modelScale = 4, modelIndex = 0;
    private int srResIdx = 1, srDurIdx = 0;
    private int srShortEdge = 1080, srLastSeekSE = 1080;
    private boolean seekFromCode = false;
    private int srSharpIdx = 1, imgSharpIdx = 1;
    private static final String[] SHARP_NAMES = {"自然", "均衡", "高锐"};
    private static final float[] SHARP_SOFT = {0.65f, 0.35f, 0f};
    private String srScaleChoice = "auto";
    private boolean running = false, importingModel = false;
    private double testOverrideDur = -1;
    private int previewMode = 0;

    private static final int[] RES_SHORT_EDGES = {720, 1080, 1440, 2160, 0};
    private static final String[] RES_LABELS = {"720P", "1080P", "2K", "4K", "原生"};
    private static final String[] SCALE_KEYS = {"auto", "1", "2", "4", "native"};
    private static final String[] SCALE_LABELS = {"自动", "1×", "2×", "4×", "原生"};
    private static final String[] DUR_LABELS = {"3秒", "5秒", "10秒", "完整"};
    private static final double[] DUR_VALUES = {3, 5, 10, 0};
    private static final String[] SR_DUR_LABELS = {"完整", "3秒", "5秒", "10秒"};
    private static final double[] SR_DUR_VALUES = {0, 3, 5, 10};

    private ImageView srThumbIv;
    private TextView srNameTv, srDetailTv, srModelTv, srStageTv, srPctTv, srStatsTv, srEstTv, srResumeTv, srLogTv, srLogToggle;
    private TextView srTabMode0, srTabMode1, srPlayBtn, srShareBtn;
    private TextView srTabMode2, srResValTv;
    private android.widget.SeekBar srResSeek;
    private android.widget.VideoView srVideoView;
    private LinearLayout srResRow, srScaleRow, srDurRow, srSharpRow, srDoneRow;
    private Button srStartBtn;
    private ProgressBar srProgress;
    private CompareView srCompare;
    private LinearLayout srLogBox;
    private Bitmap prevOrig, prevSr, prevCO, prevCS;
    private Uri srOutputUri = null;

    // 补帧页状态与控件
    private Uri intVideoUri = null;
    private File intDirectFile = null;
    private int intMetaGen = 0;
    private String intName = "", intInfo = "", intBaseName = "video";
    private int intFactor = 2, intDurIdx = 1, intModelIdx = 1;
    private static final String[] INT_MODEL_LABELS = {"极速运动模型", "均衡运动模型", "精细运动模型"};
    private double intSourceFps = 30.0;
    private boolean intRunning = false;
    private LinearLayout intFactorRow, intDurRow, intDoneRow, intModelRow;
    private String intFpsMode = "mult";
    private int intTargetFps = 120, intShortEdge = 0;
    private LinearLayout intModeRow, intFpsRow, intShortRow, intFpsSeekRow;
    private LinearLayout intFactorWrap, intFpsWrap, intFpsSeekWrap;
    private final java.util.List<TextView> brandTvs = new java.util.ArrayList<>();
    private Button proBtn;
    private TextView proSubTv;
    private TextView intNameTv, intInfoTv, intFpsTv, intStageTv, intPctTv, intStatsTv, intShareBtn, intPlayBtn, intFpsSeekTv;
    private Button intStartBtn;
    private ProgressBar intProgress;
    private android.widget.SeekBar intFpsSeek;
    private CompareView intPreviewCv;
    private android.widget.VideoView intVideoView;
    private LinearLayout intResultSegRow;
    private TextView intOrigChip, intOutChip;
    private View intCompareBar;
    private int intResultMode = 1;
    private String selftestOutPath = null;
    private Bitmap intThumb = null, intPreviewBmp = null;
    private Uri intOutputUri = null;

    // 图片放大页状态与控件
    private Uri imgUri = null;
    private String imgModelId = "realesrgan-x4plus";
    private int imgModelScale = 4;
    private String imgScaleKey = "4"; // "2" "4" "native"
    private boolean imgRunning = false, imgSaved = false, imgLoading = false;
    private int imgLoadSeq = 0;
    private TextView imgStageTv, imgResultTv, imgModelTv, imgPlayBtn, imgShareBtn;
    private Button imgStartBtn;
    private LinearLayout imgScaleRow, imgSharpRow, imgDoneRow, imgShortRow;
    private int imgShortEdge = 0;
    private CompareView imgCompare;
    private Bitmap imgOrigP = null, imgSrP = null;
    private ImageView imgPreviewIv;
    private View imgPlaceholder;
    private Uri imgOutputMediaUri = null;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        prefs = getSharedPreferences("vsr_prefs", MODE_PRIVATE);
        int appMode = prefs.getInt("appearance", 0);
        int nightFlag = getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK;
        isNight = appMode == 1 ? false : (appMode == 2 ? true : (nightFlag == Configuration.UI_MODE_NIGHT_YES));
        if (isNight) {
            BG = Color.parseColor("#000000"); CARD = Color.parseColor("#000000");
            TEXT = Color.parseColor("#FFFFFF"); SUB = Color.parseColor("#8E8E93");
            CHIP_BG = Color.parseColor("#1A1A1E"); BORDER = Color.parseColor("#2EFFFFFF");
            PRIMARY_BG = Color.parseColor("#FFFFFF"); PRIMARY_TEXT = Color.BLACK;
        } else {
            BG = Color.parseColor("#FFFFFF"); CARD = Color.parseColor("#FFFFFF");
            TEXT = Color.parseColor("#111111"); SUB = Color.parseColor("#6E6E73");
            CHIP_BG = Color.parseColor("#F2F2F7"); BORDER = Color.parseColor("#1A000000");
            PRIMARY_BG = Color.parseColor("#111111"); PRIMARY_TEXT = Color.WHITE;
        }
        VideoProcessor.forceCpu = prefs.getBoolean("force_cpu", VideoProcessor.hadUncleanRun(this));

        getWindow().setStatusBarColor(BG);
        getWindow().setNavigationBarColor(BG);
        int flags = View.SYSTEM_UI_FLAG_LAYOUT_STABLE;
        if (!isNight) flags |= View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR | View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
        getWindow().getDecorView().setSystemUiVisibility(flags);

        loadModelItems();

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackground(new GlassDrawable.AmbientBackgroundDrawable(isNight));

        pageContainer = new FrameLayout(this);
        root.addView(pageContainer, new LinearLayout.LayoutParams(-1, 0, 1f));

        // 悬浮通透玻璃底栏 + 官方无色玻璃透镜（Q 弹拖尾保留）
        FrameLayout tabFrame = new FrameLayout(this);
        tabFrame.setBackground(new GlassWidgets.GlassTrackBgDrawable(isNight));
        tabFrame.setElevation(dp(4));
        LinearLayout.LayoutParams tbLp = new LinearLayout.LayoutParams(-1, dp(68));
        tbLp.setMargins(dp(12), dp(4), dp(12), dp(12));
        tabFrame.setLayoutParams(tbLp);
        tabBarFrame = tabFrame;

        tabPill = new View(this);
        tabPill.setBackground(new GlassWidgets.GlassLensDrawable(isNight));
        FrameLayout.LayoutParams pillLp = new FrameLayout.LayoutParams(0, dp(54));
        pillLp.leftMargin = dp(6);
        pillLp.topMargin = dp(6);
        tabPill.setLayoutParams(pillLp);
        tabFrame.addView(tabPill);

        LinearLayout tabBar = new LinearLayout(this);
        tabBar.setOrientation(LinearLayout.HORIZONTAL);
        tabBar.setGravity(Gravity.CENTER_VERTICAL);
        tabBar.setPadding(dp(6), dp(6), dp(6), dp(6));
        tabRow = tabBar;
        tabFrame.addView(tabBar, new FrameLayout.LayoutParams(-1, -1));
        String[] tabs = {"超分辨率", "补帧", "图片超分", "补帧超分"};
        for (int i = 0; i < TAB_COUNT; i++) {
            TextView tv = tv(tabs[i], 10, SUB, i == currentTab);
            tv.setGravity(Gravity.CENTER);
            tv.setBackgroundColor(Color.TRANSPARENT);
            tv.setCompoundDrawablePadding(dp(2));
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, -1, 1f);
            tv.setLayoutParams(lp);
            tabViews[i] = tv;
            tabBar.addView(tv);
            styleTabItem(i, i == currentTab);
        }
        tabFrame.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> {
            int pillW = tabBar.getWidth() - dp(12);
            int single = pillW / TAB_COUNT;
            if (single <= 0) return;
            FrameLayout.LayoutParams plp = (FrameLayout.LayoutParams) tabPill.getLayoutParams();
            if (plp.width != single) {
                plp.width = single;
                tabPill.setLayoutParams(plp);
            }
            if (!pillPlaced) {
                tabPill.post(() -> { if (!pillPlaced) pillPlaceImmediate(dp(6) + single * (currentTab + 0.5f)); });
            } else {
                applyPillBounds();
            }
        });
        setupBottomNavGlassDrag(tabFrame);
        root.addView(tabFrame);

        pages[0] = buildSRPage();
        pages[1] = buildInterpPage();
        pages[2] = buildImagePage();
        pages[3] = buildComboPage();
        pages[4] = buildSettingsPage();
        for (View p : pages) { pageContainer.addView(p, new FrameLayout.LayoutParams(-1, -1)); GlassWidgets.wrapAllChipRows(p, isNight); applyGlassSeeks(p); }

        setContentView(root);

        // 恢复上次选择的素材与设置
        restoreSavedState();
        styleMainBtn(srStartBtn, srVideoUri != null || srDirectFile != null, false);
        styleMainBtn(intStartBtn, intVideoUri != null || intDirectFile != null, false);
        styleMainBtn(comboStartBtn, comboVideoUri != null || comboDirectFile != null, false);
        styleMainBtn(imgStartBtn, imgUri != null && imgOrigP != null, false);

        int startTab = getIntent() != null ? getIntent().getIntExtra("tab", 0) : 0;
        switchTab(startTab);
        handleIntentExtras(getIntent());
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handleIntentExtras(intent);
    }

    // ==================== 通用 UI 小部件 ====================

    private int dp(int v) { return (int) (v * getResources().getDisplayMetrics().density + 0.5f); }

    private GradientDrawable bg(int color, float radiusDp, int strokeColor) {
        GradientDrawable gd = new GradientDrawable();
        gd.setColor(color);
        gd.setCornerRadius(dp((int) radiusDp));
        if (strokeColor != 0) gd.setStroke(Math.max(1, dp(1)), strokeColor);
        return gd;
    }

    private GradientDrawable chipBg(boolean selected) {
        return bg(selected ? PRIMARY_BG : (isNight ? 0x20FFFFFF : 0x44FFFFFF), 20, selected ? 0 : BORDER);
    }

    private int glassMode() { return prefs != null ? prefs.getInt("glass_mode", 0) : 0; }

    private android.graphics.drawable.Drawable chipDrawable(boolean selected) {
        int mode = glassMode();
        if (mode == 2) return chipBg(selected);
        if (selected) return new GlassDrawable(isNight, false, true, 0, 20f);
        return new GlassDrawable(isNight, false, false, mode, 20f);
    }

    private TextView tv(String text, float sp, int color, boolean bold) {
        TextView t = new TextView(this);
        t.setText(text);
        t.setTextSize(sp);
        t.setTextColor(color);
        if (bold) t.setTypeface(Typeface.DEFAULT_BOLD);
        return t;
    }

    private LinearLayout cleanCard() {
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(dp(14), dp(13), dp(14), dp(13));
        int mode = glassMode();
        card.setBackground(mode == 2 ? bg(isNight ? 0xFF000000 : 0xFFFFFFFF, 22, isNight ? 0x2EFFFFFF : 0x1A000000) : new GlassDrawable(isNight, true, false, mode, 22f));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2);
        lp.setMargins(dp(14), 0, dp(14), dp(11));
        card.setLayoutParams(lp);
        return card;
    }

    private LinearLayout rowWithLabel(String label, View content) {
        LinearLayout r = new LinearLayout(this);
        r.setOrientation(LinearLayout.HORIZONTAL);
        r.setGravity(Gravity.CENTER_VERTICAL);
        TextView l = tv(label, 12, SUB, false);
        l.setLayoutParams(new LinearLayout.LayoutParams(dp(40), -2));
        r.addView(l);
        LinearLayout.LayoutParams clp = new LinearLayout.LayoutParams(0, -2, 1f);
        r.addView(content, clp);
        LinearLayout.LayoutParams rlp = (LinearLayout.LayoutParams) r.getLayoutParams();
        return r;
    }

    private void addParamRow(LinearLayout card, String label, View content) {
        View wrapped = content;
        if (GlassWidgets.isChipRow(content)) {
            wrapped = new GlassWidgets.GlassSegBar(this, (LinearLayout) content, isNight);
        }
        LinearLayout r = rowWithLabel(label, wrapped);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2);
        if (card.getChildCount() > 0) lp.setMargins(0, dp(8), 0, 0);
        r.setLayoutParams(lp);
        card.addView(r);
    }

    private TextView cleanChip(String label, boolean sel, View.OnClickListener l) {
        TextView t = tv(label, 12, TEXT, sel);
        t.setGravity(Gravity.CENTER);
        t.setPadding(dp(2), 0, dp(2), 0);
        t.setBackground(chipDrawable(sel));
        GlassWidgets.markChip(t, sel);
        t.setLayoutParams(new LinearLayout.LayoutParams(0, dp(34), 1f));
        t.setOnClickListener(l);
        attachPressAnim(t, false);
        return t;
    }

    private void styleChip(TextView t, boolean sel) {
        GlassWidgets.setSel(t, sel);
        if (t.getParent() != null && t.getParent().getParent() instanceof GlassWidgets.GlassSegBar) {
            GlassWidgets.styleChipInGlass(t, sel, isNight);
            ((GlassWidgets.GlassSegBar) t.getParent().getParent()).notifyChipState();
            return;
        }
        Object prev = t.getTag();
        boolean changed = (prev instanceof Boolean) && ((Boolean) prev) != sel;
        t.setTag(sel);
        t.setBackground(chipDrawable(sel));
        t.setTextColor(TEXT);
        t.setTypeface(sel ? Typeface.DEFAULT_BOLD : Typeface.DEFAULT);
        t.animate().cancel();
        if (sel && changed) {
            t.setScaleX(1f); t.setScaleY(1f);
        } else {
            t.setScaleX(1f); t.setScaleY(1f);
        }
    }

    private void attachPressAnim(View v) { attachPressAnim(v, true); }

    private static final android.view.animation.Interpolator PRESS_IN = new android.view.animation.PathInterpolator(0.2f, 0f, 0.2f, 1f);
    private static final android.view.animation.Interpolator PRESS_OUT = new android.view.animation.PathInterpolator(0.2f, 0.9f, 0.25f, 1f);

    private void attachPressAnim(View v, boolean withScale) {
        v.setOnTouchListener((view, event) -> {
            int action = event.getActionMasked();
            if (action == android.view.MotionEvent.ACTION_DOWN) {
                float baseAlpha = view.getAlpha();
                view.setTag(0x7f0f1001, baseAlpha);
                view.animate().cancel();
                if (withScale) {
                    view.animate().scaleX(0.965f).scaleY(0.965f).alpha(0.88f).setDuration(110)
                            .setInterpolator(PRESS_IN).start();
                } else {
                    view.animate().alpha(Math.min(baseAlpha, baseAlpha * 0.56f)).setDuration(90)
                            .setInterpolator(PRESS_IN).start();
                }
            } else if (action == android.view.MotionEvent.ACTION_UP || action == android.view.MotionEvent.ACTION_CANCEL) {
                Object tagA = view.getTag(0x7f0f1001);
                float targetAlpha = (tagA instanceof Float) ? ((Float) tagA).floatValue() : 1f;
                if (!withScale) targetAlpha = 1f;
                view.animate().cancel();
                if (withScale) {
                    view.animate().scaleX(1f).scaleY(1f).alpha(targetAlpha).setDuration(260)
                            .setInterpolator(PRESS_OUT).start();
                } else {
                    // 分段/底栏内选项松手恢复选中/未选中应有透明度，由刷新样式接管最终值
                    view.animate().alpha(targetAlpha).setDuration(180).setInterpolator(PRESS_OUT).start();
                }
            }
            return false; // 不拦截点击事件
        });
    }

    private float baseAlphaOf(View v) {
        Object t = v.getTag(0x7f0f1002);
        return (t instanceof Float) ? ((Float) t).floatValue() : 1f;
    }

    private void styleMainBtn(Button b, boolean enabled, boolean runningState) {
        b.setElevation(0);
        if (runningState) {
            b.setTextColor(0xFFFF3B30);
            b.setBackground(bg(isNight ? 0xFF1A1A1E : 0xFFF2F2F7, 24, isNight ? 0x2EFFFFFF : 0x14000000));
        } else if (enabled) {
            b.setTextColor(isNight ? 0xFF111111 : Color.WHITE);
            GradientDrawable g = new GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,
                    isNight ? new int[]{0xFFFFFFFF, 0xFFEDEDF0} : new int[]{0xFF262628, 0xFF111113});
            g.setCornerRadius(dp(24));
            g.setStroke(dp(1), isNight ? 0x4DFFFFFF : 0x26000000);
            b.setBackground(g);
        } else {
            b.setTextColor(SUB);
            b.setBackground(bg(isNight ? 0xFF16161A : 0xFFF2F2F7, 24, isNight ? 0x1FFFFFFF : 0x0D000000));
        }
        b.invalidate();
    }

    private Button mainBtn(String label) {
        Button b = new Button(this);
        b.setText(label);
        b.setTextSize(14);
        b.setAllCaps(false);
        b.setTypeface(Typeface.DEFAULT_BOLD);
        b.setPadding(0, 0, 0, 0);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, dp(50));
        lp.setMargins(dp(14), dp(4), dp(14), dp(12));
        b.setLayoutParams(lp);
        styleMainBtn(b, true, false);
        attachPressAnim(b);
        return b;
    }

    private void headerRow(LinearLayout root, String rightText) {
        LinearLayout h = new LinearLayout(this);
        h.setOrientation(LinearLayout.HORIZONTAL);
        h.setGravity(Gravity.CENTER_VERTICAL);
        TextView t = tv(prefs.getBoolean("pro_unlocked", false) ? "ZHYRsPro" : "ZHYRS", 28, TEXT, true);
        t.setTypeface(Typeface.create("sans-serif-rounded", Typeface.BOLD));
        brandTvs.add(t);
        h.addView(t);
        View spacer = new View(this);
        h.addView(spacer, new LinearLayout.LayoutParams(0, 1, 1f));
        if ("设置".equals(rightText)) {
            TextView back = tv("‹ 返回", 12, TEXT, true);
            back.setGravity(Gravity.CENTER_VERTICAL);
            back.setPadding(dp(12), dp(5), dp(12), dp(5));
            back.setBackground(chipDrawable(false));
            back.setOnClickListener(v -> switchTab(lastMainTab, true));
            h.addView(back);
        } else {
            TextView sb = tv("设置", 12, TEXT, true);
            sb.setGravity(Gravity.CENTER_VERTICAL);
            sb.setCompoundDrawables(tabIcon(4, TEXT), null, null, null);
            sb.setCompoundDrawablePadding(dp(4));
            sb.setPadding(dp(10), dp(4), dp(10), dp(4));
            sb.setBackground(chipDrawable(false));
            sb.setOnClickListener(v -> switchTab(4, true));
            h.addView(sb);
        }
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2);
        lp.setMargins(dp(14), dp(6), dp(14), dp(12));
        h.setLayoutParams(lp);
        root.addView(h);
    }

    private TextView cardLabel(String s) {
        TextView t = tv(s, 12, SUB, false);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2);
        lp.setMargins(0, 0, 0, dp(6));
        t.setLayoutParams(lp);
        return t;
    }

    @Override public void onBackPressed() {
        if (currentTab == 4) { switchTab(lastMainTab, true); return; }
        super.onBackPressed();
    }

    private void switchTab(int idx) { switchTab(idx, true); }

    private void switchTab(int idx, boolean animatePill) {
        int prev = currentTab;
        currentTab = Math.max(0, Math.min(PAGE_COUNT - 1, idx));
        if (currentTab < TAB_COUNT) lastMainTab = currentTab;
        if (prev == 1 && currentTab != 1 && intVideoView != null && intVideoView.isPlaying()) intVideoView.pause();
        final int dir = currentTab >= prev ? 1 : -1;
        for (int i = 0; i < PAGE_COUNT; i++) {
            final int pageIdx = i;
            final View pg = pages[i];
            boolean show = i == currentTab;
            if (i < TAB_COUNT) styleTabItem(i, show);
            pg.animate().cancel();
            pg.setScaleX(1f);
            pg.setScaleY(1f);
            pg.setTranslationY(0f);
            if (!show) {
                if (pg.getVisibility() == View.VISIBLE && i != prev) {
                    pg.setVisibility(View.GONE);
                } else if (pg.getVisibility() == View.VISIBLE) {
                    pg.animate().alpha(0f).translationX(-dir * dp(14)).setDuration(170)
                            .setInterpolator(new android.view.animation.DecelerateInterpolator(1.5f))
                            .withEndAction(() -> {
                                if (pageIdx != currentTab) {
                                    pg.setVisibility(View.GONE);
                                    pg.setAlpha(1f);
                                    pg.setTranslationX(0f);
                                }
                            }).start();
                } else {
                    pg.setAlpha(1f);
                    pg.setTranslationX(0f);
                }
            } else if (i != prev && pageContainer.getWindowToken() != null) {
                pg.bringToFront();
                pg.setAlpha(0f);
                pg.setTranslationX(dir * dp(18));
                pg.setVisibility(View.VISIBLE);
                pg.animate().alpha(1f).translationX(0f).setDuration(280)
                        .setInterpolator(new android.view.animation.PathInterpolator(0.16f, 1f, 0.3f, 1f)).start();
            } else {
                pg.setAlpha(1f);
                pg.setTranslationX(0f);
                pg.setVisibility(View.VISIBLE);
            }
        }
        if (tabBarFrame != null) tabBarFrame.bringToFront();
        if (tabPill != null) {
            tabPill.animate().cancel();
            tabPill.animate().alpha(currentTab == 4 ? 0f : 1f).setDuration(160).start();
        }
        if (tabRow != null && tabPill != null && animatePill && currentTab < TAB_COUNT) {
            int single = (tabRow.getWidth() - dp(12)) / TAB_COUNT;
            if (single > 0) {
                pillMoveTarget(dp(6) + single * (currentTab + 0.5f));
            }
        }
        if (currentTab == 4) refreshSettingsMaterialPreview();
    }

    private android.graphics.drawable.Drawable tabIcon(int kind, int color) {
        int S = 96;
        android.graphics.Bitmap bmp = android.graphics.Bitmap.createBitmap(S, S, android.graphics.Bitmap.Config.ARGB_8888);
        android.graphics.Canvas c = new android.graphics.Canvas(bmp);
        android.graphics.Paint p = new android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG);
        p.setColor(color);
        p.setStyle(android.graphics.Paint.Style.STROKE);
        p.setStrokeWidth(7f);
        p.setStrokeCap(android.graphics.Paint.Cap.ROUND);
        p.setStrokeJoin(android.graphics.Paint.Join.ROUND);
        if (kind == 0) {
            android.graphics.Path path = new android.graphics.Path();
            path.moveTo(42, 14); path.quadTo(42, 42, 70, 42); path.quadTo(42, 42, 42, 70);
            path.quadTo(42, 42, 14, 42); path.quadTo(42, 42, 42, 14);
            p.setStyle(android.graphics.Paint.Style.FILL); c.drawPath(path, p);
            p.setStyle(android.graphics.Paint.Style.STROKE); p.setStrokeWidth(5.5f);
            c.drawLine(77, 15, 77, 29, p); c.drawLine(70, 22, 84, 22, p);
        } else if (kind == 1) {
            android.graphics.Path path = new android.graphics.Path();
            path.moveTo(16, 24); path.lineTo(16, 72); path.moveTo(14, 24); path.lineTo(42, 24);
            c.drawPath(path, p);
            p.setStyle(android.graphics.Paint.Style.FILL);
            android.graphics.Path tri = new android.graphics.Path();
            tri.moveTo(48, 23); tri.lineTo(83, 48); tri.lineTo(48, 73); tri.close();
            c.drawPath(tri, p);
        } else if (kind == 2) {
            c.drawRoundRect(new android.graphics.RectF(14, 20, 82, 76), 9, 9, p);
            c.drawCircle(33, 36, 5, p);
            android.graphics.Path m = new android.graphics.Path();
            m.moveTo(20, 67); m.lineTo(38, 50); m.lineTo(52, 61); m.lineTo(63, 51); m.lineTo(77, 66);
            c.drawPath(m, p);
        } else if (kind == 3) {
            // 补帧超分：圆角播放框 + 内部四角星（表示超分增强后的高帧率播放）
            c.drawRoundRect(new android.graphics.RectF(12, 18, 84, 78), 16, 16, p);
            android.graphics.Path sp = new android.graphics.Path();
            sp.moveTo(45, 30); sp.quadTo(45, 46, 61, 46); sp.quadTo(45, 46, 45, 62);
            sp.quadTo(45, 46, 29, 46); sp.quadTo(45, 46, 45, 30);
            p.setStyle(android.graphics.Paint.Style.FILL); c.drawPath(sp, p);
            p.setStyle(android.graphics.Paint.Style.STROKE);
            android.graphics.Path tr = new android.graphics.Path();
            tr.moveTo(62, 54); tr.lineTo(74, 62); tr.lineTo(62, 70); tr.close();
            c.drawPath(tr, p);
        } else {
            c.drawCircle(48, 48, 15, p);
            for (int k = 0; k < 8; k++) {
                double a = k * Math.PI / 4;
                c.drawLine(48 + (float) (Math.cos(a) * 21), 48 + (float) (Math.sin(a) * 21),
                           48 + (float) (Math.cos(a) * 29), 48 + (float) (Math.sin(a) * 29), p);
            }
        }
        android.graphics.drawable.BitmapDrawable d = new android.graphics.drawable.BitmapDrawable(getResources(), bmp);
        d.setBounds(0, 0, dp(20), dp(20));
        return d;
    }

    private void styleTabItem(int i, boolean show) {
        if (tabViews[i] == null) return;
        TextView t = tabViews[i];
        t.setBackgroundColor(Color.TRANSPARENT);
        if (t.getWidth() > 0) {
            android.animation.ValueAnimator cv = android.animation.ValueAnimator.ofObject(
                    new android.animation.ArgbEvaluator(), t.getCurrentTextColor(), show ? TEXT : SUB);
            cv.setDuration(200);
            cv.setInterpolator(PRESS_OUT);
            cv.addUpdateListener(a -> t.setTextColor((Integer) a.getAnimatedValue()));
            cv.start();
        } else {
            t.setTextColor(show ? TEXT : SUB);
        }
        t.setTypeface(show ? Typeface.DEFAULT_BOLD : Typeface.DEFAULT);
        t.setCompoundDrawables(null, tabIcon(i, show ? TEXT : SUB), null, null);
    }

    private String fmtMult(double v) {
        String s = String.format(Locale.US, "%.2f", v);
        while (s.contains(".") && s.endsWith("0")) s = s.substring(0, s.length() - 1);
        if (s.endsWith(".")) s = s.substring(0, s.length() - 1);
        return s + "×";
    }

    // ==================== 模型列表与下拉弹窗 ====================

    private void loadModelItems() {
        modelItems.clear();
        for (String[] m : BUILTIN_MODELS) modelItems.add(new String[]{m[0], m[1], m[2], m[3]});
        for (CustomModelStore.Record r : CustomModelStore.list(this)) {
            modelItems.add(new String[]{"custom:" + r.id, String.valueOf(r.scale), r.title, r.scale + "× 自定义模型"});
        }
        if (modelItems.isEmpty()) modelItems.add(new String[]{BUILTIN_MODELS[0][0], "4", "通用高清（推荐）", ""});
    }

    private void showModelSelectDialog(boolean forImage) {
        loadModelItems();
        final List<String> titles = new ArrayList<>();
        for (String[] m : modelItems) titles.add(m[2]);
        android.widget.SimpleAdapter adp = buildPlainModelAdapter(modelItems, currentModelId(forImage));
        new AlertDialog.Builder(MainActivity.this).setTitle(forImage ? "选择图片超分模型（按用途挑）" : "选择模型（按用途挑就行）").setAdapter(adp, (d, which) -> {
            if (which < modelItems.size()) {
                String[] m = modelItems.get(which);
                if (forImage) {
                    imgModelId = m[0]; imgModelScale = Integer.parseInt(m[1]);
                    prefs.edit().putString("img_model_base", m[0]).apply();
                    imgModelTv.setText(m[2]);
                } else {
                    modelIndex = which; modelScale = Integer.parseInt(m[1]);
                    srModelTv.setText(m[2]);
                    prefs.edit().putString("last_model_base", m[0]).apply();
                    updateSrEstText();
                }
            } else {
                openModelZipPicker();
            }
        }).show();
    }

    private String currentModelId(boolean forImage) {
        if (forImage) return imgModelId;
        return (modelIndex >= 0 && modelIndex < modelItems.size()) ? modelItems.get(modelIndex)[0] : BUILTIN_MODELS[0][0];
    }

    private String plainModelTitleForBase(String base, String fallback) {
        loadModelItems();
        for (String[] m : modelItems) if (m[0].equals(base)) return m[2];
        return fallback;
    }

    private android.widget.SimpleAdapter buildPlainModelAdapter(List<String[]> items, String selectedId) {
        List<java.util.Map<String, String>> rows = new ArrayList<>();
        for (String[] m : items) {
            java.util.Map<String, String> mp = new java.util.HashMap<>();
            mp.put("t", m[2] + (m[0].equals(selectedId) ? "   ✓ 当前" : ""));
            mp.put("d", m[3] != null && !m[3].isEmpty() ? m[3] : ("放大 " + m[1] + " 倍 · 自定义导入"));
            rows.add(mp);
        }
        java.util.Map<String, String> imp = new java.util.HashMap<>();
        imp.put("t", "＋ 导入外部模型");
        imp.put("d", "从手机文件夹导入 .zip 模型包");
        rows.add(imp);
        return new android.widget.SimpleAdapter(this, rows, android.R.layout.simple_list_item_2,
                new String[]{"t", "d"}, new int[]{android.R.id.text1, android.R.id.text2});
    }

    private void openModelZipPicker() {
        Intent i = new Intent(Intent.ACTION_GET_CONTENT);
        i.addCategory(Intent.CATEGORY_OPENABLE);
        i.setType("*/*");
        try { startActivityForResult(i, REQ_MODEL_ZIP); } catch (Exception e) { toast("未找到文件选择器"); }
    }

    private void showModelManageDialog() {
        List<CustomModelStore.Record> customs = CustomModelStore.list(this);
        List<String> items = new ArrayList<>();
        items.add("＋ 导入外部模型 (.zip)");
        for (CustomModelStore.Record r : customs) items.add("删除：「" + r.title + "」");
        new AlertDialog.Builder(MainActivity.this).setTitle("模型库管理").setItems(items.toArray(new String[0]), (d, w) -> {
            if (w == 0) openModelZipPicker();
            else {
                final String delId = customs.get(w - 1).id;
                new AlertDialog.Builder(MainActivity.this).setTitle("删除该自定义模型？").setPositiveButton("删除", (dd, ww) -> {
                    CustomModelStore.delete(this, delId);
                    loadModelItems();
                    modelIndex = 0; modelScale = Integer.parseInt(modelItems.get(0)[1]);
                    srModelTv.setText(modelItems.get(0)[2]);
                    imgModelId = modelItems.get(0)[0];
                    toast("已删除自定义模型");
                }).setNegativeButton("取消", null).show();
            }
        }).show();
    }

    // ==================== 第 0 页：超分辨率 ====================

    private View buildSRPage() {
        ScrollView sv = new ScrollView(this);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(0, 0, 0, dp(20));
        sv.addView(root);
        headerRow(root, "超分辨率");

        // 素材卡
        LinearLayout sc = cleanCard();
        LinearLayout infoRow = new LinearLayout(this);
        infoRow.setOrientation(LinearLayout.HORIZONTAL);
        infoRow.setGravity(Gravity.CENTER_VERTICAL);
        srThumbIv = new ImageView(this);
        srThumbIv.setScaleType(ImageView.ScaleType.CENTER_CROP);
        srThumbIv.setClipToOutline(true);
        srThumbIv.setBackground(bg(CHIP_BG, 10, 0));
        LinearLayout.LayoutParams tlp = new LinearLayout.LayoutParams(dp(64), dp(48));
        tlp.setMargins(0, 0, dp(10), 0);
        srThumbIv.setLayoutParams(tlp);
        srThumbIv.setVisibility(View.GONE);
        srThumbIv.setOnClickListener(v -> previewCurrentMaterial());
        infoRow.addView(srThumbIv);

        LinearLayout texts = new LinearLayout(this);
        texts.setOrientation(LinearLayout.VERTICAL);
        srNameTv = tv("未选择视频", 14, TEXT, true);
        srDetailTv = tv("从相册或文件添加视频素材", 12, SUB, false);
        texts.addView(srNameTv); texts.addView(srDetailTv);
        LinearLayout.LayoutParams tlp2 = new LinearLayout.LayoutParams(0, -2, 1f);
        infoRow.addView(texts, tlp2);
        sc.addView(infoRow);

        LinearLayout btnRow = new LinearLayout(this);
        btnRow.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams brlp = new LinearLayout.LayoutParams(-1, -2);
        brlp.setMargins(0, dp(8), 0, 0);
        btnRow.setLayoutParams(brlp);
        Button bAlb = smallActionBtn("相册", v -> pickVideo(false, REQ_SR_ALBUM));
        Button bFile = smallActionBtn("文件", v -> pickVideo(true, REQ_SR_FILE));
        LinearLayout.LayoutParams half = new LinearLayout.LayoutParams(0, -2, 1f);
        half.setMargins(0, 0, dp(4), 0);
        btnRow.addView(bAlb, half);
        btnRow.addView(bFile, new LinearLayout.LayoutParams(0, -2, 1f));
        sc.addView(btnRow);
        root.addView(sc);

        srResumeTv = tv("", 11, SUB, false);
        if (VideoProcessor.hadUncleanRun(this)) {
            srResumeTv.setText("上次未跑完：素材已恢复并自动开启稳定CPU，可直接点开始超分继续");
        } else {
            srResumeTv.setVisibility(View.GONE);
        }
        LinearLayout.LayoutParams rlp = new LinearLayout.LayoutParams(-1, -2);
        rlp.setMargins(dp(18), 0, dp(16), dp(8));
        srResumeTv.setLayoutParams(rlp);
        root.addView(srResumeTv);

        // 参数卡（四行）
        LinearLayout pc = cleanCard();
        LinearLayout resBox = new LinearLayout(this);
        resBox.setOrientation(LinearLayout.VERTICAL);
        LinearLayout seekLine = new LinearLayout(this);
        seekLine.setOrientation(LinearLayout.HORIZONTAL);
        seekLine.setGravity(Gravity.CENTER_VERTICAL);
        TextView rl = tv("分辨率", 12, SUB, false);
        rl.setLayoutParams(new LinearLayout.LayoutParams(dp(40), -2));
        seekLine.addView(rl);
        srResSeek = new android.widget.SeekBar(this);
        srResSeek.setMax(180); // 360P ~ 2160P，步进 10P
        seekLine.addView(srResSeek, new LinearLayout.LayoutParams(0, -2, 1f));
        srResValTv = tv("1080P", 12, TEXT, true);
        srResValTv.setGravity(Gravity.RIGHT | Gravity.CENTER_VERTICAL);
        seekLine.addView(srResValTv, new LinearLayout.LayoutParams(dp(68), -2));
        resBox.addView(seekLine);
        srResRow = buildChipRow(SR_KIND_RES);
        LinearLayout.LayoutParams rrLp = new LinearLayout.LayoutParams(-1, -2);
        rrLp.setMargins(0, dp(6), 0, 0);
        resBox.addView(srResRow, rrLp);
        pc.addView(resBox);
        srResSeek.setOnSeekBarChangeListener(new android.widget.SeekBar.OnSeekBarChangeListener() {
            @Override public void onProgressChanged(android.widget.SeekBar bar, int progress, boolean fromUser) {
                if (!seekFromCode && fromUser) applySliderShortEdge(360 + progress * 10);
            }
            @Override public void onStartTrackingTouch(android.widget.SeekBar bar) {}
            @Override public void onStopTrackingTouch(android.widget.SeekBar bar) {}
        });
        syncResSeekBar();
        LinearLayout mRow = new LinearLayout(this);
        mRow.setOrientation(LinearLayout.HORIZONTAL);
        mRow.setGravity(Gravity.CENTER_VERTICAL);
        srModelTv = tv(modelItems.get(0)[2], 12, TEXT, true);
        srModelTv.setGravity(Gravity.CENTER_VERTICAL);
        srModelTv.setPadding(dp(10), 0, dp(10), 0);
        srModelTv.setBackground(chipDrawable(false));
        srModelTv.setOnClickListener(v -> { if (!running) showModelSelectDialog(false); });
        mRow.addView(srModelTv, new LinearLayout.LayoutParams(0, dp(34), 1f));
        TextView manageTv = tv("管理", 12, SUB, false);
        manageTv.setGravity(Gravity.CENTER);
        manageTv.setLayoutParams(new LinearLayout.LayoutParams(dp(46), dp(34)));
        manageTv.setOnClickListener(v -> { if (!running) showModelManageDialog(); });
        mRow.addView(manageTv);
        addParamRow(pc, "模型", mRow);
        srScaleRow = buildChipRow(SR_KIND_SCALE);
        addParamRow(pc, "倍率", srScaleRow);
        srDurRow = buildChipRow(SR_KIND_DUR);
        addParamRow(pc, "范围", srDurRow);
        srSharpRow = buildChipRow(SR_KIND_SHARP);
        addParamRow(pc, "锐度", srSharpRow);
        root.addView(pc);

        srStartBtn = mainBtn("开始超分");
        styleMainBtn(srStartBtn, false, false);
        srStartBtn.setOnClickListener(v -> {
            if (running) { VideoProcessor.cancel(); return; }
            startSRTask();
        });
        root.addView(srStartBtn);

        // 结果与拉杆对比卡
        LinearLayout rc = cleanCard();
        LinearLayout stRow = new LinearLayout(this);
        stRow.setOrientation(LinearLayout.HORIZONTAL);
        stRow.setGravity(Gravity.CENTER_VERTICAL);
        srStageTv = tv("待开始", 14, TEXT, true);
        srPctTv = tv("0%", 14, TEXT, true);
        srStageTv.setLayoutParams(new LinearLayout.LayoutParams(0, -2, 1f));
        stRow.addView(srStageTv); stRow.addView(srPctTv);
        rc.addView(stRow);

        srProgress = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        srProgress.setMax(1000);
        LinearLayout.LayoutParams pLp = new LinearLayout.LayoutParams(-1, dp(4));
        pLp.setMargins(0, dp(6), 0, dp(6));
        rc.addView(srProgress, pLp);

        srStatsTv = tv("尚未开始处理", 11, SUB, false);
        rc.addView(srStatsTv);

        LinearLayout modeRow = new LinearLayout(this);
        modeRow.setOrientation(LinearLayout.HORIZONTAL);
        modeRow.setGravity(Gravity.CENTER_VERTICAL);
        LinearLayout.LayoutParams mrLp = new LinearLayout.LayoutParams(-1, -2);
        mrLp.setMargins(0, dp(6), 0, dp(6));
        modeRow.setLayoutParams(mrLp);
        srTabMode0 = tv("滑块对比", 12, TEXT, true);
        srTabMode0.setPadding(0, dp(4), dp(14), dp(4));
        srTabMode0.setOnClickListener(v -> setPreviewMode(0));
        attachPressAnim(srTabMode0);
        srTabMode1 = tv("1:1 细节", 12, SUB, false);
        srTabMode1.setPadding(0, dp(4), dp(12), dp(4));
        srTabMode1.setOnClickListener(v -> setPreviewMode(1));
        attachPressAnim(srTabMode1);
        srTabMode2 = tv("视频预览", 12, SUB, true);
        srTabMode2.setPadding(0, dp(4), dp(8), dp(4));
        srTabMode2.setOnClickListener(v -> setPreviewMode(2));
        attachPressAnim(srTabMode2);
        modeRow.addView(srTabMode0); modeRow.addView(srTabMode1); modeRow.addView(srTabMode2);
        srEstTv = tv("", 11, SUB, false);
        srEstTv.setLayoutParams(new LinearLayout.LayoutParams(0, -2, 1f));
        srEstTv.setGravity(Gravity.RIGHT);
        modeRow.addView(srEstTv);
        rc.addView(modeRow);

        android.widget.FrameLayout pvFrame = new android.widget.FrameLayout(this);
        srCompare = new CompareView(this);
        srCompare.setBackground(bg(Color.BLACK, 14, 0));
        srCompare.setClipToOutline(true);
        pvFrame.addView(srCompare, new android.widget.FrameLayout.LayoutParams(-1, -1));
        srVideoView = new android.widget.VideoView(this);
        srVideoView.setBackgroundColor(Color.BLACK);
        android.widget.MediaController mc = new android.widget.MediaController(this);
        srVideoView.setMediaController(mc);
        mc.setAnchorView(srVideoView);
        srVideoView.setVisibility(View.GONE);
        android.widget.FrameLayout.LayoutParams vvLp = new android.widget.FrameLayout.LayoutParams(-1, -1, Gravity.CENTER);
        pvFrame.addView(srVideoView, vvLp);
        rc.addView(pvFrame, new LinearLayout.LayoutParams(-1, dp(198)));
        srCompareBar = buildCompareBar(srCompare);
        LinearLayout.LayoutParams scbLp = new LinearLayout.LayoutParams(-1, -2);
        scbLp.setMargins(0, dp(6), 0, 0);
        srCompareBar.setLayoutParams(scbLp);
        rc.addView(srCompareBar);

        srDoneRow = new LinearLayout(this);
        srDoneRow.setOrientation(LinearLayout.HORIZONTAL);
        srDoneRow.setVisibility(View.GONE);
        LinearLayout.LayoutParams drLp = new LinearLayout.LayoutParams(-1, -2);
        drLp.setMargins(0, dp(8), 0, 0);
        srDoneRow.setLayoutParams(drLp);
        srPlayBtn = tv("播放", 12, TEXT, true);
        srShareBtn = tv("分享", 12, TEXT, true);
        styleChip(srPlayBtn, false); styleChip(srShareBtn, false);
        srPlayBtn.setLayoutParams(new LinearLayout.LayoutParams(0, dp(36), 1f));
        LinearLayout.LayoutParams shLp = new LinearLayout.LayoutParams(0, dp(36), 1f);
        shLp.setMargins(dp(8), 0, 0, 0);
        srShareBtn.setLayoutParams(shLp);
        srPlayBtn.setGravity(Gravity.CENTER); srShareBtn.setGravity(Gravity.CENTER);
        srPlayBtn.setOnClickListener(v -> openOutput(srOutputUri, "video/mp4"));
        srShareBtn.setOnClickListener(v -> shareOutput(srOutputUri, "video/mp4"));
        srDoneRow.addView(srPlayBtn); srDoneRow.addView(srShareBtn);
        rc.addView(srDoneRow);

        srLogToggle = tv("运行日志 ▾", 11, SUB, false);
        srLogToggle.setPadding(0, dp(8), 0, 0);
        srLogToggle.setOnClickListener(v -> {
            srLogBox.setVisibility(srLogBox.getVisibility() == View.VISIBLE ? View.GONE : View.VISIBLE);
        });
        rc.addView(srLogToggle);
        srLogBox = new LinearLayout(this);
        srLogBox.setVisibility(View.GONE);
        srLogTv = tv("", 10, SUB, false);
        srLogTv.setTypeface(Typeface.MONOSPACE);
        srLogBox.addView(srLogTv);
        rc.addView(srLogBox);

        root.addView(rc, 2);
        updateSrEstText();
        return sv;
    }

    private static final int SR_KIND_RES = 1, SR_KIND_SCALE = 2, SR_KIND_DUR = 3, SR_KIND_SHARP = 4;

    private LinearLayout buildChipRow(final int kind) {
        LinearLayout r = new LinearLayout(this);
        r.setOrientation(LinearLayout.HORIZONTAL);
        String[] labels = kind == SR_KIND_RES ? RES_LABELS : (kind == SR_KIND_SCALE ? SCALE_LABELS : (kind == SR_KIND_DUR ? SR_DUR_LABELS : SHARP_NAMES));
        for (int i = 0; i < labels.length; i++) {
            final int idx = i;
            View.OnClickListener l = v -> {
                if (kind == SR_KIND_RES) {
                    srResIdx = idx; srScaleChoice = "auto";
                    srShortEdge = RES_SHORT_EDGES[idx];
                    if (srShortEdge > 0) srLastSeekSE = srShortEdge;
                    syncResSeekBar();
                }
                else if (kind == SR_KIND_SCALE) { srScaleChoice = SCALE_KEYS[idx]; }
                else if (kind == SR_KIND_DUR) { srDurIdx = idx; testOverrideDur = -1; prefs.edit().putInt("last_dur_idx", srDurIdx).apply(); }
                else { srSharpIdx = idx; prefs.edit().putInt("sr_sharp_idx", srSharpIdx).apply(); }
                refreshSrChips(); updateSrEstText();
            };
            TextView chip = cleanChip(labels[i], false, l);
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(5), 0, 0, 0);
            r.addView(chip, lp);
        }
        refreshSrChipsOn(r, kind);
        return r;
    }

    private void refreshSrChips() {
        refreshSrChipsOn(srResRow, SR_KIND_RES);
        refreshSrChipsOn(srScaleRow, SR_KIND_SCALE);
        refreshSrChipsOn(srDurRow, SR_KIND_DUR);
        refreshSrChipsOn(srSharpRow, SR_KIND_SHARP);
    }

    private void refreshSrChipsOn(LinearLayout row, int kind) {
        if (row == null) return;
        for (int i = 0; i < row.getChildCount(); i++) {
            boolean sel = false;
            if (kind == SR_KIND_RES) sel = srScaleChoice.equals("auto") && srShortEdge == RES_SHORT_EDGES[i];
            else if (kind == SR_KIND_SCALE) sel = srScaleChoice.equals(SCALE_KEYS[i]);
            else if (kind == SR_KIND_DUR) sel = srDurIdx == i;
            else sel = srSharpIdx == i;
            styleChip((TextView) row.getChildAt(i), sel);
        }
    }

    private void refreshSrModeTabs() {
        if (srTabMode0 == null) return;
        // 固定字重只变色与透明度，避免粗细切换引起标签宽度抖动
        styleSrTab(srTabMode0, previewMode == 0);
        styleSrTab(srTabMode1, previewMode == 1);
        styleSrTab(srTabMode2, previewMode == 2);
    }

    private void styleSrTab(TextView t, boolean sel) {
        if (t == null) return;
        t.setTypeface(Typeface.DEFAULT_BOLD);
        t.setTextColor(sel ? TEXT : SUB);
        t.setTag(0x7f0f1002, sel ? 1f : 0.62f);
        t.animate().alpha(sel ? 1f : 0.62f).setDuration(160).setInterpolator(PRESS_OUT).start();
    }

    private void setPreviewMode(int m) {
        previewMode = m;
        refreshSrModeTabs();
        if (srVideoView == null || srCompare == null) return;
        if (m == 2) {
            Uri playUri = srOutputUri != null ? srOutputUri
                    : (srVideoUri != null ? srVideoUri : (srDirectFile != null ? Uri.fromFile(srDirectFile) : null));
            if (playUri != null) {
                srCompare.setVisibility(View.GONE);
                if (srCompareBar != null) srCompareBar.setVisibility(View.GONE);
                srVideoView.setVisibility(View.VISIBLE);
                if (!playUri.equals(srVideoView.getTag())) {
                    srVideoView.setTag(playUri);
                    srVideoView.setVideoURI(playUri);
                }
                srVideoView.setAlpha(0f);
                srVideoView.animate().alpha(1f).setDuration(200).start();
                srVideoView.start();
                return;
            }
        }
        try { if (srVideoView.isPlaying()) srVideoView.stopPlayback(); } catch (Exception ignored) {}
        srVideoView.setVisibility(View.GONE);
        srCompare.setVisibility(View.VISIBLE);
        if (srCompareBar != null) srCompareBar.setVisibility(View.VISIBLE);
        srCompare.setAlpha(0f);
        srCompare.animate().alpha(1f).setDuration(180).start();
        refreshSrCompare();
    }

    private void applySliderShortEdge(int se) {
        srShortEdge = se;
        if (se > 0) srLastSeekSE = se;
        srScaleChoice = "auto";
        if (srResValTv != null) srResValTv.setText(srShortEdge + "P");
        if (srResSeek != null) srResSeek.setProgress(Math.max(0, Math.min(180, (srLastSeekSE - 360) / 10)));
        prefs.edit().putInt("sr_short_edge_124", srShortEdge).apply();
        refreshSrChips();
        updateSrEstText();
    }

    private void syncResSeekBar() {
        if (srResSeek == null) return;
        seekFromCode = true;
        srResSeek.setProgress(Math.max(0, Math.min(180, (srLastSeekSE - 360) / 10)));
        seekFromCode = false;
        if (srResValTv != null) srResValTv.setText(srShortEdge == 0 ? "原生" : (srShortEdge + "P"));
    }

    private int effectiveShortEdge() {
        switch (srScaleChoice) {
            case "1": return scaledSE(1.0);
            case "2": return scaledSE(2.0);
            case "4": return scaledSE(4.0);
            case "native": return 0;
            default: return srShortEdge;
        }
    }

    private int scaledSE(double mult) {
        double w = srSrcW * mult, h = srSrcH * mult;
        // 铁律：只做分辨率提示，绝不自动缩小目标尺寸
        return Math.max(2, ((int) Math.round(Math.min(w, h))) & ~1);
    }

    private void updateSrEstText() {
        if (srEstTv == null) return;
        int se = effectiveShortEdge();
        if (se == 0) {
            int w = srSrcW * modelScale, h = srSrcH * modelScale;
            srEstTv.setText("原生 " + w + "×" + h);
            return;
        }
        double f = se / (double) Math.max(1, Math.min(srSrcW, srSrcH));
        int w = ((int) Math.round(srSrcW * f)) & ~1, h = ((int) Math.round(srSrcH * f)) & ~1;
        srEstTv.setText("预计输出 " + w + "×" + h);
    }

    private void refreshSrCompare() {
        if (srCompare == null) return;
        if (previewMode == 1) srCompare.setImages(prevCO != null ? prevCO : prevOrig, prevCS != null ? prevCS : prevSr);
        else srCompare.setImages(prevOrig, prevSr);
    }

    private Button smallActionBtn(String text, View.OnClickListener l) {
        Button b = new Button(this);
        b.setText(text);
        b.setTextSize(12);
        b.setAllCaps(false);
        b.setTextColor(TEXT);
        b.setElevation(0);
        b.setBackground(glassMode() == 2 ? bg(isNight ? 0x14FFFFFF : 0x0F000000, 19, 0) : new GlassDrawable(isNight, false, false, glassMode(), 19f));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, dp(36));
        b.setLayoutParams(lp);
        b.setOnClickListener(l);
        attachPressAnim(b);
        return b;
    }

    private void pickVideo(boolean fileMode, int req) {
        // Android 13+ 官方 Photo Picker 支持 video/* 且无需任何存储权限；旧系统/无 Photo Picker 设备回退到 GET_CONTENT
        if (!fileMode && android.os.Build.VERSION.SDK_INT >= 33) {
            try {
                Intent p = new Intent(MediaStore.ACTION_PICK_IMAGES);
                p.setType("video/*");
                startActivityForResult(p, req);
                return;
            } catch (Exception ignored) { }
        }
        Intent i = new Intent(Intent.ACTION_GET_CONTENT);
        i.setType("video/*");
        i.addCategory(Intent.CATEGORY_OPENABLE);
        try { startActivityForResult(i, req); } catch (Exception e) { toast("未找到可用视频选择器"); }
    }

    @Override
    protected void onActivityResult(int req, int res, Intent data) {
        super.onActivityResult(req, res, data);
        if (res != RESULT_OK || data == null || data.getData() == null) return;
        Uri uri = data.getData();
        if (req == REQ_SR_ALBUM || req == REQ_SR_FILE) {
            adoptSrUri(uri);
        } else if (req == REQ_MODEL_ZIP) {
            startImportZip(uri);
        } else if (req == REQ_INT_ALBUM || req == REQ_INT_FILE) {
            adoptInterpUri(uri);
        } else if (req == REQ_IMG_ALBUM || req == REQ_IMG_FILE) {
            adoptImageUri(uri);
        } else if (req == REQ_COMBO_ALBUM || req == REQ_COMBO_FILE) {
            adoptComboUri(uri);
        }
    }

    private int srImportSeq = 0;
    private int intImportSeq = 0;

    private void adoptSrUri(final Uri uri) {
        final int seq = ++srImportSeq;
        srNameTv.setText("正在导入视频…");
        srDetailTv.setText("正在把所选视频复制到应用本地空间…");
        new Thread(() -> {
            try {
                File local = copyUriToPrivateDir(uri, "sr_input");
                runOnUiThread(() -> {
                    if (seq != srImportSeq || isFinishing() || isDestroyed()) return;
                    srDirectFile = local; srVideoUri = null;
                    prefs.edit().putString("last_sr_local_path", local.getAbsolutePath()).remove("last_video_uri").apply();
                    loadSrInfoAndThumb(() -> srOutputUri = null);
                });
            } catch (Exception e) {
                runOnUiThread(() -> {
                    if (seq != srImportSeq || isFinishing() || isDestroyed()) return;
                    toast("导入视频失败：" + (e.getMessage() != null ? e.getMessage() : "无法读取"));
                    if (srDirectFile != null) { srNameTv.setText(srDirectFile.getName()); loadSrInfoAndThumb(null); }
                    else { srNameTv.setText("导入失败，请重新选择"); srDetailTv.setText("可点击相册或文件重试"); }
                });
            }
        }).start();
    }

    /** 把相册/文件选择器返回的临时 content:// 素材原子复制进应用私有目录，避免重启后 URI 权限失效 */
    private File copyUriToPrivateDir(Uri uri, String subDir) throws Exception {
        String rawName = queryFileName(uri);
        String ext = "";
        if (rawName != null && rawName.contains(".")) ext = rawName.substring(rawName.lastIndexOf('.') + 1).toLowerCase(Locale.US);
        if (ext.isEmpty() || ext.length() > 5 || !ext.matches("[a-z0-9]+")) ext = "mp4";
        String stem = rawName != null && rawName.contains(".") ? rawName.substring(0, rawName.lastIndexOf('.')) : (rawName != null ? rawName : "");
        stem = stem.replaceAll("[\\\\/:*?\"<>|]", "_").trim();
        if (stem.isEmpty()) stem = "video";
        if (stem.length() > 50) stem = stem.substring(0, 50);

        File dir = new File(getFilesDir(), subDir);
        if (!dir.exists() && !dir.mkdirs()) throw new Exception("无法创建本地素材目录");
        File dstFile = new File(dir, stem + "." + ext);
        if (dstFile.exists()) dstFile = new File(dir, stem + "_" + System.currentTimeMillis() % 10000 + "." + ext);
        File tmpFile = new File(dir, ".import_" + System.currentTimeMillis() + ".tmp");
        try (InputStream in = getContentResolver().openInputStream(uri)) {
            if (in == null) throw new Exception("无法打开所选文件");
            try (java.io.FileOutputStream out = new java.io.FileOutputStream(tmpFile)) {
                byte[] buf = new byte[256 * 1024];
                int n;
                while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            }
        }
        // 拷贝成功后再清理目录里旧的素材文件
        File[] olds = dir.listFiles();
        if (olds != null) for (File o : olds) { if (!o.getName().startsWith(".tmp") && o.getName().startsWith(".import_") == false && !o.equals(tmpFile)) o.delete(); }
        if (dstFile.exists() && !dstFile.delete()) throw new Exception("清理旧素材失败");
        if (!tmpFile.renameTo(dstFile)) {
            try (InputStream in = new java.io.FileInputStream(tmpFile);
                 java.io.FileOutputStream out = new java.io.FileOutputStream(dstFile)) {
                byte[] buf = new byte[256 * 1024]; int n;
                while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            }
            tmpFile.delete();
        }
        return dstFile;
    }

    private void loadSrInfoAndThumb(Runnable after) {
        final Uri u = srVideoUri;
        final File directF = srDirectFile;
        srNameTv.setText("正在读取素材…");
        srDetailTv.setText("正在读取素材信息…");
        new Thread(() -> {
            String resolvedName = directF != null ? directF.getName() : queryFileName(u);
            String info = "视频素材"; int w = srSrcW, h = srSrcH;
            Bitmap thumb = null;
            try (MediaMetadataRetriever mmr = new MediaMetadataRetriever()) {
                if (directF != null) mmr.setDataSource(directF.getAbsolutePath()); else mmr.setDataSource(MainActivity.this, u);
                String ws = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH);
                String hs = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT);
                String ds = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION);
                String rts = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION);
                w = ws != null ? Integer.parseInt(ws) : 1920;
                h = hs != null ? Integer.parseInt(hs) : 1080;
                int rot = rts != null ? Integer.parseInt(rts) : 0;
                if (rot == 90 || rot == 270) { int t = w; w = h; h = t; }
                double sec = ds != null ? Double.parseDouble(ds) / 1000.0 : 0;
                info = w + "×" + h + " · " + String.format(Locale.US, "%.1f", sec) + " 秒";
                thumb = mmr.getFrameAtTime(50000, MediaMetadataRetriever.OPTION_CLOSEST_SYNC);
            } catch (Exception e) { info = "视频素材（可直接超分）"; }
            final String fi = info; final int fw = w, fh = h; final Bitmap ft = thumb;
            runOnUiThread(() -> {
                if (directF != null) { if (srDirectFile != directF) return; } else { if (srVideoUri != u) return; }
                if (!resolvedName.isEmpty()) {
                    srDisplayBase = resolvedName.contains(".") ? resolvedName.substring(0, resolvedName.lastIndexOf('.')) : resolvedName;
                    srNameTv.setText(resolvedName);
                }
                srSrcW = fw; srSrcH = fh;
                srDetailTv.setText(fi);
                if (ft != null) { srThumbIv.setImageBitmap(ft); srThumbIv.setVisibility(View.VISIBLE); }
                prevOrig = ft; prevSr = null; prevCO = null; prevCS = null;
                srStageTv.setText("已就绪"); srStatsTv.setText("准备好后可以开始超分"); srProgress.setProgress(0);
                srDoneRow.setVisibility(View.GONE);
                refreshSrCompare(); updateSrEstText();
            });
        }).start();
    }

    private void startSRTask() {
        if (srVideoUri == null && srDirectFile == null) { toast("请先选择视频素材"); return; }
        running = true;
        srStartBtn.setText("停止超分");
        styleMainBtn(srStartBtn, true, true);
        srDoneRow.setVisibility(View.GONE);
        srResumeTv.setVisibility(View.GONE);
        srStageTv.setText("正在加载模型…"); srProgress.setProgress(0); srPctTv.setText("0%");
        final double maxDur = testOverrideDur >= 0 ? testOverrideDur : SR_DUR_VALUES[srDurIdx];
        srOutputUri = null;
        if (previewMode == 2) setPreviewMode(0);
        final int tse = effectiveShortEdge();
        final String modelBase = modelItems.get(modelIndex)[0];
        final int mScale = modelScale;

        new Thread(() -> {
            try {
                File f = srDirectFile != null ? srDirectFile : new File(VideoProcessor.findVideoPath(this, srVideoUri));
                final String baseName = srDirectFile != null ? srDirectFile.getName().replaceAll("\\.[^.]+$", "") : srDisplayBase;
                VideoProcessor.run(this, f, baseName, modelBase, mScale, maxDur, tse, SHARP_SOFT[srSharpIdx], new VideoProcessor.Callback() {
                    @Override public void onLog(String line) { runOnUiThread(() -> appendLog(line)); }
                    @Override public void onProgress(double pct, int done, int total, double fps, double etaSec, long elapsedSec, String stage) {
                        runOnUiThread(() -> {
                            srStageTv.setText(stage); srProgress.setProgress((int) (pct * 10), true);
                            srPctTv.setText(Math.round(pct) + "%");
                            srStatsTv.setText(String.format(Locale.US, "已处理 %d/%d 帧 · %.1f 帧/秒 · 剩余 %.0f 秒", done, total, fps, etaSec));
                        });
                    }
                    @Override public void onPreview(Bitmap orig, Bitmap sr, Bitmap cropOrig, Bitmap cropSr, int frameIdx, int outW, int outH) {
                        runOnUiThread(() -> {
                            prevOrig = orig; prevSr = sr; prevCO = cropOrig; prevCS = cropSr;
                            refreshSrCompare();
                        });
                    }
                    @Override public void onDone(Uri contentUri, String displayPath, int frames, double elapsedSec, double sizeMB) {
                        runOnUiThread(() -> {
                            running = false;
                            srOutputUri = contentUri;
                            srStartBtn.setText("开始超分"); styleMainBtn(srStartBtn, true, false);
                            srStageTv.setText("完成 · 已保存到相册"); srProgress.setProgress(1000); srPctTv.setText("100%");
                            srStatsTv.setText(String.format(Locale.US, "共 %d 帧 · %.2f MB · 用时 %.1f 秒", frames, sizeMB, elapsedSec));
                            srDoneRow.setVisibility(View.VISIBLE);
                            setPreviewMode(2);
                        });
                    }
                    @Override public void onError(String message) {
                        runOnUiThread(() -> {
                            running = false;
                            srStartBtn.setText("开始超分"); styleMainBtn(srStartBtn, message == null || !message.contains("取消"), false);
                            srStageTv.setText(message != null && message.contains("取消") ? "已停止" : "出错停止");
                            srStatsTv.setText(message == null ? "" : message);
                            toast(message);
                        });
                    }
                });
            } catch (Throwable e) {
                runOnUiThread(() -> {
                    running = false; srStartBtn.setText("开始超分"); styleMainBtn(srStartBtn, true, false);
                    toast("启动失败：" + e.getMessage());
                });
            }
        }).start();
    }

    private void appendLog(String line) {
        if (srLogTv == null || line == null) return;
        CharSequence old = srLogTv.getText();
        String s = (old.length() > 6000 ? old.subSequence(old.length() - 5000, old.length()) : old) + line + "\n";
        srLogTv.setText(s);
    }

    private void openOutput(Uri uri, String mime) {
        if (uri == null) return;
        Intent i = new Intent(Intent.ACTION_VIEW).setDataAndType(uri, mime).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        try { startActivity(i); } catch (Exception e) { toast("无法打开文件"); }
    }

    private void shareOutput(Uri uri, String mime) {
        if (uri == null) return;
        Intent i = new Intent(Intent.ACTION_SEND).setType(mime).putExtra(Intent.EXTRA_STREAM, uri).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        try { startActivity(Intent.createChooser(i, "分享")); } catch (Exception e) { toast("分享失败"); }
    }

    private void previewCurrentMaterial() {
        if (prevOrig == null) return;
        showBitmapDialog(prevOrig, srNameTv.getText().toString());
    }

    private void showBitmapDialog(Bitmap bmp, String title) {
        LinearLayout wrap = new LinearLayout(this);
        wrap.setOrientation(LinearLayout.VERTICAL);
        CompareView cv = new CompareView(this);
        cv.setSingleMode(true, title, "暂无预览图");
        cv.setSingleBitmap(bmp);
        wrap.addView(cv, new LinearLayout.LayoutParams(-1, dp(390)));
        LinearLayout bar = buildCompareBar(cv);
        LinearLayout.LayoutParams blp = new LinearLayout.LayoutParams(-1, -2);
        blp.setMargins(dp(10), dp(8), dp(10), dp(4));
        wrap.addView(bar, blp);
        new AlertDialog.Builder(this).setTitle(title).setView(wrap).setPositiveButton("关闭", null).show();
    }

    // ==================== 第 1 页：补帧 ====================

    private View buildInterpPage() {
        ScrollView sv = new ScrollView(this);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(0, 0, 0, dp(20));
        sv.addView(root);
        headerRow(root, "补帧");

        LinearLayout sc = cleanCard();
        LinearLayout infoRow = new LinearLayout(this);
        infoRow.setOrientation(LinearLayout.HORIZONTAL);
        infoRow.setGravity(Gravity.CENTER_VERTICAL);
        intNameTv = tv("未选择视频", 14, TEXT, true);
        intInfoTv = tv("选择视频后可预览素材", 12, SUB, false);
        LinearLayout texts = new LinearLayout(this);
        texts.setOrientation(LinearLayout.VERTICAL);
        texts.addView(intNameTv); texts.addView(intInfoTv);
        infoRow.addView(texts, new LinearLayout.LayoutParams(0, -2, 1f));
        sc.addView(infoRow);
        LinearLayout br = new LinearLayout(this);
        br.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams blp = new LinearLayout.LayoutParams(-1, -2);
        blp.setMargins(0, dp(8), 0, 0);
        br.setLayoutParams(blp);
        br.addView(smallActionBtn("相册", v -> pickVideo(false, REQ_INT_ALBUM)), new LinearLayout.LayoutParams(0, -2, 1f));
        View sp = new View(this); br.addView(sp, new LinearLayout.LayoutParams(dp(8), 1));
        br.addView(smallActionBtn("文件", v -> pickVideo(true, REQ_INT_FILE)), new LinearLayout.LayoutParams(0, -2, 1f));
        sc.addView(br);
        TextView useSr = tv("使用超分辨率页的素材", 11, SUB, false);
        useSr.setPadding(0, dp(8), 0, 0);
        useSr.setOnClickListener(v -> {
            if (intRunning) return;
            if (srDirectFile != null) { intDirectFile = srDirectFile; adoptInterpDirectFile(intDirectFile); }
            else if (srVideoUri != null) adoptInterpUri(srVideoUri);
            else toast("超分辨率页还没有素材");
        });
        sc.addView(useSr);
        root.addView(sc);

        LinearLayout pc = cleanCard();
        intFactorRow = new LinearLayout(this);
        intFactorRow.setOrientation(LinearLayout.HORIZONTAL);
        for (int i = 0; i < 3; i++) {
            final int f = i + 2;
            TextView c = cleanChip(f + "×", f == intFactor, v -> { intFactor = f; refreshIntChips(); updateIntFpsLabel(); });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(5), 0, 0, 0);
            intFactorRow.addView(c, lp);
        }
        intModelRow = new LinearLayout(this);
        intModelRow.setOrientation(LinearLayout.HORIZONTAL);
        for (int i = 0; i < INT_MODEL_LABELS.length; i++) {
            final int mi = i;
            TextView c = cleanChip(INT_MODEL_LABELS[i], i == intModelIdx, v -> {
                intModelIdx = mi;
                prefs.edit().putInt("int_model_profile", intModelIdx).apply();
                refreshIntChips();
            });
            LinearLayout.LayoutParams mlp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) mlp.setMargins(dp(5), 0, 0, 0);
            intModelRow.addView(c, mlp);
        }
        addParamRow(pc, "模型", intModelRow);
        LinearLayout mvRow = new LinearLayout(this);
        mvRow.setGravity(Gravity.CENTER_VERTICAL);
        intMotionSeek = new android.widget.SeekBar(this);
        intMotionSeek.setMax(15); // 0% ~ 150%，步进 10%
        intMotionSeek.setProgress((int) Math.round(intMotionStrength * 10));
        mvRow.addView(intMotionSeek, new LinearLayout.LayoutParams(0, -2, 1f));
        intMotionValTv = tv(Math.round(intMotionStrength * 100) + "%", 12, TEXT, true);
        intMotionValTv.setGravity(Gravity.RIGHT | Gravity.CENTER_VERTICAL);
        mvRow.addView(intMotionValTv, new LinearLayout.LayoutParams(dp(50), -2));
        addParamRow(pc, "补偿", mvRow);
        TextView mvcap = tv("0% 纯叠化防变形 · 100% 标准物理轨迹 · 150% 强化跟随", 10, SUB, false);
        mvcap.setPadding(dp(40), 0, 0, dp(2)); pc.addView(mvcap);
        intMotionSeek.setOnSeekBarChangeListener(new android.widget.SeekBar.OnSeekBarChangeListener() {
            @Override public void onProgressChanged(android.widget.SeekBar bar, int progress, boolean fromUser) {
                intMotionStrength = progress / 10.0;
                intMotionValTv.setText((progress * 10) + "%");
                if (fromUser) prefs.edit().putInt("int_motion_pct", progress * 10).apply();
            }
            @Override public void onStartTrackingTouch(android.widget.SeekBar bar) {}
            @Override public void onStopTrackingTouch(android.widget.SeekBar bar) {}
        });
        intFpsMode = prefs.getString("int_fps_mode", "mult");
        intTargetFps = prefs.getInt("int_target_fps", 120);
        intShortEdge = prefs.getInt("int_short_edge", 0);

        intModeRow = new LinearLayout(this); intModeRow.setOrientation(LinearLayout.HORIZONTAL);
        String[] mLabels = {"按倍率", "定帧率"};
        for (int i = 0; i < 2; i++) {
            final String mv = i == 0 ? "mult" : "fps";
            TextView c = cleanChip(mLabels[i], mv.equals(intFpsMode), v -> {
                intFpsMode = mv; prefs.edit().putString("int_fps_mode", intFpsMode).apply();
                refreshIntChips(); updateIntFpsLabel();
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(5), 0, 0, 0);
            intModeRow.addView(c, lp);
        }

        intFpsRow = new LinearLayout(this); intFpsRow.setOrientation(LinearLayout.HORIZONTAL);
        int[] fpsOpts = {60, 90, 120, 144, 240};
        for (int i = 0; i < fpsOpts.length; i++) {
            final int fv = fpsOpts[i];
            TextView c = cleanChip(String.valueOf(fv), Math.abs(intTargetFps - fv) < 1, v -> {
                intTargetFps = fv; prefs.edit().putInt("int_target_fps", fv).apply();
                intFpsSeek.setProgress(fv - 24);
                refreshIntChips(); updateIntFpsLabel();
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(4), 0, 0, 0);
            intFpsRow.addView(c, lp);
        }

        intFpsSeekRow = new LinearLayout(this); intFpsSeekRow.setGravity(Gravity.CENTER_VERTICAL);
        intFpsSeek = new android.widget.SeekBar(this);
        intFpsSeek.setMax(216); // 24..240 fps
        intFpsSeek.setProgress(intTargetFps - 24);
        intFpsSeekRow.addView(intFpsSeek, new LinearLayout.LayoutParams(0, -2, 1f));
        intFpsSeekTv = tv(intTargetFps + "fps", 12, TEXT, true);
        intFpsSeekTv.setGravity(Gravity.RIGHT | Gravity.CENTER_VERTICAL);
        intFpsSeekRow.addView(intFpsSeekTv, new LinearLayout.LayoutParams(dp(52), -2));
        intFpsSeek.setOnSeekBarChangeListener(new android.widget.SeekBar.OnSeekBarChangeListener() {
            @Override public void onProgressChanged(android.widget.SeekBar bar, int progress, boolean fromUser) {
                intTargetFps = progress + 24;
                intFpsSeekTv.setText(intTargetFps + "fps");
                refreshIntChips();
                if (fromUser) { prefs.edit().putInt("int_target_fps", intTargetFps).apply(); updateIntFpsLabel(); }
            }
            @Override public void onStartTrackingTouch(android.widget.SeekBar bar) {}
            @Override public void onStopTrackingTouch(android.widget.SeekBar bar) {}
        });

        LinearLayout modeWrap = rowWithLabel("方式", intModeRow); addRowWrap(pc, modeWrap);
        intFactorWrap = rowWithLabel("倍率", intFactorRow); addRowWrap(pc, intFactorWrap);
        intFpsWrap = rowWithLabel("帧率", intFpsRow); addRowWrap(pc, intFpsWrap);
        intFpsSeekWrap = rowWithLabel("微调", intFpsSeekRow); addRowWrap(pc, intFpsSeekWrap);

        intDurRow = new LinearLayout(this);
        intDurRow.setOrientation(LinearLayout.HORIZONTAL);
        for (int i = 0; i < 4; i++) {
            final int idx = i;
            TextView c = cleanChip(DUR_LABELS[i], idx == intDurIdx, v -> { intDurIdx = idx; refreshIntChips(); });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(5), 0, 0, 0);
            intDurRow.addView(c, lp);
        }
        addParamRow(pc, "范围", intDurRow);

        intShortRow = new LinearLayout(this); intShortRow.setOrientation(LinearLayout.HORIZONTAL);
        String[] sLabels = {"原生", "1080P", "720P"}; int[] sVals = {0, 1080, 720};
        for (int i = 0; i < 3; i++) {
            final int shortVal = sVals[i];
            TextView c = cleanChip(sLabels[i], intShortEdge == shortVal, v -> {
                intShortEdge = shortVal; prefs.edit().putInt("int_short_edge", shortVal).apply(); refreshIntChips();
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(5), 0, 0, 0);
            intShortRow.addView(c, lp);
        }
        addParamRow(pc, "画质", intShortRow);
        TextView tipTv = tv("支持 24–240fps 任意目标帧率；大尺寸视频选 1080P 更流畅", 10, SUB, false);
        tipTv.setPadding(dp(40), 0, 0, 0); pc.addView(tipTv);
        intFpsTv = tv("目标帧率 60.0 fps", 11, SUB, false);
        LinearLayout.LayoutParams flp = new LinearLayout.LayoutParams(-1, -2);
        flp.setMargins(0, dp(8), 0, 0);
        pc.addView(intFpsTv, flp);
        root.addView(pc);

        intStartBtn = mainBtn("开始补帧");
        styleMainBtn(intStartBtn, false, false);
        intStartBtn.setOnClickListener(v -> {
            if (intRunning) { FrameInterpProcessor.cancel(); return; }
            startInterpTask();
        });
        root.addView(intStartBtn);

        LinearLayout rc = cleanCard();
        LinearLayout sr = new LinearLayout(this);
        sr.setOrientation(LinearLayout.HORIZONTAL);
        intStageTv = tv("待开始", 14, TEXT, true);
        intPctTv = tv("0%", 14, TEXT, true);
        sr.addView(intStageTv, new LinearLayout.LayoutParams(0, -2, 1f));
        sr.addView(intPctTv);
        rc.addView(sr);
        intProgress = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        intProgress.setMax(1000);
        LinearLayout.LayoutParams pLp = new LinearLayout.LayoutParams(-1, dp(4));
        pLp.setMargins(0, dp(6), 0, dp(6));
        rc.addView(intProgress, pLp);
        intStatsTv = tv("支持 1–4× 倍率或 24–240fps 定帧率补帧", 11, SUB, false);
        rc.addView(intStatsTv);
        intPreviewCv = new CompareView(this);
        intPreviewCv.setSingleMode(true, "补帧预览", "补帧预览画面 · 支持 1–8× 放大并拖动调位置");
        LinearLayout.LayoutParams ivLp = new LinearLayout.LayoutParams(-1, dp(188));
        ivLp.setMargins(0, dp(8), 0, 0);
        android.widget.FrameLayout intPvFrame = new android.widget.FrameLayout(this);
        intPvFrame.addView(intPreviewCv, new android.widget.FrameLayout.LayoutParams(-1, -1));
        intVideoView = new android.widget.VideoView(this);
        intVideoView.setVisibility(View.GONE);
        intVideoView.setOnPreparedListener(mp -> { mp.setLooping(true); mp.setVolume(0f, 0f); });
        intVideoView.setOnClickListener(vv -> { if (intVideoView.isPlaying()) intVideoView.pause(); else intVideoView.start(); });
        intPvFrame.addView(intVideoView, new android.widget.FrameLayout.LayoutParams(-1, -1));
        rc.addView(intPvFrame, ivLp);
        LinearLayout intBar = buildCompareBar(intPreviewCv);
        intCompareBar = intBar;

        intResultSegRow = new LinearLayout(this); intResultSegRow.setOrientation(LinearLayout.HORIZONTAL);
        intOrigChip = cleanChip("原片", false, v -> setIntResultMode(0));
        intOutChip = cleanChip("补帧后成片", true, v -> setIntResultMode(1));
        LinearLayout.LayoutParams slp1 = new LinearLayout.LayoutParams(0, dp(32), 1f);
        LinearLayout.LayoutParams slp2 = new LinearLayout.LayoutParams(0, dp(32), 1f); slp2.setMargins(dp(6), 0, 0, 0);
        intResultSegRow.addView(intOrigChip, slp1); intResultSegRow.addView(intOutChip, slp2);
        intResultSegRow.setVisibility(View.GONE);
        LinearLayout.LayoutParams srLp = new LinearLayout.LayoutParams(-1, -2); srLp.topMargin = dp(8);
        rc.addView(intResultSegRow, srLp);
        LinearLayout.LayoutParams iblp = new LinearLayout.LayoutParams(-1, -2);
        iblp.topMargin = dp(6);
        rc.addView(intBar, iblp);

        intDoneRow = new LinearLayout(this);
        intDoneRow.setOrientation(LinearLayout.HORIZONTAL);
        intDoneRow.setVisibility(View.GONE);
        LinearLayout.LayoutParams dlp = new LinearLayout.LayoutParams(-1, -2);
        dlp.setMargins(0, dp(8), 0, 0);
        intDoneRow.setLayoutParams(dlp);
        intPlayBtn = tv("外部播放", 12, TEXT, true); intShareBtn = tv("分享", 12, TEXT, true);
        styleChip(intPlayBtn, false); styleChip(intShareBtn, false);
        intPlayBtn.setGravity(Gravity.CENTER); intShareBtn.setGravity(Gravity.CENTER);
        intPlayBtn.setLayoutParams(new LinearLayout.LayoutParams(0, dp(36), 1f));
        LinearLayout.LayoutParams isLp = new LinearLayout.LayoutParams(0, dp(36), 1f);
        isLp.setMargins(dp(8), 0, 0, 0); intShareBtn.setLayoutParams(isLp);
        intPlayBtn.setOnClickListener(v -> openOutput(intOutputUri, "video/mp4"));
        intShareBtn.setOnClickListener(v -> shareOutput(intOutputUri, "video/mp4"));
        intDoneRow.addView(intPlayBtn); intDoneRow.addView(intShareBtn);
        rc.addView(intDoneRow);
        root.addView(rc, 2);
        refreshIntFpsVisibility();
        updateIntFpsLabel();
        return sv;
    }

    private void addRowWrap(LinearLayout card, LinearLayout wrap) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2);
        if (card.getChildCount() > 0) lp.setMargins(0, dp(8), 0, 0);
        wrap.setLayoutParams(lp); card.addView(wrap);
    }

    private void refreshIntChips() {
        if (intFactor < 2 || intFactor > 4) intFactor = 2;
        boolean multMode = !"fps".equals(intFpsMode);
        if (intFactorWrap != null) intFactorWrap.setVisibility(multMode ? View.VISIBLE : View.GONE);
        if (intFpsWrap != null) intFpsWrap.setVisibility(multMode ? View.GONE : View.VISIBLE);
        if (intFpsSeekWrap != null) intFpsSeekWrap.setVisibility(multMode ? View.GONE : View.VISIBLE);
        if (intFactorRow != null) for (int i = 0; i < intFactorRow.getChildCount(); i++) {
            styleChip((TextView) intFactorRow.getChildAt(i), intFactor == i + 2);
        }
        if (intDurRow != null) for (int i = 0; i < intDurRow.getChildCount(); i++) {
            styleChip((TextView) intDurRow.getChildAt(i), intDurIdx == i);
        }
        if (intModelRow != null) {
            for (int i = 0; i < intModelRow.getChildCount(); i++) {
                styleChip((TextView) intModelRow.getChildAt(i), intModelIdx == i);
            }
        }
        if (intModeRow != null) {
            styleChip((TextView) intModeRow.getChildAt(0), multMode);
            styleChip((TextView) intModeRow.getChildAt(1), !multMode);
        }
        if (intFpsRow != null) {
            int[] opts = {60, 90, 120, 144, 240};
            for (int i = 0; i < intFpsRow.getChildCount() && i < opts.length; i++) {
                styleChip((TextView) intFpsRow.getChildAt(i), intTargetFps == opts[i]);
            }
        }
        if (intShortRow != null) {
            int[] vals = {0, 1080, 720};
            for (int i = 0; i < intShortRow.getChildCount() && i < vals.length; i++) {
                styleChip((TextView) intShortRow.getChildAt(i), intShortEdge == vals[i]);
            }
        }
        refreshIntFpsVisibility();
    }

    private void refreshIntFpsVisibility() {
        boolean multMode = !"fps".equals(intFpsMode);
        if (intFactorWrap != null) intFactorWrap.setVisibility(multMode ? View.VISIBLE : View.GONE);
        if (intFpsWrap != null) intFpsWrap.setVisibility(multMode ? View.GONE : View.VISIBLE);
        if (intFpsSeekWrap != null) intFpsSeekWrap.setVisibility(multMode ? View.GONE : View.VISIBLE);
    }

    private void updateIntFpsLabel() {
        double target = "fps".equals(intFpsMode) ? Math.max((double) intTargetFps, intSourceFps * 2.0) : Math.min(240, intSourceFps * Math.max(2, intFactor));
        if (intFpsTv != null) intFpsTv.setText(String.format(Locale.US, "目标帧率 %.1f fps（原 %.1f fps）", target, intSourceFps));
        if (intFpsSeekTv != null) intFpsSeekTv.setText(intTargetFps + "fps");
    }

    private void adoptInterpUri(final Uri uri) {
        final int seq = ++intImportSeq;
        intNameTv.setText("正在导入视频…");
        intInfoTv.setText("正在把所选视频复制到应用本地空间…");
        new Thread(() -> {
            try {
                File local = copyUriToPrivateDir(uri, "interp_input");
                runOnUiThread(() -> {
                    if (seq != intImportSeq || isFinishing() || isDestroyed()) return;
                    intDirectFile = local; intVideoUri = null;
                    intName = local.getName();
                    prefs.edit().putString("interp_local_path", local.getAbsolutePath()).remove("interp_uri").apply();
                    readInterpMeta(local.getAbsolutePath());
                });
            } catch (Exception e) {
                runOnUiThread(() -> {
                    if (seq != intImportSeq || isFinishing() || isDestroyed()) return;
                    toast("导入视频失败：" + (e.getMessage() != null ? e.getMessage() : "无法读取"));
                    intNameTv.setText(intDirectFile != null ? intDirectFile.getName() : "导入失败，请重新选择");
                });
            }
        }).start();
    }

    private void adoptInterpDirectFile(File f) {
        intDirectFile = f; intVideoUri = null;
        intName = f.getName().replaceAll("\\.[^.]+$", "");
        prefs.edit().remove("interp_uri").putString("interp_local_path", f.getAbsolutePath()).apply();
        readInterpMeta(f.getAbsolutePath());
    }

    private void readInterpMeta(final Uri u) {
        final int gen = ++intMetaGen;
        new Thread(() -> {
            final String resolved = queryFileName(u);
            int w = 0, h = 0; double fps = 30, dur = 0;
            Bitmap t = null;
            try (MediaMetadataRetriever mmr = new MediaMetadataRetriever()) {
                mmr.setDataSource(this, u);
                w = Integer.parseInt(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH));
                h = Integer.parseInt(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT));
                String r = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION);
                if (r != null && (Integer.parseInt(r) == 90 || Integer.parseInt(r) == 270)) { int s = w; w = h; h = s; }
                fps = Double.parseDouble(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_CAPTURE_FRAMERATE) != null
                        ? mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_CAPTURE_FRAMERATE) : "30");
                if (fps < 1) fps = 30;
                dur = Double.parseDouble(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)) / 1000.0;
                t = mmr.getFrameAtTime(50000, MediaMetadataRetriever.OPTION_CLOSEST_SYNC);
            } catch (Exception ignored) {}
            final String info = w + "×" + h + " · " + String.format(Locale.US, "%.1f", fps) + "fps · " + String.format(Locale.US, "%.1f", dur) + "秒";
            final double ffps = fps;
            runOnUiThread(() -> {
                if (gen != intMetaGen || intVideoUri != u) return;
                if (!resolved.isEmpty()) intName = resolved;
                intBaseName = intName.contains(".") ? intName.substring(0, intName.lastIndexOf('.')) : intName;
                intInfoTv.setText(info); intNameTv.setText(intName);
                intSourceFps = ffps; updateIntFpsLabel();
                intOutputUri = null; intDoneRow.setVisibility(View.GONE);
                resetIntResultPreview();
                intStageTv.setText("已就绪"); intProgress.setProgress(0); intPctTv.setText("0%");
            });
        }).start();
    }

    private double extractTrackFps(String path, double fallback) {
        android.media.MediaExtractor ex = new android.media.MediaExtractor();
        try {
            ex.setDataSource(path);
            for (int i = 0; i < ex.getTrackCount(); i++) {
                android.media.MediaFormat mf = ex.getTrackFormat(i);
                String mime = mf.getString(android.media.MediaFormat.KEY_MIME);
                if (mime != null && mime.startsWith("video/")) {
                    if (mf.containsKey(android.media.MediaFormat.KEY_FRAME_RATE)) {
                        int fr = mf.getInteger(android.media.MediaFormat.KEY_FRAME_RATE);
                        if (fr > 0) return fr;
                    }
                    break;
                }
            }
        } catch (Exception ignored) {} finally { ex.release(); }
        return fallback;
    }

    private void readInterpMeta(final String path) {
        final int gen = ++intMetaGen;
        final String expectPath = path;
        new Thread(() -> {
            int w = 0, h = 0; double fps = 30, dur = 0;
            try (MediaMetadataRetriever mmr = new MediaMetadataRetriever()) {
                mmr.setDataSource(path);
                w = Integer.parseInt(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH));
                h = Integer.parseInt(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT));
                String cap = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_CAPTURE_FRAMERATE);
                if (cap != null) fps = Double.parseDouble(cap);
                if (fps < 1) fps = 30;
                dur = Double.parseDouble(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)) / 1000.0;
            } catch (Exception ignored) {}
            fps = extractTrackFps(path, fps);
            final double ffps = fps;
            final String info = w + "×" + h + " · " + String.format(Locale.US, "%.1f", ffps) + "fps · " + String.format(Locale.US, "%.1f", dur) + "秒";
            runOnUiThread(() -> {
                if (gen != intMetaGen) return;
                if (intDirectFile == null || !expectPath.equals(intDirectFile.getAbsolutePath())) return;
                intNameTv.setText(intName); intInfoTv.setText(info);
                intSourceFps = ffps; updateIntFpsLabel();
                intOutputUri = null; intDoneRow.setVisibility(View.GONE);
                resetIntResultPreview();
                intStageTv.setText("已就绪"); intProgress.setProgress(0); intPctTv.setText("0%");
            });
        }).start();
    }

    private Uri intSourcePlayUri() {
        if (intVideoUri != null) return intVideoUri;
        if (intDirectFile != null) return Uri.fromFile(intDirectFile);
        return null;
    }

    private void resetIntResultPreview() {
        try {
            if (intVideoView != null) { intVideoView.stopPlayback(); intVideoView.setTag(null); intVideoView.setVisibility(View.GONE); }
            if (intPreviewCv != null) intPreviewCv.setVisibility(View.VISIBLE);
            if (intCompareBar != null) intCompareBar.setVisibility(View.VISIBLE);
            if (intResultSegRow != null) intResultSegRow.setVisibility(View.GONE);
            intResultMode = 1;
        } catch (Exception ignored) {}
    }

    private void setIntResultMode(int mode) {
        Uri uri = mode == 0 ? intSourcePlayUri() : intOutputUri;
        int m = mode;
        if (uri == null) { m = m == 0 ? 1 : 0; uri = m == 0 ? intSourcePlayUri() : intOutputUri; }
        intResultMode = m;
        if (intOrigChip != null) styleChip(intOrigChip, intResultMode == 0);
        if (intOutChip != null) styleChip(intOutChip, intResultMode == 1);
        if (uri == null || intVideoView == null) return;
        if (intPreviewCv != null) intPreviewCv.setVisibility(View.GONE);
        if (intCompareBar != null) intCompareBar.setVisibility(View.GONE);
        if (intResultSegRow != null) intResultSegRow.setVisibility(View.VISIBLE);
        intVideoView.setVisibility(View.VISIBLE);
        intVideoView.bringToFront();
        Uri cur = (Uri) intVideoView.getTag();
        if (cur == null || !cur.equals(uri)) {
            intVideoView.setTag(uri);
            intVideoView.setVideoURI(uri);
        }
        intVideoView.start();
    }

    private void writeSelftestResult(String outP, int frames, String destPath) {
        try {
            java.io.File srcF = new java.io.File(outP), dstF = new java.io.File(destPath);
            if (!srcF.exists()) {
                android.util.Log.i("FrameInterpSelfTest", "RESULT_MP4_IN_GALLERY " + destPath);
                String js = String.format(Locale.US, "{\"ok\":true,\"sourceFPS\":%.4f,\"measuredFPS\":%.4f,\"outFrames\":%d,\"dupRemoved\":%d,\"galleryPath\":\"%s\"}",
                        FrameInterpProcessor.lastMeasuredSrcFps, FrameInterpProcessor.lastMeasuredOutFps, frames, FrameInterpProcessor.lastDupFramesRemoved, outP);
                android.util.Log.i("FrameInterpSelfTest", "RESULT " + js);
                try { java.io.FileWriter fw = new java.io.FileWriter(destPath + ".json"); fw.write(js); fw.close(); } catch (Exception ignored) {}
                return;
            }
            java.io.FileInputStream in = new java.io.FileInputStream(srcF);
            java.io.FileOutputStream out = new java.io.FileOutputStream(dstF);
            byte[] buf = new byte[65536]; int r;
            while ((r = in.read(buf)) > 0) out.write(buf, 0, r);
            in.close(); out.close();
            dstF.setReadable(true, false);
            String json = String.format(Locale.US, "{\"ok\":true,\"sourceFPS\":%.4f,\"measuredFPS\":%.4f,\"outFrames\":%d,\"dupRemoved\":%d,\"output\":\"%s\"}",
                    FrameInterpProcessor.lastMeasuredSrcFps, FrameInterpProcessor.lastMeasuredOutFps, frames, FrameInterpProcessor.lastDupFramesRemoved, destPath);
            android.util.Log.i("FrameInterpSelfTest", "RESULT " + json);
            java.io.FileWriter fw = new java.io.FileWriter(destPath + ".json");
            fw.write(json); fw.close();
            new java.io.File(destPath + ".json").setReadable(true, false);
        } catch (Exception e) {
            try {
                String ej = "{\"ok\":false,\"error\":\"" + String.valueOf(e.getMessage()).replace("\"", "'") + "\"}";
                android.util.Log.e("FrameInterpSelfTest", "RESULT " + ej);
                java.io.FileWriter fw = new java.io.FileWriter(destPath + ".json");
                fw.write(ej); fw.close();
                new java.io.File(destPath + ".json").setReadable(true, false);
            } catch (Exception ignored) {}
        }
    }

    private void startInterpTask() {
        if (intVideoUri == null && intDirectFile == null) { toast("请先选择视频"); return; }
        intRunning = true;
        intStartBtn.setText("停止补帧"); styleMainBtn(intStartBtn, true, true);
        intDoneRow.setVisibility(View.GONE);
        resetIntResultPreview();
        intStageTv.setText("初始化补帧…"); intProgress.setProgress(0); intPctTv.setText("0%");
        final double maxDur = DUR_VALUES[intDurIdx];
        final int factor = intFactor;
        final int modelProfile = intModelIdx;
        final int motionPct = (int) Math.round(intMotionStrength * 100);
        final double fpsOverride = "fps".equals(intFpsMode) ? (double) intTargetFps : 0.0;
        final int shortEdgeSel = intShortEdge;
        new Thread(() -> {
            try {
                final File f = intDirectFile != null ? intDirectFile : new File(VideoProcessor.findVideoPath(this, intVideoUri));
                final String base = intDirectFile != null ? f.getName().replaceAll("\\.[^.]+$", "") : intBaseName;
                FrameInterpProcessor.run(this, f, base, factor, maxDur, modelProfile, motionPct, fpsOverride, shortEdgeSel, new VideoProcessor.Callback() {
                    @Override public void onLog(String line) { runOnUiThread(() -> appendLog(line)); }
                    @Override public void onProgress(double pct, int done, int total, double fps, double eta, long el, String stg) {
                        runOnUiThread(() -> {
                            intStageTv.setText(stg); intProgress.setProgress((int) (pct * 10), true); intPctTv.setText(Math.round(pct) + "%");
                            intStatsTv.setText(String.format(Locale.US, "已输出 %d/%d 帧 · %.1f 帧/秒", done, total, fps));
                        });
                    }
                    @Override public void onPreview(Bitmap orig, Bitmap sr, Bitmap co, Bitmap cs, int idx, int ow, int oh) {
                        runOnUiThread(() -> {
                            intPreviewBmp = orig;
                            intPreviewBmp = orig; intPreviewCv.setSingleBitmap(orig);
                        });
                    }
                    @Override public void onDone(Uri uri, String p, int frames, double sec, double mb) {
                        runOnUiThread(() -> {
                            intRunning = false; intOutputUri = uri;
                            intStartBtn.setText("开始补帧"); styleMainBtn(intStartBtn, true, false);
                            intStageTv.setText("补帧完成 · 已存相册"); intProgress.setProgress(1000); intPctTv.setText("100%");
                            double mfps = FrameInterpProcessor.lastMeasuredOutFps, sfps = FrameInterpProcessor.lastMeasuredSrcFps;
                            int dupN = FrameInterpProcessor.lastDupFramesRemoved;
                            intStatsTv.setText(String.format(Locale.US, "源 %.1f → 实测 %.1f fps · 共 %d 帧 · %.1f MB%s", sfps, mfps, frames, mb, dupN > 0 ? " · 抽除重帧 " + dupN + " 张" : ""));
                            intDoneRow.setVisibility(View.VISIBLE);
                            if (intResultSegRow != null) intResultSegRow.setVisibility(View.VISIBLE);
                            setIntResultMode(1);
                            if (selftestOutPath != null) writeSelftestResult(p, frames, selftestOutPath);
                        });
                    }
                    @Override public void onError(String msg) {
                        runOnUiThread(() -> {
                            intRunning = false;
                            intStartBtn.setText("开始补帧"); styleMainBtn(intStartBtn, true, false);
                            intStageTv.setText(msg != null && msg.contains("取消") ? "已停止" : "补帧出错");
                            toast(msg);
                        });
                    }
                });
            } catch (Throwable e) {
                runOnUiThread(() -> { intRunning = false; intStartBtn.setText("开始补帧"); styleMainBtn(intStartBtn, true, false); toast("补帧失败：" + e.getMessage()); });
            }
        }).start();
    }

    // ==================== 第 2 页：图片放大（仅图片，可选倍率） ====================

    private View buildImagePage() {
        ScrollView sv = new ScrollView(this);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(0, 0, 0, dp(20));
        sv.addView(root);
        headerRow(root, "图片超分");

        LinearLayout sc = cleanCard();
        imgPlaceholder = tv("放入图片（不支持视频）", 12, SUB, false);
        ((TextView) imgPlaceholder).setGravity(Gravity.CENTER);
        imgPlaceholder.setBackground(bg(isNight ? 0x14FFFFFF : 0x0F000000, 12, 0));
        sc.addView(imgPlaceholder, new LinearLayout.LayoutParams(-1, dp(88)));

        imgPreviewIv = new ImageView(this);
        imgPreviewIv.setScaleType(ImageView.ScaleType.FIT_CENTER);
        imgPreviewIv.setVisibility(View.GONE);
        LinearLayout.LayoutParams ivLp = new LinearLayout.LayoutParams(-1, dp(165));
        ivLp.setMargins(0, 0, 0, dp(6));
        imgPreviewIv.setLayoutParams(ivLp);
        imgPreviewIv.setOnClickListener(v -> { if (imgOrigP != null) showBitmapDialog(imgOrigP, "图片素材预览"); });
        sc.addView(imgPreviewIv);

        LinearLayout br = new LinearLayout(this);
        br.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams blp = new LinearLayout.LayoutParams(-1, -2);
        blp.setMargins(0, dp(8), 0, 0);
        br.setLayoutParams(blp);
        br.addView(smallActionBtn("相册选图", v -> pickImage(false)), new LinearLayout.LayoutParams(0, -2, 1f));
        View sp = new View(this); br.addView(sp, new LinearLayout.LayoutParams(dp(8), 1));
        br.addView(smallActionBtn("文件选图", v -> pickImage(true)), new LinearLayout.LayoutParams(0, -2, 1f));
        sc.addView(br);
        root.addView(sc);

        LinearLayout pc = cleanCard();
        imgScaleRow = new LinearLayout(this);
        imgScaleRow.setOrientation(LinearLayout.HORIZONTAL);
        String[] sKeys = {"2", "4", "custom", "native"}, sNames = {"2×", "4×", "自定义", "原生"};
        for (int i = 0; i < 4; i++) {
            final String key = sKeys[i];
            TextView c = cleanChip(sNames[i], imgScaleKey.equals(key), v -> { imgScaleKey = key; imgShortEdge = 0; prefs.edit().putString("img_scale_key", imgScaleKey).putInt("img_short_edge_127", 0).apply(); refreshImgScaleChips(); });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(5), 0, 0, 0);
            imgScaleRow.addView(c, lp);
        }
        addParamRow(pc, "倍率", imgScaleRow);

        LinearLayout mRowSeek = new LinearLayout(this);
        mRowSeek.setGravity(Gravity.CENTER_VERTICAL);
        imgMultSeek = new android.widget.SeekBar(this);
        imgMultSeek.setMax(12); // 1.00x ~ 4.00x，步进 0.25x
        imgMultSeek.setProgress((int) Math.round((imgCustomMult - 1.0) * 4));
        mRowSeek.addView(imgMultSeek, new LinearLayout.LayoutParams(0, -2, 1f));
        imgMultValTv = tv(fmtMult(imgCustomMult), 12, TEXT, true);
        imgMultValTv.setGravity(Gravity.RIGHT | Gravity.CENTER_VERTICAL);
        mRowSeek.addView(imgMultValTv, new LinearLayout.LayoutParams(dp(56), -2));
        addParamRow(pc, "微调", mRowSeek);
        TextView mCap = tv("拖动滑块即启用 1.0–4.0× 任意倍率（模型超分后高质量缩放）", 10, SUB, false);
        mCap.setPadding(dp(40), 0, 0, dp(2)); pc.addView(mCap);
        imgMultSeek.setOnSeekBarChangeListener(new android.widget.SeekBar.OnSeekBarChangeListener() {
            @Override public void onProgressChanged(android.widget.SeekBar bar, int progress, boolean fromUser) {
                imgCustomMult = 1.0 + progress * 0.25;
                imgMultValTv.setText(fmtMult(imgCustomMult));
                if (fromUser) {
                    imgScaleKey = "custom";
                    prefs.edit().putFloat("img_custom_mult_125", (float) imgCustomMult).apply();
                    refreshImgScaleChips();
                }
            }
            @Override public void onStartTrackingTouch(android.widget.SeekBar bar) {}
            @Override public void onStopTrackingTouch(android.widget.SeekBar bar) {}
        });

        LinearLayout mRow = new LinearLayout(this);
        mRow.setOrientation(LinearLayout.HORIZONTAL);
        imgModelTv = tv(BUILTIN_MODELS[0][2], 12, TEXT, true);
        imgModelTv.setGravity(Gravity.CENTER_VERTICAL);
        imgModelTv.setPadding(dp(10), 0, dp(10), 0);
        imgModelTv.setBackground(chipDrawable(false));
        imgModelTv.setOnClickListener(v -> { if (!imgRunning) showModelSelectDialog(true); });
        mRow.addView(imgModelTv, new LinearLayout.LayoutParams(-1, dp(32)));
        addParamRow(pc, "模型", mRow);

        imgSharpRow = new LinearLayout(this);
        imgSharpRow.setOrientation(LinearLayout.HORIZONTAL);
        for (int i = 0; i < SHARP_NAMES.length; i++) {
            final int idx = i;
            TextView c = cleanChip(SHARP_NAMES[i], imgSharpIdx == i, v -> {
                imgSharpIdx = idx;
                prefs.edit().putInt("img_sharp_idx", imgSharpIdx).apply();
                refreshImgSharpChips();
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(5), 0, 0, 0);
            imgSharpRow.addView(c, lp);
        }
        addParamRow(pc, "锐度", imgSharpRow);
        imgShortEdge = prefs.getInt("img_short_edge_127", 0);
        imgShortRow = new LinearLayout(this); imgShortRow.setOrientation(LinearLayout.HORIZONTAL);
        String[] qLabels = {"原生", "720P", "1080P", "2K", "4K"};
        final int[] qVals = {0, 720, 1080, 1440, 2160};
        for (int i = 0; i < qVals.length; i++) {
            final int seVal = qVals[i];
            TextView c = cleanChip(qLabels[i], seVal == imgShortEdge, v -> {
                imgShortEdge = seVal;
                prefs.edit().putInt("img_short_edge_127", imgShortEdge).apply();
                refreshImgShortChips();
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(34), 1f);
            if (i > 0) lp.setMargins(dp(4), 0, 0, 0);
            imgShortRow.addView(c, lp);
        }
        addParamRow(pc, "画质", imgShortRow);
        refreshImgScaleChips();
        refreshImgSharpChips();
        refreshImgShortChips();
        root.addView(pc);

        imgStartBtn = mainBtn("开始图片超分");
        styleMainBtn(imgStartBtn, false, false);
        imgStartBtn.setOnClickListener(v -> startImgTask());
        root.addView(imgStartBtn);

        LinearLayout rc = cleanCard();
        imgStageTv = tv("待开始", 14, TEXT, true);
        rc.addView(imgStageTv);
        imgResultTv = tv("", 11, SUB, false);
        imgResultTv.setPadding(0, dp(4), 0, dp(6));
        rc.addView(imgResultTv);
        imgCompare = new CompareView(this);
        imgCompare.setLabels("原图", "AI 超分");
        imgCompare.setBackground(bg(Color.BLACK, 14, 0));
        imgCompare.setClipToOutline(true);
        rc.addView(imgCompare, new LinearLayout.LayoutParams(-1, dp(198)));
        LinearLayout.LayoutParams icbLp = new LinearLayout.LayoutParams(-1, -2);
        icbLp.setMargins(0, dp(6), 0, 0);
        rc.addView(buildCompareBar(imgCompare), icbLp);

        imgDoneRow = new LinearLayout(this);
        imgDoneRow.setOrientation(LinearLayout.HORIZONTAL);
        imgDoneRow.setVisibility(View.GONE);
        LinearLayout.LayoutParams dlp = new LinearLayout.LayoutParams(-1, -2);
        dlp.setMargins(0, dp(8), 0, 0);
        imgDoneRow.setLayoutParams(dlp);
        imgShareBtn = tv("分享 PNG", 12, TEXT, true);
        styleChip(imgShareBtn, false); imgShareBtn.setGravity(Gravity.CENTER);
        imgShareBtn.setOnClickListener(v -> { if (imgOutputMediaUri != null) shareOutput(imgOutputMediaUri, "image/png"); });
        imgDoneRow.addView(imgShareBtn, new LinearLayout.LayoutParams(-1, dp(36)));
        rc.addView(imgDoneRow);
        root.addView(rc, 2);
        return sv;
    }


    private void applyGlassSeeks(View v) {
        if (v instanceof android.widget.SeekBar) {
            GlassWidgets.styleSeekBar((android.widget.SeekBar) v, isNight);
        } else if (v instanceof android.widget.ProgressBar) {
            android.widget.ProgressBar pb = (android.widget.ProgressBar) v;
            pb.setProgressTintList(android.content.res.ColorStateList.valueOf(PRIMARY_BG));
            pb.setSecondaryProgressTintList(android.content.res.ColorStateList.valueOf(PRIMARY_BG));
            pb.setProgressBackgroundTintList(android.content.res.ColorStateList.valueOf(isNight ? 0x26FFFFFF : 0x18000000));
        } else if (v instanceof android.view.ViewGroup) {
            android.view.ViewGroup g = (android.view.ViewGroup) v;
            for (int i = 0; i < g.getChildCount(); i++) applyGlassSeeks(g.getChildAt(i));
        }
    }

    private void refreshImgScaleChips() {
        if (imgScaleRow != null) {
            String[] sKeys = {"2", "4", "custom", "native"};
            for (int i = 0; i < 4; i++) styleChip((TextView) imgScaleRow.getChildAt(i), imgScaleKey.equals(sKeys[i]) && imgShortEdge == 0);
        }
        refreshImgShortChips();
    }

    private void refreshImgShortChips() {
        if (imgShortRow == null) return;
        final int[] qVals = {0, 720, 1080, 1440, 2160};
        for (int i = 0; i < imgShortRow.getChildCount(); i++) {
            styleChip((TextView) imgShortRow.getChildAt(i), qVals[i] == imgShortEdge);
        }
    }

    private void refreshImgSharpChips() {
        if (imgSharpRow == null) return;
        for (int i = 0; i < imgSharpRow.getChildCount(); i++) {
            styleChip((TextView) imgSharpRow.getChildAt(i), imgSharpIdx == i);
        }
    }

    private void pickImage(boolean fileMode) {
        Intent i;
        if (fileMode) {
            i = new Intent(Intent.ACTION_GET_CONTENT); i.setType("image/*"); i.addCategory(Intent.CATEGORY_OPENABLE);
        } else if (android.os.Build.VERSION.SDK_INT >= 33) {
            // Android 13+ 官方 Photo Picker，打开更快、云相册体验更好
            i = new Intent(MediaStore.ACTION_PICK_IMAGES); i.setType("image/*");
        } else {
            // 旧系统回退到 GET_CONTENT，避免未申请 READ_MEDIA_IMAGES 权限时 ACTION_PICK 无法读取
            i = new Intent(Intent.ACTION_GET_CONTENT);
            i.setType("image/*");
            i.addCategory(Intent.CATEGORY_OPENABLE);
        }
        try { startActivityForResult(i, fileMode ? REQ_IMG_FILE : REQ_IMG_ALBUM); } catch (Exception e) { toast("未找到图片选择器"); }
    }

    /**
     * 后台线程一次性把所选图片落到沙盒私有目录，再从本地文件解码一次；
     * 彻底避免：1) 主线程解码大图卡死；2) 临时 Uri 权限失效后重进恢复失败；3) 推理时二次读取云相册。
     */
    private void adoptImageUri(final Uri uri) {
        try { getContentResolver().takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION); } catch (Exception ignored) {}
        final int seq = ++imgLoadSeq;
        imgLoading = true;
        imgStageTv.setText("正在读取图片…");
        imgResultTv.setText("正在后台导入并解码，请稍候");
        styleMainBtn(imgStartBtn, false, false);

        new Thread(() -> {
            File tmpFile = null;
            try {
                File dir = new File(getFilesDir(), "img_input");
                if (!dir.exists()) dir.mkdirs();
                String srcName = queryFileName(uri).toLowerCase();
                String ext = srcName.contains(".") ? srcName.substring(srcName.lastIndexOf('.') + 1) : "jpg";
                if (ext.length() > 5 || !ext.matches("[a-z0-9]+")) ext = "jpg";
                File dstFile = new File(dir, "last_image." + ext);
                tmpFile = new File(dir, ".import_" + System.currentTimeMillis() + ".tmp");
                try (InputStream in = getContentResolver().openInputStream(uri)) {
                    if (in == null) throw new Exception("无法打开所选文件");
                    try (java.io.FileOutputStream out = new java.io.FileOutputStream(tmpFile)) {
                        byte[] buf = new byte[64 * 1024];
                        int n;
                        while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
                    }
                }
                if (dstFile.exists() && !dstFile.delete()) throw new Exception("替换旧素材失败");
                if (!tmpFile.renameTo(dstFile)) {
                    try (InputStream in = new java.io.FileInputStream(tmpFile);
                         java.io.FileOutputStream out = new java.io.FileOutputStream(dstFile)) {
                        byte[] buf = new byte[64 * 1024]; int n;
                        while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
                    }
                }
                tmpFile.delete();
                tmpFile = null;
                Uri localUri = Uri.fromFile(dstFile);
                Bitmap b = ImageUpscaleProcessor.loadImageOnly(this, localUri);
                final Uri finalUri = localUri;
                runOnUiThread(() -> {
                    if (seq != imgLoadSeq || isFinishing() || isDestroyed()) return;
                    imgLoading = false;
                    imgUri = finalUri; imgOrigP = b; imgSrP = null; imgOutputMediaUri = null;
                    prefs.edit().putString("img_uri", finalUri.toString()).apply();
                    showImgPreview(b);
                    imgPreviewIv.setAlpha(0.35f);
                    imgPreviewIv.animate().alpha(1f).setDuration(240).start();
                    imgStageTv.setText("已就绪");
                    imgResultTv.setText("");
                    styleMainBtn(imgStartBtn, true, false);
                    imgDoneRow.setVisibility(View.GONE);
                });
            } catch (Throwable e) {
                if (tmpFile != null) tmpFile.delete();
                final String msg = e.getMessage() != null ? e.getMessage() : "仅支持图片";
                runOnUiThread(() -> {
                    if (seq != imgLoadSeq || isFinishing() || isDestroyed()) return;
                    imgLoading = false;
                    imgStageTv.setText(imgUri != null ? "已就绪" : "待开始");
                    imgResultTv.setText("");
                    styleMainBtn(imgStartBtn, imgUri != null && imgOrigP != null, false);
                    new AlertDialog.Builder(MainActivity.this).setTitle("无法处理该文件")
                            .setMessage(msg).setPositiveButton("知道了", null).show();
                });
            }
        }, "zhyrs-image-import").start();
    }

    private void showImgPreview(Bitmap b) {
        imgPlaceholder.setVisibility(View.GONE);
        imgPreviewIv.setVisibility(View.VISIBLE);
        imgPreviewIv.setImageBitmap(b);
        imgCompare.setImages(imgOrigP, imgSrP);
    }

    private void startImgTask() {
        if (imgRunning) { toast("正在超分中，请稍候"); return; }
        if (imgUri == null) { toast("请先选择图片"); return; }
        imgRunning = true;
        imgStartBtn.setText("正在超分…"); styleMainBtn(imgStartBtn, true, true);
        imgDoneRow.setVisibility(View.GONE);
        imgStageTv.setText("AI 模型推理放大中…");
        double mult = imgScaleKey.equals("custom") ? imgCustomMult : (imgScaleKey.equals("native") ? imgModelScale : Double.parseDouble(imgScaleKey));
        if (imgOrigP != null) {
            double estMP = (imgOrigP.getWidth() & ~1) * (imgOrigP.getHeight() & ~1) * mult * mult / 1e6;
            if (estMP > 12.0) imgResultTv.setText("提示：预计输出约 " + String.format(Locale.US, "%.0f", estMP) + "MP，大图超分耗时较长，建议保持前台运行");
        }
        if (imgShortEdge > 0) {
            int iw = imgOrigP != null ? imgOrigP.getWidth() : 0, ih = imgOrigP != null ? imgOrigP.getHeight() : 0;
            if (iw <= 0 || ih <= 0) {
                try (java.io.InputStream in = getContentResolver().openInputStream(imgUri)) {
                    android.graphics.BitmapFactory.Options bo = new android.graphics.BitmapFactory.Options();
                    bo.inJustDecodeBounds = true;
                    android.graphics.BitmapFactory.decodeStream(in, null, bo);
                    iw = bo.outWidth; ih = bo.outHeight;
                } catch (Exception ignored) {}
            }
            int md = Math.min(iw, ih);
            if (md > 0) {
                mult = (double) imgShortEdge / md;
                imgStageTv.setText("按 " + imgShortEdge + "P 短边超分中…");
            }
        }
        ImageUpscaleProcessor.DoneCallback cb = new ImageUpscaleProcessor.DoneCallback() {
            @Override public void onDone(Uri mediaUri, String filePath, Bitmap origP, Bitmap srP, int outW, int outH, double mb) {
                runOnUiThread(() -> {
                    imgRunning = false; imgSaved = true;
                    imgStartBtn.setText("开始图片超分"); styleMainBtn(imgStartBtn, true, false);
                    imgSrP = srP; imgOutputMediaUri = mediaUri;
                    imgCompare.setImages(origP != null ? origP : imgOrigP, srP);
                    imgStageTv.setText("图片超分完成");
                    imgResultTv.setText(outW + "×" + outH + " · " + String.format(Locale.US, "%.2f", mb) + " MB（无损 PNG，已存相册）");
                    imgDoneRow.setVisibility(View.VISIBLE);
                });
            }
            @Override public void onError(String msg) {
                runOnUiThread(() -> {
                    imgRunning = false;
                    imgStartBtn.setText("开始图片超分"); styleMainBtn(imgStartBtn, true, false);
                    imgStageTv.setText("图片超分失败"); imgResultTv.setText(msg);
                    new AlertDialog.Builder(MainActivity.this).setTitle("图片超分失败").setMessage(msg).setPositiveButton("知道了", null).show();
                });
            }
        };
        if (imgOrigP != null) ImageUpscaleProcessor.runWithBitmap(this, imgOrigP, imgModelId, imgModelScale, mult, VideoProcessor.forceCpu, SHARP_SOFT[imgSharpIdx], cb);
        else ImageUpscaleProcessor.run(this, imgUri, imgModelId, imgModelScale, mult, VideoProcessor.forceCpu, SHARP_SOFT[imgSharpIdx], cb);
    }

    // ==================== 第 3 页：设置 ====================

    private LinearLayout settingsMatTexts;
    private TextView setMatName, setMatInfo;
    private ImageView setMatIv;

    private View buildSettingsPage() {
        ScrollView sv = new ScrollView(this);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(0, 0, 0, dp(20));
        sv.addView(root);
        headerRow(root, "设置");

        // ZHYRS Pro（彩蛋解锁）
        LinearLayout pcPro = cleanCard();
        pcPro.addView(cardLabel("ZHYRS Pro"));
        proSubTv = tv(prefs.getBoolean("pro_unlocked", false) ? "已永久解锁 · 朋友内部价 ¥0（免费）" : "专业画质加速 · 至尊会员专属特权（大概）", 12, SUB, false);
        proSubTv.setPadding(0, 0, 0, dp(10));
        pcPro.addView(proSubTv);
        proBtn = new Button(this);
        proBtn.setAllCaps(false);
        proBtn.setText(prefs.getBoolean("pro_unlocked", false) ? "已解锁 Pro ✨" : "解锁 Pro");
        styleMainBtn(proBtn, true, false);
        attachPressAnim(proBtn);
        proBtn.setOnClickListener(v -> showProPrank());
        pcPro.addView(proBtn, new LinearLayout.LayoutParams(-1, dp(46)));
        root.addView(pcPro);

        // 推理模式
        LinearLayout c1 = cleanCard();
        c1.addView(cardLabel("推理模式"));
        LinearLayout r1 = new LinearLayout(this);
        r1.setOrientation(LinearLayout.HORIZONTAL);
        refreshInferenceChips(r1);
        c1.addView(r1);
        root.addView(c1);

        // 外观模式 + 玻璃模式
        LinearLayout c2 = cleanCard();
        c2.addView(cardLabel("外观模式"));
        LinearLayout r2 = new LinearLayout(this);
        r2.setOrientation(LinearLayout.HORIZONTAL);
        String[] aNames = {"跟随系统", "浅色", "深色"};
        int curA = prefs.getInt("appearance", 0);
        for (int i = 0; i < 3; i++) {
            final int am = i;
            TextView ch = cleanChip(aNames[i], curA == i, v -> {
                prefs.edit().putInt("appearance", am).apply();
                recreate();
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(6), 0, 0, 0);
            r2.addView(ch, lp);
        }
        c2.addView(r2);

        TextView gLabel = cardLabel("液态玻璃模式");
        LinearLayout.LayoutParams glLp = new LinearLayout.LayoutParams(-1, -2);
        glLp.setMargins(0, dp(10), 0, dp(4));
        gLabel.setLayoutParams(glLp);
        c2.addView(gLabel);
        LinearLayout r3 = new LinearLayout(this);
        r3.setOrientation(LinearLayout.HORIZONTAL);
        String[] gNames = {"标准玻璃", "省电模式", "扁平黑白"};
        int curG = prefs.getInt("glass_mode", 0);
        for (int i = 0; i < 3; i++) {
            final int gm = i;
            TextView ch = cleanChip(gNames[i], curG == i, v -> {
                prefs.edit().putInt("glass_mode", gm).apply();
                recreate();
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(6), 0, 0, 0);
            r3.addView(ch, lp);
        }
        c2.addView(r3);
        root.addView(c2);

        // 素材预览
        LinearLayout c3 = cleanCard();
        c3.addView(cardLabel("当前素材预览"));
        LinearLayout mr = new LinearLayout(this);
        mr.setOrientation(LinearLayout.HORIZONTAL);
        mr.setGravity(Gravity.CENTER_VERTICAL);
        setMatIv = new ImageView(this);
        setMatIv.setScaleType(ImageView.ScaleType.CENTER_CROP);
        setMatIv.setBackground(bg(CHIP_BG, 8, 0));
        LinearLayout.LayoutParams ilp = new LinearLayout.LayoutParams(dp(58), dp(44));
        ilp.setMargins(0, 0, dp(10), 0);
        setMatIv.setLayoutParams(ilp);
        mr.addView(setMatIv);
        settingsMatTexts = new LinearLayout(this);
        settingsMatTexts.setOrientation(LinearLayout.VERTICAL);
        setMatName = tv("暂无素材", 13, TEXT, true);
        setMatInfo = tv("在超分辨率页选择素材后可预览", 11, SUB, false);
        settingsMatTexts.addView(setMatName); settingsMatTexts.addView(setMatInfo);
        mr.addView(settingsMatTexts, new LinearLayout.LayoutParams(0, -2, 1f));
        c3.addView(mr);
        LinearLayout r4 = new LinearLayout(this);
        r4.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams r4lp = new LinearLayout.LayoutParams(-1, -2);
        r4lp.setMargins(0, dp(8), 0, 0);
        r4.setLayoutParams(r4lp);
        r4.addView(cleanChip("放大预览素材", false, v -> previewCurrentMaterial()), new LinearLayout.LayoutParams(0, dp(32), 1f));
        TextView go = cleanChip("去超分处理", true, v -> switchTab(0));
        LinearLayout.LayoutParams glp = new LinearLayout.LayoutParams(0, dp(32), 1f);
        glp.setMargins(dp(6), 0, 0, 0);
        r4.addView(go, glp);
        c3.addView(r4);
        root.addView(c3);
        return sv;
    }

    private void refreshInferenceChips(LinearLayout row) {
        row.removeAllViews();
        TextView a = cleanChip("硬件加速", !VideoProcessor.forceCpu, v -> setInference(false));
        TextView b = cleanChip("稳定 CPU", VideoProcessor.forceCpu, v -> setInference(true));
        a.setLayoutParams(new LinearLayout.LayoutParams(0, dp(32), 1f));
        LinearLayout.LayoutParams blp = new LinearLayout.LayoutParams(0, dp(32), 1f);
        blp.setMargins(dp(6), 0, 0, 0); b.setLayoutParams(blp);
        row.addView(a); row.addView(b);
    }

    private void setInference(boolean cpu) {
        VideoProcessor.forceCpu = cpu;
        prefs.edit().putBoolean("force_cpu", cpu).apply();
        recreate();
    }

    private void refreshSettingsMaterialPreview() {
        if (setMatName == null) return;
        setMatName.setText(srVideoUri != null || srDirectFile != null ? srNameTv.getText().toString() : "暂无素材");
        setMatInfo.setText(srVideoUri != null || srDirectFile != null ? srDetailTv.getText().toString() : "在超分辨率页选择素材后可预览");
        if (prevOrig != null) setMatIv.setImageBitmap(prevOrig);
    }

    // ==================== 状态恢复与工具 ====================

    private void restoreSavedState() {
        // 恢复模型与分辨率倍率时长设置
        String savedModel = prefs.getString("last_model_base", BUILTIN_MODELS[0][0]);
        modelIndex = 0;
        for (int i = 0; i < modelItems.size(); i++) if (modelItems.get(i)[0].equals(savedModel)) modelIndex = i;
        modelScale = Integer.parseInt(modelItems.get(modelIndex)[1]);
        srModelTv.setText(modelItems.get(modelIndex)[2]);

        srResIdx = Math.max(0, Math.min(RES_SHORT_EDGES.length - 1, prefs.getInt("last_res_idx", 1)));
        srDurIdx = Math.max(0, Math.min(3, prefs.getInt("last_dur_idx", 0)));
        if (!prefs.getBoolean("defaults_migrated_124", false)) {
            srDurIdx = 0;
            srShortEdge = 1080;
            srLastSeekSE = 1080;
            srScaleChoice = "auto";
            prefs.edit().putBoolean("defaults_migrated_124", true).putInt("last_dur_idx", 0).putInt("sr_short_edge_124", 1080).apply();
        } else {
            srShortEdge = prefs.getInt("sr_short_edge_124", RES_SHORT_EDGES[srResIdx]);
            if (srShortEdge > 0) srLastSeekSE = srShortEdge;
        }
        syncResSeekBar();
        if (!prefs.getBoolean("defaults_migrated_125", false)) {
            String curImg = prefs.getString("img_model_base", null);
            SharedPreferences.Editor e = prefs.edit().putBoolean("defaults_migrated_125", true).putInt("int_model_profile", 1);
            if (curImg == null || curImg.equals("realesr-general-x4v3")) e.putString("img_model_base", "realesrgan-x4plus");
            e.apply();
        }
        intModelIdx = Math.max(0, Math.min(2, prefs.getInt("int_model_profile", 1)));
        intMotionStrength = Math.max(0, Math.min(1.5, prefs.getInt("int_motion_pct", 100) / 100.0));
        imgCustomMult = Math.max(1.0, Math.min(4.0, prefs.getFloat("img_custom_mult_125", 1.5f)));
        if (intMotionSeek != null) intMotionSeek.setProgress((int) Math.round(intMotionStrength * 10));
        if (intMotionValTv != null) intMotionValTv.setText((int) Math.round(intMotionStrength * 100) + "%");
        if (imgMultSeek != null) imgMultSeek.setProgress((int) Math.round((imgCustomMult - 1.0) * 4));
        if (imgMultValTv != null) imgMultValTv.setText(fmtMult(imgCustomMult));
        srSharpIdx = Math.max(0, Math.min(2, prefs.getInt("sr_sharp_idx", 1)));
        imgSharpIdx = Math.max(0, Math.min(2, prefs.getInt("img_sharp_idx", 1)));
        refreshSrChips();
        refreshImgSharpChips();

        imgModelId = prefs.getString("img_model_base", "realesrgan-x4plus");
        for (String[] m : modelItems) if (m[0].equals(imgModelId)) { imgModelScale = Integer.parseInt(m[1]); imgModelTv.setText(m[2]); }

        // 恢复超分上次视频
        String sLocal = prefs.getString("last_sr_local_path", null);
        boolean srRestored = false;
        if (sLocal != null) {
            File lf = new File(sLocal);
            if (lf.exists() && lf.length() > 0) {
                srDirectFile = lf; srVideoUri = null;
                loadSrInfoAndThumb(null);
                srRestored = true;
            }
        }
        String sUri = prefs.getString("last_video_uri", null);
        if (!srRestored && sUri != null) {
            try { adoptSrUriSilent(Uri.parse(sUri)); } catch (Exception ignored) {}
        }
        // 恢复补帧上次视频：优先本地持久副本
        String iLocal = prefs.getString("interp_local_path", null);
        boolean intRestored = false;
        if (iLocal != null) {
            File lf = new File(iLocal);
            if (lf.exists() && lf.length() > 0) {
                intDirectFile = lf; intVideoUri = null; intName = lf.getName();
                readInterpMeta(lf.getAbsolutePath());
                intRestored = true;
            }
        }
        if (!intRestored) {
            String iUri = prefs.getString("interp_uri", null);
            if (iUri != null) {
                try {
                    Uri u = Uri.parse(iUri);
                    intVideoUri = u; intName = "视频素材";
                    readInterpMeta(u);
                } catch (Exception ignored) {}
            }
        }
        // 恢复图片上次素材
        String imUri = prefs.getString("img_uri", null);
        if (imUri != null) {
            try {
                Uri u = Uri.parse(imUri);
                new Thread(() -> {
                    try {
                        Bitmap b = ImageUpscaleProcessor.loadImageOnly(this, u);
                        runOnUiThread(() -> { if (imgUri == null) { imgUri = u; imgOrigP = b; showImgPreview(b); imgStageTv.setText("已就绪"); } });
                    } catch (Exception ignored) {}
                }).start();
            } catch (Exception ignored) {}
        }
    }

    private void adoptSrUriSilent(Uri u) {
        srVideoUri = u; srDirectFile = null;
        loadSrInfoAndThumb(null);
    }

    private void startImportZip(Uri uri) {
        if (importingModel) return;
        importingModel = true;
        toast("正在导入并验证外部模型，请稍候…");
        new Thread(() -> {
            try {
                CustomModelStore.Record rec = CustomModelStore.importFromZip(this, uri);
                runOnUiThread(() -> {
                    importingModel = false;
                    loadModelItems();
                    for (int i = 0; i < modelItems.size(); i++) {
                        if (modelItems.get(i)[0].equals("custom:" + rec.id)) { modelIndex = i; modelScale = rec.scale; break; }
                    }
                    srModelTv.setText(modelItems.get(modelIndex)[2]);
                    updateSrEstText();
                    toast("模型导入成功：" + rec.title);
                    android.util.Log.i("VideoSR_Test", "IMPORT_OK id=" + rec.id + " scale=" + rec.scale);
                });
            } catch (Throwable e) {
                runOnUiThread(() -> {
                    importingModel = false;
                    android.util.Log.i("VideoSR_Test", "IMPORT_FAIL " + e.getMessage());
                    new AlertDialog.Builder(MainActivity.this).setTitle("模型导入失败").setMessage(e.getMessage()).setPositiveButton("知道了", null).show();
                });
            }
        }).start();
    }

    private String queryName(Uri uri) {
        String s = queryFileName(uri);
        if (s.isEmpty()) return "video";
        srDisplayBase = s.replaceAll("\\.[^.]+$", "");
        return s;
    }

    /** 纯查询文件名（不修改 srDisplayBase），供后台线程或图片选择器安全调用 */
    private String queryFileName(Uri uri) {
        try (android.database.Cursor c = getContentResolver().query(uri, new String[]{MediaStore.MediaColumns.DISPLAY_NAME}, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                String s = c.getString(0);
                if (s != null) return s;
            }
        } catch (Exception ignored) {}
        return uri.getLastPathSegment() != null ? uri.getLastPathSegment() : "";
    }

    private void toast(String m) {
        if (m != null) Toast.makeText(this, m, Toast.LENGTH_SHORT).show();
    }

    // ==================== 测试 intent 支持（adb 自测） ====================

    private boolean intentHasTest(Intent intent) {
        return intent != null && (intent.getStringExtra("testVideoPath") != null || intent.getStringExtra("testImagePath") != null || intent.getStringExtra("importModelZipPath") != null);
    }

    private void handleIntentExtras(Intent intent) {
        if (intent == null) return;
        String comboPath = intent.getStringExtra("testComboPath");
        if (comboPath != null) {
            if (intent.hasExtra("comboShortEdge")) comboShortEdge = intent.getIntExtra("comboShortEdge", 720);
            if (intent.hasExtra("comboTargetFps")) { comboTargetFps = intent.getIntExtra("comboTargetFps", 60); comboFpsMode = "fps"; }
            if (intent.hasExtra("comboFactor")) { comboFactor = intent.getIntExtra("comboFactor", 2); comboFpsMode = "mult"; }
            if (intent.hasExtra("comboDur")) { double cd = intent.getDoubleExtra("comboDur", 0); comboDurIdx = Math.abs(cd - 3) < 0.1 ? 0 : (Math.abs(cd - 5) < 0.1 ? 1 : (Math.abs(cd - 10) < 0.1 ? 2 : 3)); }
            if (comboShortEdge == 0 && intent.hasExtra("comboNative")) comboShortEdge = 0;
            final double testCDur = intent.getDoubleExtra("comboDur", -1);
            switchTab(3);
            adoptComboDirectFile(new File(comboPath));
            if (comboModelTv != null) {
                comboModelTv.setText(plainModelTitleForBase(comboModelBase, comboModelTitle));
            }
            refreshComboChips(); updateComboFpsLabel();
            new android.os.Handler(getMainLooper()).postDelayed(() -> startComboTask(testCDur), 900);
        }
        String zip = intent.getStringExtra("importModelZipPath");
        if (zip != null) startImportZip(Uri.fromFile(new File(zip)));

        String mb = intent.getStringExtra("modelBase");
        if (mb != null) {
            loadModelItems();
            for (int i = 0; i < modelItems.size(); i++) {
                if (modelItems.get(i)[0].equals(mb)) { modelIndex = i; modelScale = Integer.parseInt(modelItems.get(i)[1]); srModelTv.setText(modelItems.get(i)[2]); break; }
            }
        }
        if (intent.hasExtra("targetShortEdge")) {
            int se = intent.getIntExtra("targetShortEdge", 1080);
            srShortEdge = se;
            if (se > 0) srLastSeekSE = se;
            for (int i = 0; i < RES_SHORT_EDGES.length; i++) if (RES_SHORT_EDGES[i] == se) srResIdx = i;
            srScaleChoice = "auto"; syncResSeekBar(); refreshSrChips(); updateSrEstText();
        }
        if (intent.hasExtra("maxDuration")) {
            testOverrideDur = intent.getDoubleExtra("maxDuration", 0);
        }
        String tvPath = intent.getStringExtra("testVideoPath");
        if (tvPath != null) {
            srDirectFile = new File(tvPath); srVideoUri = null;
            srNameTv.setText(srDirectFile.getName()); srDetailTv.setText("本地测试素材");
            int offW = 320, offH = 180;
            try (MediaMetadataRetriever mmr = new MediaMetadataRetriever()) {
                mmr.setDataSource(tvPath);
                offW = Integer.parseInt(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH));
                offH = Integer.parseInt(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT));
                Bitmap t = mmr.getFrameAtTime(50000);
                if (t != null) { srThumbIv.setImageBitmap(t); srThumbIv.setVisibility(View.VISIBLE); prevOrig = t; refreshSrCompare(); }
            } catch (Exception ignored) {}
            srSrcW = offW; srSrcH = offH; updateSrEstText();
            srDisplayBase = tvPath.substring(tvPath.lastIndexOf('/') + 1).replaceAll("\\.[^.]+$", "");
            switchTab(intent.getIntExtra("tab", 0));
            if (intent.getBooleanExtra("autoStart", true)) new android.os.Handler(getMainLooper()).postDelayed(this::startSRTask, 700);
        }
        String intPath = intent.getStringExtra("testInterpPath");
        if (intPath != null) {
            if (intent.hasExtra("intMode")) intFpsMode = intent.getStringExtra("intMode");
            if (intent.hasExtra("intTargetFps")) intTargetFps = intent.getIntExtra("intTargetFps", 120);
            if (intent.hasExtra("intShortEdge")) intShortEdge = intent.getIntExtra("intShortEdge", 0);
            refreshIntFpsVisibility();
            updateIntFpsLabel();
            if (intent.hasExtra("intMode")) { intFpsMode = intent.getStringExtra("intMode"); prefs.edit().putString("int_fps_mode", intFpsMode).apply(); }
            if (intent.hasExtra("intTargetFps")) { intTargetFps = intent.getIntExtra("intTargetFps", 120); prefs.edit().putInt("int_target_fps", intTargetFps).apply(); }
            if (intent.hasExtra("intShortEdge")) { intShortEdge = intent.getIntExtra("intShortEdge", 0); prefs.edit().putInt("int_short_edge", intShortEdge).apply(); }
            if (intent.hasExtra("intDurIdx")) { intDurIdx = intent.getIntExtra("intDurIdx", 1); prefs.edit().putInt("int_dur_idx", intDurIdx).apply(); }
            adoptInterpDirectFile(new File(intPath));
            if (intent.hasExtra("selftestOut")) selftestOutPath = intent.getStringExtra("selftestOut");
            intFactor = Math.max(2, intent.getIntExtra("factor", 2)); refreshIntChips(); updateIntFpsLabel();
            switchTab(1);
            new android.os.Handler(getMainLooper()).postDelayed(this::startInterpTask, 600);
        }
        String imgPath = intent.getStringExtra("testImagePath");
        if (imgPath != null) {
            switchTab(2);
            // 将文件路径转成可解码 Uri 走统一严格图片校验
            int seqBefore = imgLoadSeq;
            adoptImageUri(Uri.fromFile(new File(imgPath)));
            final double reqMult = intent.hasExtra("scale") ? intent.getIntExtra("scale", 2) : -1;
            final int reqSE = intent.getIntExtra("imgShortEdge", 0);
            android.os.Handler hh = new android.os.Handler(getMainLooper());
            hh.postDelayed(new Runnable() {
                @Override public void run() {
                    if (imgLoading && imgLoadSeq != seqBefore + 0) { hh.postDelayed(this, 250); return; }
                    if (imgLoading) { hh.postDelayed(this, 250); return; }
                    if (reqMult > 0) { imgScaleKey = String.valueOf((int) reqMult); imgShortEdge = 0; }
                    if (reqSE > 0) { imgShortEdge = reqSE; }
                    refreshImgScaleChips();
                    startImgTask();
                }
            }, 600);
        }
    }

    private void showProPrank() {
        final android.app.AlertDialog dlg = new android.app.AlertDialog.Builder(this)
                .setTitle("开通 ZHYRS Pro")
                .setMessage("至尊特权：\n· 超分画质肉眼可见地变强\n· 补帧丝滑到隔壁小孩馋哭\n· 专属尊贵感（心理作用为主）\n\n原价 ¥648.00/年，今日老板不在限时特价 ¥0.00！")
                .setNegativeButton("再看看", null)
                .setPositiveButton("立即开通（¥0）", (d, w) -> runProCheckoutAnimation()).create();
        dlg.show();
    }

    private void runProCheckoutAnimation() {
        final android.app.AlertDialog.Builder b = new android.app.AlertDialog.Builder(this);
        b.setTitle("正在安全支付…");
        b.setCancelable(false);
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(22), dp(8), dp(22), dp(4));
        final TextView st = tv("正在连接收银台…", 14, TEXT, false);
        st.setPadding(0, 0, 0, dp(14));
        final ProgressBar pb = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        pb.setMax(100); pb.setProgress(5);
        box.addView(st); box.addView(pb, new LinearLayout.LayoutParams(-1, dp(8)));
        b.setView(box);
        b.setPositiveButton("关闭", null);
        final android.app.AlertDialog pd = b.create();
        pd.show();
        if (pd.getButton(android.app.AlertDialog.BUTTON_POSITIVE) != null) pd.getButton(android.app.AlertDialog.BUTTON_POSITIVE).setVisibility(View.GONE);
        final android.os.Handler h = new android.os.Handler(android.os.Looper.getMainLooper());
        final int[] step = {0};
        final String[] msgs = {"正在连接收银台…", "正在核对你的钱包余额…", "余额查询结果：¥0.00", "正在尝试刷老板的脸…", "刷脸失败，老板正在开会…"};
        Runnable tick = new Runnable() {
            @Override public void run() {
                if (step[0] < msgs.length) {
                    st.setText(msgs[step[0]]);
                    pb.setProgress(15 + step[0] * 20);
                    step[0]++;
                    h.postDelayed(this, 460);
                } else {
                    // 揭晓玩笑并立即自动解锁
                    unlockProNow();
                    pd.dismiss();
                    new android.app.AlertDialog.Builder(MainActivity.this)
                            .setTitle("😜 哈哈，骗你的！")
                            .setMessage("其实根本不用付钱，PRO 已经悄悄帮你自动解锁啦！\n\n软件名也已升级为 ZHYRsPro，尽情白嫖吧 ✨")
                            .setPositiveButton("老板大气！", null)
                            .show();
                }
            }
        };
        h.postDelayed(tick, 200);
    }

    private void unlockProNow() {
        prefs.edit().putBoolean("pro_unlocked", true).apply();
        for (TextView tv : brandTvs) tv.setText("ZHYRsPro");
        if (proBtn != null) { proBtn.setText("已解锁 Pro ✨"); styleMainBtn(proBtn, true, false); }
        if (proSubTv != null) proSubTv.setText("已永久解锁 · 朋友内部价 ¥0（免费）");
        toast("已自动解锁 Pro，软件名变为 ZHYRsPro");
    }


    // ==================== 预览框底部对比控制条（画面内零遮挡） ====================

    private LinearLayout buildCompareBar(final CompareView cv) {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setBackground(chipDrawable(false));
        box.setPadding(dp(8), dp(6), dp(8), dp(7));

        LinearLayout bar = new LinearLayout(this);
        bar.setOrientation(LinearLayout.HORIZONTAL);
        bar.setGravity(Gravity.CENTER_VERTICAL);
        TextView lbl = tv("对比", 11, SUB, false);
        if (!cv.isSingleMode()) bar.addView(lbl, new LinearLayout.LayoutParams(dp(30), dp(28)));

        final View[] trackHolder = new View[1];
        View track = new View(this) {
            float pos = cv.getDividerRatio();
            @Override protected void onDraw(android.graphics.Canvas c) {
                super.onDraw(c);
                Object tg = getTag();
                float cur = (tg instanceof Float) ? (Float) tg : pos;
                android.graphics.Paint p = new android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG);
                p.setColor(isNight ? 0x33FFFFFF : 0x22000000);
                c.drawRoundRect(new android.graphics.RectF(0, dp(5), getWidth(), getHeight() - dp(5)), dp(3), dp(3), p);
                float kx = getWidth() * cur;
                p.setColor(TEXT);
                c.drawRoundRect(new android.graphics.RectF(0, dp(5), kx, getHeight() - dp(5)), dp(3), dp(3), p);
                p.setColor(isNight ? Color.WHITE : Color.BLACK);
                p.setShadowLayer(dp(2), 0, 0, Color.argb(50, 0, 0, 0));
                c.drawCircle(kx, getHeight() / 2f, dp(9), p);
            }
        };
        track.setTag(cv.getDividerRatio());
        trackHolder[0] = track;
        track.setOnTouchListener((v, e) -> {
            float rel = Math.max(0.03f, Math.min(0.97f, e.getX() / Math.max(1, v.getWidth())));
            v.setTag(rel);
            v.invalidate();
            if (cv.isSingleMode()) return true;
            cv.setDividerRatio(rel);
            return true;
        });
        final TextView posTv = tv(Math.round(cv.getDividerRatio() * 100) + "%", 11, SUB, false);
        posTv.setGravity(Gravity.CENTER);
        if (!cv.isSingleMode()) {
            LinearLayout.LayoutParams tlp = new LinearLayout.LayoutParams(0, dp(28), 1f);
            tlp.setMargins(dp(6), 0, dp(6), 0);
            bar.addView(track, tlp);
            bar.addView(posTv, new LinearLayout.LayoutParams(dp(32), dp(28)));
        } else {
            TextView hintTv = tv("放大后单指拖动调位置", 10, SUB, false);
            LinearLayout.LayoutParams hlp = new LinearLayout.LayoutParams(0, dp(28), 1f);
            hlp.setMargins(dp(6), 0, dp(6), 0);
            bar.addView(hintTv, hlp);
        }

        TextView minus = cleanChip("−", false, v -> cv.stepZoomBy(-0.5f));
        LinearLayout.LayoutParams mlp = new LinearLayout.LayoutParams(dp(28), dp(28));
        mlp.setMargins(dp(4), 0, 0, 0);
        bar.addView(minus, mlp);
        final TextView zoomTv = tv("100%", 11, TEXT, true);
        zoomTv.setGravity(Gravity.CENTER);
        bar.addView(zoomTv, new LinearLayout.LayoutParams(dp(38), dp(28)));
        TextView plus = cleanChip("+", false, v -> cv.stepZoomBy(0.5f));
        LinearLayout.LayoutParams plp = new LinearLayout.LayoutParams(dp(28), dp(28));
        plp.setMargins(dp(4), 0, dp(4), 0);
        bar.addView(plus, plp);
        TextView reset = cleanChip("↺", false, v -> cv.resetCompare());
        LinearLayout.LayoutParams rlp = new LinearLayout.LayoutParams(dp(28), dp(28));
        rlp.setMargins(dp(4), 0, 0, 0);
        bar.addView(reset, rlp);
        box.addView(bar, new LinearLayout.LayoutParams(-1, dp(28)));

        // 第二行：快捷倍率 1× / 2× / 4× / 8× + 回中
        LinearLayout row2 = new LinearLayout(this);
        row2.setOrientation(LinearLayout.HORIZONTAL);
        row2.setGravity(Gravity.CENTER_VERTICAL);
        TextView zlbl = tv("倍率", 10, SUB, false);
        LinearLayout.LayoutParams zlp = new LinearLayout.LayoutParams(dp(30), dp(28));
        row2.addView(zlbl, zlp);

        final float[] presets = {1f, 2f, 4f, 8f};
        final String[] pnames = {"1×", "2×", "4×", "8×"};
        final TextView[] pchips = new TextView[4];
        final boolean[] lastSel = {true, false, false, false};
        for (int i = 0; i < 4; i++) {
            final float pv = presets[i];
            TextView chip = cleanChip(pnames[i], Math.abs(cv.getScale() - pv) < 0.06f, v -> cv.setZoomScale(pv));
            styleChip(chip, Math.abs(cv.getScale() - pv) < 0.06f);
            pchips[i] = chip;
            LinearLayout.LayoutParams clp = new LinearLayout.LayoutParams(0, dp(28), 1f);
            clp.setMargins(dp(4), 0, 0, 0);
            row2.addView(chip, clp);
        }
        TextView recenter = cleanChip("回中", false, v -> cv.recenterPosition());
        LinearLayout.LayoutParams rclp = new LinearLayout.LayoutParams(dp(52), dp(28));
        rclp.setMargins(dp(8), 0, 0, 0);
        row2.addView(recenter, rclp);
        LinearLayout.LayoutParams r2lp = new LinearLayout.LayoutParams(-1, dp(28));
        r2lp.setMargins(0, dp(5), 0, 0);
        box.addView(row2, r2lp);

        cv.setOnCompareChangeListener((divider, scale) -> runOnUiThread(() -> {
            posTv.setText(Math.round(divider * 100) + "%");
            zoomTv.setText(Math.round(scale * 100) + "%");
            trackHolder[0].setTag(divider);
            trackHolder[0].invalidate();
            for (int i = 0; i < 4; i++) {
                boolean sel = Math.abs(scale - presets[i]) < 0.06f;
                if (lastSel[i] != sel) { lastSel[i] = sel; styleChip(pchips[i], sel); }
            }
        }));
        return box;
    }

    // ==================== 底部菜单栏长按液态玻璃滑动（兼容点按与直接横滑） ====================

    private void setupBottomNavGlassDrag(final FrameLayout tabFrame) {
        final float touchSlop = android.view.ViewConfiguration.get(this).getScaledTouchSlop();
        final float[] downXY = new float[2];

        tabFrame.setOnTouchListener((v, ev) -> {
            int action = ev.getActionMasked();
            int tw = tabRow != null ? tabRow.getWidth() : 0;
            int single = tw > dp(12) ? (tw - dp(12)) / TAB_COUNT : 1;
            float fingerX = ev.getX();
            float minCX = dp(6) + single * 0.5f;
            float maxCX = tw - dp(6) - single * 0.5f;
            float cx = Math.max(minCX, Math.min(maxCX, fingerX));

            if (action == android.view.MotionEvent.ACTION_DOWN) {
                pillDragging = false;
                pillLongPressFired = false;
                downXY[0] = fingerX; downXY[1] = ev.getY();
                if (pillLongPressTask != null) tabFrame.removeCallbacks(pillLongPressTask);
                final float lpCx = cx;
                pillLongPressTask = () -> {
                    if (!pillDragging) {
                        pillLongPressFired = true;
                        pillBoostTarget = 1.30f;
                        tabFrame.performHapticFeedback(android.view.HapticFeedbackConstants.LONG_PRESS);
                        updateTabHighlightDuringDrag(Math.max(0, Math.min(TAB_COUNT - 1, (int) Math.round((lpCx - dp(6)) / Math.max(1, single) - 0.5f))));
                        pillMoveTarget(lpCx);
                    }
                };
                tabFrame.postDelayed(pillLongPressTask, 240);
                return true;
            } else if (action == android.view.MotionEvent.ACTION_MOVE) {
                float dx = Math.abs(fingerX - downXY[0]);
                if (!pillDragging && dx > touchSlop) {
                    pillDragging = true;
                    if (pillLongPressTask != null) tabFrame.removeCallbacks(pillLongPressTask);
                    if (!pillLongPressFired) pillBoostTarget = 1.10f;
                    tabFrame.performHapticFeedback(android.view.HapticFeedbackConstants.CLOCK_TICK);
                }
                if (pillDragging) {
                    pillMoveTarget(cx);
                    int idx = Math.max(0, Math.min(TAB_COUNT - 1, (int) Math.round((cx - dp(6)) / Math.max(1, single) - 0.5f)));
                    if (idx != currentTab) {
                        updateTabHighlightDuringDrag(idx);
                    }
                } else if (pillLongPressFired) {
                    pillMoveTarget(cx);
                }
                return true;
            } else if (action == android.view.MotionEvent.ACTION_UP || action == android.view.MotionEvent.ACTION_CANCEL) {
                boolean wasDrag = pillDragging || pillLongPressFired;
                pillDragging = false;
                pillLongPressFired = false;
                pillBoostTarget = 1f;
                if (pillBoost > 1.02f) pillBoostV = Math.min(pillBoostV, -(pillBoost - 1f) * 11f);
                if (pillLongPressTask != null) { tabFrame.removeCallbacks(pillLongPressTask); pillLongPressTask = null; }
                int idx = currentTab;
                if (action == android.view.MotionEvent.ACTION_UP && wasDrag) {
                    idx = Math.max(0, Math.min(TAB_COUNT - 1, (int) Math.round((cx - dp(6)) / Math.max(1, single) - 0.5f)));
                    tabFrame.performHapticFeedback(android.view.HapticFeedbackConstants.VIRTUAL_KEY);
                } else if (action == android.view.MotionEvent.ACTION_UP) {
                    idx = Math.max(0, Math.min(TAB_COUNT - 1, (int) ((fingerX - dp(6)) / Math.max(1, single))));
                } else {
                    // 取消时恢复当前选中页高亮并让气泡回原位
                    for (int i = 0; i < TAB_COUNT; i++) styleTabItem(i, i == currentTab);
                }
                switchTab(idx, true);
                if (!pillAnimating && (Math.abs(pillBoost - 1f) > 0.001f || Math.abs(pillBoostV) > 0.002f)) {
                    pillAnimating = true;
                    pillLastNs = System.nanoTime();
                    android.view.Choreographer.getInstance().postFrameCallback(pillFrameCb);
                }
                return true;
            }
            return true;
        });
    }

    private void updateTabHighlightDuringDrag(int idx) {
        // 只更新底栏文字高亮，不提前硬切页面，也不改写 currentTab，保证松手时执行完整平滑切换
        for (int i = 0; i < TAB_COUNT; i++) {
            styleTabItem(i, i == idx);
        }
        // 记录预览高亮索引，仅在松手未切换页面时恢复
        tabFrameHighlightIdx = idx;
    }

    private int tabFrameHighlightIdx = -1;

    // ==================== 底栏双边缘弹簧物理引擎（与 iOS/macOS 参数同源） ====================
    private void updatePillDynamicTargets() {
        float curC = (pillCurL + pillCurR) * 0.5f;
        float rem = Math.abs(pillTargetCenter - curC);
        float dynW = Math.min(pillBaseW * 2.8f, pillBaseW + rem * 0.66f);
        pillTgtL = pillTargetCenter - dynW * 0.5f;
        pillTgtR = pillTargetCenter + dynW * 0.5f;
    }

    private final android.view.Choreographer.FrameCallback pillFrameCb = new android.view.Choreographer.FrameCallback() {
        @Override public void doFrame(long frameTimeNanos) {
            if (!pillAnimating) return;
            float dt = (frameTimeNanos - pillLastNs) / 1e9f;
            pillLastNs = frameTimeNanos;
            if (dt <= 0f) dt = 1f / 60f;
            if (dt > 0.033f) dt = 0.033f;
            float h = dt / 4f;
            for (int i = 0; i < 4; i++) {
                updatePillDynamicTargets();
                boolean movingRight = pillTargetCenter - (pillCurL + pillCurR) * 0.5f >= 0f;
                float kL = movingRight ? 320f : 480f, cL = movingRight ? 21f : 34f;
                float kR = movingRight ? 480f : 320f, cR = movingRight ? 34f : 21f;
                pillVL += (-kL * (pillCurL - pillTgtL) - cL * pillVL) * h;
                pillCurL += pillVL * h;
                pillVR += (-kR * (pillCurR - pillTgtR) - cR * pillVR) * h;
                pillCurR += pillVR * h;
                pillBoostV += (-340f * (pillBoost - pillBoostTarget) - 14.5f * pillBoostV) * h;
                pillBoost += pillBoostV * h;
            }
            float minW = pillBaseW * 0.56f;
            if (pillCurR - pillCurL < minW) {
                float mid = (pillCurL + pillCurR) * 0.5f;
                pillCurL = mid - minW * 0.5f; pillCurR = mid + minW * 0.5f;
            }
            applyPillBounds();
            float curC = (pillCurL + pillCurR) * 0.5f;
            if (Math.abs(pillTargetCenter - curC) < 0.22f && Math.abs((pillCurR - pillCurL) - pillBaseW) < 0.3f
                    && Math.abs(pillVL) < 6f && Math.abs(pillVR) < 6f
                    && Math.abs(pillBoost - pillBoostTarget) < 0.0015f && Math.abs(pillBoostV) < 0.01f) {
                pillCurL = pillTargetCenter - pillBaseW * 0.5f;
                pillCurR = pillTargetCenter + pillBaseW * 0.5f;
                pillVL = 0f; pillVR = 0f;
                pillBoost = pillBoostTarget; pillBoostV = 0f;
                applyPillBounds();
                pillAnimating = false;
                android.view.Choreographer.getInstance().removeFrameCallback(pillFrameCb);
            } else {
                android.view.Choreographer.getInstance().postFrameCallback(this);
            }
        }
    };

    private void applyPillBounds() {
        if (tabPill == null) return;
        int pw = tabPill.getWidth();
        int tw = tabRow != null ? tabRow.getWidth() : 0;
        if (pw <= 0 || tw <= 0) return;
        float w = Math.max(pw * 0.56f, pillCurR - pillCurL);
        float c = (pillCurL + pillCurR) * 0.5f;
        float minBound = dp(4), maxBound = tw - dp(4);
        c = Math.max(minBound + w * 0.5f, Math.min(maxBound - w * 0.5f, c));
        float ratio = Math.max(0.66f, Math.min(1.5f, w / pw));
        float sy = Math.max(0.88f, Math.min(1.05f, 1f / (float) Math.sqrt(ratio)));
        tabPill.setPivotX(pw * 0.5f);
        tabPill.setPivotY(tabPill.getHeight() * 0.5f);
        if (tabPill.getBackground() instanceof GlassWidgets.GlassLensDrawable) {
            ((GlassWidgets.GlassLensDrawable) tabPill.getBackground()).setBoost(pillBoost);
        }
        tabPill.setScaleX((w / pw) * pillBoost);
        tabPill.setScaleY(sy * pillBoost);
        tabPill.setTranslationX(c - (tabPill.getLeft() + pw * 0.5f));
    }

    private void pillPlaceImmediate(float centerX) {
        android.view.Choreographer.getInstance().removeFrameCallback(pillFrameCb);
        pillAnimating = false;
        int tw = tabRow != null ? tabRow.getWidth() : 0;
        int single = tw > dp(12) ? (tw - dp(12)) / TAB_COUNT : 60;
        float w = Math.max(dp(20), single);
        pillBaseW = w;
        pillTargetCenter = centerX;
        pillCurL = centerX - w * 0.5f; pillCurR = centerX + w * 0.5f;
        pillTgtL = pillCurL; pillTgtR = pillCurR;
        pillVL = 0f; pillVR = 0f;
        pillPlaced = true;
        applyPillBounds();
    }

    private void pillMoveTarget(float centerX) {
        int tw = tabRow != null ? tabRow.getWidth() : 0;
        int single = tw > dp(12) ? (tw - dp(12)) / TAB_COUNT : 60;
        float w = Math.max(dp(20), single);
        pillBaseW = w;
        pillTargetCenter = centerX;
        updatePillDynamicTargets();
        pillPlaced = true;
        if (!pillAnimating) {
            pillAnimating = true;
            pillLastNs = System.nanoTime();
            android.view.Choreographer.getInstance().postFrameCallback(pillFrameCb);
        }
    }

    // ==================== 第 3 页：一键补帧超分 ====================

    private String comboModelBase = "realesr-general-x4v3";
    private File comboDirectFile = null;
    private Uri comboVideoUri = null;
    private int comboModelScale = 4;
    private String comboModelTitle = "通用高清（首选）";
    private android.widget.SeekBar comboFpsSeek, comboMotionSeek;
    private LinearLayout comboMultWrap, comboFpsWrap;
    private View comboMultRowOuter, comboFpsRowOuter;
    private LinearLayout comboShortChipRow;
    private int comboShortEdge = 720, comboFactor = 2, comboTargetFps = 60, comboDurIdx = 3, comboSharpIdx = 1, comboProfile = 1;
    private double comboMotion = 1.0;
    private String comboFpsMode = "fps";
    private boolean comboRunning = false;
    private Button comboStartBtn;
    private TextView comboNameTv, comboInfoTv, comboStageTv, comboPctTv, comboStatsTv, comboFpsTv, comboMotionValTv, comboModelTv;
    private int comboImportSeq = 0;
    private LinearLayout comboFactorRow, comboFpsRow, comboModeRow, comboDurRow;
    private ProgressBar comboProgress;
    private CompareView comboPreviewCv;
    private Bitmap comboPreviewBmp = null;
    private Uri comboOutputUri = null;
    private LinearLayout comboDoneRow;
    private String comboName = "", comboBaseName = "video";

    private View buildComboPage() {
        ScrollView sv = new ScrollView(this);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(0, 0, 0, dp(20));
        sv.addView(root);
        headerRow(root, "补帧超分");

        // 素材选择卡
        LinearLayout sc = cleanCard();
        LinearLayout infoRow = new LinearLayout(this);
        infoRow.setOrientation(LinearLayout.HORIZONTAL);
        infoRow.setGravity(Gravity.CENTER_VERTICAL);
        comboNameTv = tv("未选择视频", 14, TEXT, true);
        comboInfoTv = tv("一键完成 AI 超分 + 光流补帧", 12, SUB, false);
        LinearLayout texts = new LinearLayout(this);
        texts.setOrientation(LinearLayout.VERTICAL);
        texts.addView(comboNameTv); texts.addView(comboInfoTv);
        infoRow.addView(texts, new LinearLayout.LayoutParams(0, -2, 1f));
        sc.addView(infoRow);
        LinearLayout br = new LinearLayout(this);
        br.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams blp = new LinearLayout.LayoutParams(-1, -2);
        blp.setMargins(0, dp(8), 0, 0);
        br.setLayoutParams(blp);
        br.addView(smallActionBtn("相册", v -> pickVideo(false, REQ_COMBO_ALBUM)), new LinearLayout.LayoutParams(0, -2, 1f));
        View sp = new View(this); br.addView(sp, new LinearLayout.LayoutParams(dp(8), 1));
        br.addView(smallActionBtn("文件", v -> pickVideo(true, REQ_COMBO_FILE)), new LinearLayout.LayoutParams(0, -2, 1f));
        sc.addView(br);
        TextView useSr = tv("使用超分辨率页的素材", 11, SUB, false);
        useSr.setPadding(0, dp(8), 0, 0);
        useSr.setOnClickListener(v -> {
            if (comboRunning) return;
            if (srDirectFile != null) adoptComboDirectFile(srDirectFile);
            else if (srVideoUri != null) adoptComboUri(srVideoUri);
            else toast("超分辨率页还没有素材");
        });
        sc.addView(useSr);
        root.addView(sc);

        // 参数卡
        LinearLayout pc = cleanCard();
        comboModelTv = tv(comboModelTitle, 12, TEXT, true);
        comboModelTv.setGravity(Gravity.CENTER_VERTICAL);
        comboModelTv.setPadding(dp(10), 0, dp(10), 0);
        comboModelTv.setBackground(chipDrawable(false));
        comboModelTv.setOnClickListener(v -> { if (!comboRunning) showComboModelDialog(); });
        addParamRow(pc, "模型", comboModelTv);

        LinearLayout sRow = new LinearLayout(this);
        sRow.setOrientation(LinearLayout.HORIZONTAL);
        int[] sVals = {480, 720, 1080, 1440, 2160};
        String[] sLabs = {"480P", "720P", "1080P", "2K", "4K"};
        for (int i = 0; i < sVals.length; i++) {
            final int seVal = sVals[i];
            TextView c = cleanChip(sLabs[i], comboShortEdge == seVal, v -> {
                comboShortEdge = seVal; prefs.edit().putInt("combo_short_edge", seVal).apply(); refreshComboChips();
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(4), 0, 0, 0);
            sRow.addView(c, lp);
        }
        addParamRow(pc, "画质", sRow);
        comboShortChipRow = sRow;

        LinearLayout shRow = new LinearLayout(this);
        shRow.setOrientation(LinearLayout.HORIZONTAL);
        for (int i = 0; i < SHARP_NAMES.length; i++) {
            final int si = i;
            TextView c = cleanChip(SHARP_NAMES[i], comboSharpIdx == si, v -> {
                comboSharpIdx = si; refreshComboChips();
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(5), 0, 0, 0);
            shRow.addView(c, lp);
        }
        addParamRow(pc, "锐度", shRow);

        comboModeRow = new LinearLayout(this); comboModeRow.setOrientation(LinearLayout.HORIZONTAL);
        String[] mLabs = {"按倍率", "定帧率"};
        String[] mVals = {"mult", "fps"};
        for (int i = 0; i < 2; i++) {
            final String mv = mVals[i];
            TextView c = cleanChip(mLabs[i], mv.equals(comboFpsMode), v -> {
                comboFpsMode = mv; prefs.edit().putString("combo_fps_mode", mv).apply();
                refreshComboChips(); updateComboFpsLabel();
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(6), 0, 0, 0);
            comboModeRow.addView(c, lp);
        }
        addParamRow(pc, "方式", comboModeRow);

        comboMultWrap = new LinearLayout(this); comboMultWrap.setOrientation(LinearLayout.HORIZONTAL);
        comboFactorRow = new LinearLayout(this); comboFactorRow.setOrientation(LinearLayout.HORIZONTAL);
        for (int f : new int[]{2, 3, 4}) {
            final int fv = f;
            TextView c = cleanChip(f + "×", comboFactor == f, v -> {
                comboFactor = fv; refreshComboChips(); updateComboFpsLabel();
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (comboFactorRow.getChildCount() > 0) lp.setMargins(dp(5), 0, 0, 0);
            comboFactorRow.addView(c, lp);
        }
        ((LinearLayout) comboMultWrap).addView(comboFactorRow, new LinearLayout.LayoutParams(-1, -2));
        addParamRow(pc, "倍率", comboMultWrap);
        comboMultRowOuter = (View) comboMultWrap.getParent();

        comboFpsWrap = new LinearLayout(this); comboFpsWrap.setOrientation(LinearLayout.VERTICAL);
        comboFpsRow = new LinearLayout(this); comboFpsRow.setOrientation(LinearLayout.HORIZONTAL);
        int[] fpsOpts = {60, 90, 120, 144, 240};
        for (int i = 0; i < fpsOpts.length; i++) {
            final int fv = fpsOpts[i];
            TextView c = cleanChip(String.valueOf(fv), comboTargetFps == fv, v -> {
                comboTargetFps = fv; comboFpsSeek.setProgress(fv - 24); refreshComboChips(); updateComboFpsLabel();
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(4), 0, 0, 0);
            comboFpsRow.addView(c, lp);
        }
        comboFpsWrap.addView(comboFpsRow);
        LinearLayout fsl = new LinearLayout(this); fsl.setGravity(Gravity.CENTER_VERTICAL);
        comboFpsSeek = new android.widget.SeekBar(this);
        comboFpsSeek.setMax(240 - 24); comboFpsSeek.setProgress(comboTargetFps - 24);
        fsl.addView(comboFpsSeek, new LinearLayout.LayoutParams(0, -2, 1f));
        comboFpsTv = tv("60 fps", 11, TEXT, true);
        comboFpsTv.setGravity(Gravity.RIGHT | Gravity.CENTER_VERTICAL);
        fsl.addView(comboFpsTv, new LinearLayout.LayoutParams(dp(62), -2));
        LinearLayout.LayoutParams fslLp = new LinearLayout.LayoutParams(-1, -2);
        fslLp.setMargins(0, dp(4), 0, 0);
        comboFpsWrap.addView(fsl, fslLp);
        comboFpsSeek.setOnSeekBarChangeListener(new android.widget.SeekBar.OnSeekBarChangeListener() {
            @Override public void onProgressChanged(android.widget.SeekBar bar, int progress, boolean fromUser) {
                if (!fromUser) return;
                comboTargetFps = 24 + progress;
                comboFpsTv.setText(comboTargetFps + " fps");
                refreshComboFpsChipsOnly();
            }
            @Override public void onStartTrackingTouch(android.widget.SeekBar bar) {}
            @Override public void onStopTrackingTouch(android.widget.SeekBar bar) {}
        });
        addParamRow(pc, "帧率", comboFpsWrap);
        comboFpsRowOuter = (View) comboFpsWrap.getParent();
        if (comboFpsRowOuter instanceof LinearLayout) {
            LinearLayout fpsOuter = (LinearLayout) comboFpsRowOuter;
            fpsOuter.setGravity(Gravity.TOP);
            View fpsLabel = fpsOuter.getChildAt(0);
            if (fpsLabel instanceof TextView) fpsLabel.setPadding(0, dp(7), 0, 0);
        }

        LinearLayout mvRow = new LinearLayout(this); mvRow.setGravity(Gravity.CENTER_VERTICAL);
        comboMotionSeek = new android.widget.SeekBar(this);
        comboMotionSeek.setMax(15); comboMotionSeek.setProgress(10);
        mvRow.addView(comboMotionSeek, new LinearLayout.LayoutParams(0, -2, 1f));
        comboMotionValTv = tv("100%", 12, TEXT, true);
        comboMotionValTv.setGravity(Gravity.RIGHT | Gravity.CENTER_VERTICAL);
        mvRow.addView(comboMotionValTv, new LinearLayout.LayoutParams(dp(50), -2));
        addParamRow(pc, "补偿", mvRow);
        comboMotionSeek.setOnSeekBarChangeListener(new android.widget.SeekBar.OnSeekBarChangeListener() {
            @Override public void onProgressChanged(android.widget.SeekBar bar, int progress, boolean fromUser) {
                comboMotion = progress / 10.0;
                comboMotionValTv.setText(progress * 10 + "%");
            }
            @Override public void onStartTrackingTouch(android.widget.SeekBar bar) {}
            @Override public void onStopTrackingTouch(android.widget.SeekBar bar) {}
        });

        LinearLayout pfRow = new LinearLayout(this); pfRow.setOrientation(LinearLayout.HORIZONTAL);
        String[] pfLabs = {"极速", "均衡", "精细"};
        for (int i = 0; i < 3; i++) {
            final int pi = i;
            TextView c = cleanChip(pfLabs[i], comboProfile == pi, v -> { comboProfile = pi; refreshComboChips(); });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(5), 0, 0, 0);
            pfRow.addView(c, lp);
        }
        addParamRow(pc, "精度", pfRow);

        comboDurRow = new LinearLayout(this); comboDurRow.setOrientation(LinearLayout.HORIZONTAL);
        String[] dLabs = {"3秒", "5秒", "10秒", "完整"};
        for (int i = 0; i < 4; i++) {
            final int di = i;
            TextView c = cleanChip(dLabs[i], comboDurIdx == di, v -> { comboDurIdx = di; refreshComboChips(); });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(32), 1f);
            if (i > 0) lp.setMargins(dp(5), 0, 0, 0);
            comboDurRow.addView(c, lp);
        }
        addParamRow(pc, "范围", comboDurRow);

        TextView tipTv = tv("先对原片逐帧 AI 超分，再自动光流补帧到目标帧率；全程只编码一次，原 AAC 音轨无损保留", 10, SUB, false);
        tipTv.setPadding(dp(40), dp(4), 0, 0); pc.addView(tipTv);
        root.addView(pc);

        comboStartBtn = mainBtn("开始补帧超分");
        styleMainBtn(comboStartBtn, false, false);
        comboStartBtn.setOnClickListener(v -> {
            if (comboRunning) { ComboProcessor.cancel(); return; }
            startComboTask(-1);
        });
        root.addView(comboStartBtn);

        LinearLayout rc = cleanCard();
        LinearLayout sr = new LinearLayout(this);
        sr.setOrientation(LinearLayout.HORIZONTAL);
        comboStageTv = tv("待开始", 14, TEXT, true);
        comboPctTv = tv("0%", 14, TEXT, true);
        sr.addView(comboStageTv, new LinearLayout.LayoutParams(0, -2, 1f));
        sr.addView(comboPctTv);
        rc.addView(sr);
        comboProgress = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        comboProgress.setMax(1000);
        LinearLayout.LayoutParams pLp = new LinearLayout.LayoutParams(-1, dp(4));
        pLp.setMargins(0, dp(6), 0, dp(6));
        rc.addView(comboProgress, pLp);
        comboStatsTv = tv("AI 超分 + 光流补帧一次完成", 11, SUB, false);
        rc.addView(comboStatsTv);
        comboPreviewCv = new CompareView(this);
        comboPreviewCv.setSingleMode(true, "超分补帧预览", "超分补帧预览画面 · 支持 1–8× 放大并拖动调位置");
        LinearLayout.LayoutParams clp = new LinearLayout.LayoutParams(-1, dp(188));
        clp.setMargins(0, dp(8), 0, 0);
        rc.addView(comboPreviewCv, clp);
        LinearLayout comboBar = buildCompareBar(comboPreviewCv);
        LinearLayout.LayoutParams cblp = new LinearLayout.LayoutParams(-1, -2);
        cblp.topMargin = dp(6);
        rc.addView(comboBar, cblp);

        comboDoneRow = new LinearLayout(this);
        comboDoneRow.setOrientation(LinearLayout.HORIZONTAL);
        comboDoneRow.setVisibility(View.GONE);
        LinearLayout.LayoutParams dlp = new LinearLayout.LayoutParams(-1, -2);
        dlp.setMargins(0, dp(8), 0, 0);
        comboDoneRow.setLayoutParams(dlp);
        TextView playBtn = tv("播放", 12, TEXT, true), shareBtn = tv("分享", 12, TEXT, true);
        styleChip(playBtn, false); styleChip(shareBtn, false);
        playBtn.setGravity(Gravity.CENTER); shareBtn.setGravity(Gravity.CENTER);
        playBtn.setLayoutParams(new LinearLayout.LayoutParams(0, dp(36), 1f));
        LinearLayout.LayoutParams isLp = new LinearLayout.LayoutParams(0, dp(36), 1f);
        isLp.setMargins(dp(8), 0, 0, 0); shareBtn.setLayoutParams(isLp);
        playBtn.setOnClickListener(v -> openOutput(comboOutputUri, "video/mp4"));
        shareBtn.setOnClickListener(v -> shareOutput(comboOutputUri, "video/mp4"));
        comboDoneRow.addView(playBtn); comboDoneRow.addView(shareBtn);
        rc.addView(comboDoneRow);
        root.addView(rc, 2);
        refreshComboChips();
        updateComboFpsLabel();
        return sv;
    }

    private void refreshComboFpsChipsOnly() {
        if (comboFpsRow == null) return;
        int[] opts = {60, 90, 120, 144, 240};
        for (int i = 0; i < comboFpsRow.getChildCount() && i < opts.length; i++) {
            styleChip((TextView) comboFpsRow.getChildAt(i), comboTargetFps == opts[i]);
        }
    }

    private void refreshComboChips() {
        if (comboFactor < 2 || comboFactor > 4) comboFactor = 2;
        if (comboModeRow == null) return;
        boolean mult = "mult".equals(comboFpsMode);
        comboModeRow.getChildAt(0).setSelected(mult); styleChip((TextView) comboModeRow.getChildAt(0), mult);
        styleChip((TextView) comboModeRow.getChildAt(1), !mult);
        if (comboMultRowOuter != null) comboMultRowOuter.setVisibility(mult ? View.VISIBLE : View.GONE);
        if (comboFpsRowOuter != null) comboFpsRowOuter.setVisibility(mult ? View.GONE : View.VISIBLE);
        if (comboShortChipRow != null) {
            int[] vals = {480, 720, 1080, 1440, 2160};
            for (int j = 0; j < comboShortChipRow.getChildCount() && j < vals.length; j++) {
                styleChip((TextView) comboShortChipRow.getChildAt(j), comboShortEdge == vals[j]);
            }
        }
        if (comboFactorRow != null) for (int i = 0; i < comboFactorRow.getChildCount(); i++) {
            styleChip((TextView) comboFactorRow.getChildAt(i), comboFactor == i + 2);
        }
        refreshComboFpsChipsOnly();
        if (comboFpsSeek != null && comboFpsSeek.getProgress() != comboTargetFps - 24) comboFpsSeek.setProgress(Math.max(0, comboTargetFps - 24));
    }

    private void updateComboFpsLabel() {
        if (comboFpsTv == null) return;
        comboFpsTv.setText("mult".equals(comboFpsMode) ? (comboFactor + "× 倍率") : (comboTargetFps + " fps"));
    }

    private void showComboModelDialog() {
        loadModelItems();
        final List<String> titles = new ArrayList<>();
        for (String[] m : modelItems) titles.add(m[2]);
        android.widget.SimpleAdapter adp = buildPlainModelAdapter(modelItems, comboModelBase);
        new AlertDialog.Builder(this).setTitle("选择超分模型（按用途挑就行）").setAdapter(adp, (d, which) -> {
            if (which < modelItems.size()) {
                String[] m = modelItems.get(which);
                comboModelBase = m[0]; comboModelScale = Integer.parseInt(m[1]); comboModelTitle = m[2];
                comboModelTv.setText(m[2]);
            } else {
                openModelZipPicker();
            }
        }).show();
    }

    private void adoptComboUri(final Uri uri) {
        final int seq = ++comboImportSeq;
        if (comboNameTv != null) { comboNameTv.setText("正在导入视频…"); comboInfoTv.setText("正在复制到应用私有空间…"); }
        new Thread(() -> {
            try {
                File local = copyUriToPrivateDir(uri, "combo_input");
                runOnUiThread(() -> {
                    if (seq != comboImportSeq || isFinishing() || isDestroyed()) return;
                    adoptComboDirectFile(local);
                });
            } catch (Exception e) {
                runOnUiThread(() -> { if (seq == comboImportSeq) toast("导入视频失败：" + e.getMessage()); });
            }
        }).start();
    }

    private void adoptComboDirectFile(final File f) {
        comboDirectFile = f; comboVideoUri = null;
        comboName = f.getName();
        comboBaseName = comboName.contains(".") ? comboName.substring(0, comboName.lastIndexOf('.')) : comboName;
        new Thread(() -> {
            int w = 0, h = 0; double fps = 30, dur = 0;
            try (MediaMetadataRetriever mmr = new MediaMetadataRetriever()) {
                mmr.setDataSource(f.getAbsolutePath());
                w = Integer.parseInt(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH));
                h = Integer.parseInt(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT));
                String r = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION);
                if (r != null && (Integer.parseInt(r) == 90 || Integer.parseInt(r) == 270)) { int tmp = w; w = h; h = tmp; }
                String fr = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_CAPTURE_FRAMERATE);
                if (fr != null) fps = Double.parseDouble(fr);
                dur = Double.parseDouble(mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)) / 1000.0;
            } catch (Exception ignored) {}
            final String info = w + "×" + h + " · " + String.format(Locale.US, "%.1f", fps) + "fps · " + String.format(Locale.US, "%.1f", dur) + "秒";
            final String bname = comboBaseName;
            runOnUiThread(() -> {
                if (comboDirectFile != f) return;
                comboNameTv.setText(comboName); comboInfoTv.setText(info);
                comboOutputUri = null; if (comboDoneRow != null) comboDoneRow.setVisibility(View.GONE);
                comboStageTv.setText("已就绪"); comboProgress.setProgress(0); comboPctTv.setText("0%");
                if (!"mult".equals(comboFpsMode)) updateComboFpsLabel();
            });
        }).start();
    }

    private void startComboTask(final double overrideMaxDur) {
        if (comboDirectFile == null && comboVideoUri == null) { toast("请先选择视频"); return; }
        if (comboRunning) return;
        comboRunning = true;
        comboStartBtn.setText("停止任务"); styleMainBtn(comboStartBtn, true, true);
        comboDoneRow.setVisibility(View.GONE);
        comboStageTv.setText("初始化补帧超分…"); comboProgress.setProgress(0); comboPctTv.setText("0%");

        final double maxDur = overrideMaxDur >= 0 ? overrideMaxDur : DUR_VALUES[Math.max(0, Math.min(3, comboDurIdx))];
        final int factor = comboFactor;
        final int modelProfile = comboProfile;
        final int motionPct = (int) Math.round(comboMotion * 100);
        final double fpsOverride = "fps".equals(comboFpsMode) ? (double) comboTargetFps : 0.0;
        final int shortEdgeSel = comboShortEdge;
        final int mScale = Math.max(1, comboModelScale);
        final String mBase = comboModelBase;
        final float softening = SHARP_SOFT[Math.max(0, Math.min(2, comboSharpIdx))];

        new Thread(() -> {
            try {
                final File f = comboDirectFile != null ? comboDirectFile : new File(VideoProcessor.findVideoPath(this, comboVideoUri));
                ComboProcessor.run(this, f, comboBaseName, mBase, mScale, softening, VideoProcessor.forceCpu,
                        shortEdgeSel, factor, fpsOverride, maxDur, modelProfile, motionPct, new VideoProcessor.Callback() {
                    @Override public void onLog(String line) { runOnUiThread(() -> appendLog(line)); }
                    @Override public void onProgress(double pct, int done, int total, double fps, double eta, long el, String stg) {
                        runOnUiThread(() -> {
                            comboStageTv.setText(stg); comboProgress.setProgress((int) (pct * 10), true); comboPctTv.setText(Math.round(pct) + "%");
                            comboStatsTv.setText(String.format(Locale.US, "已超分源帧 %d%s · %.2f 帧/秒", done, total > 0 && total > done ? "/" + total : "", fps));
                        });
                    }
                    @Override public void onPreview(Bitmap orig, Bitmap sr, Bitmap co, Bitmap cs, int idx, int ow, int oh) {
                        runOnUiThread(() -> {
                            comboPreviewBmp = sr;
                            comboPreviewBmp = sr; if (sr != null) comboPreviewCv.setSingleBitmap(sr);
                        });
                    }
                    @Override public void onDone(Uri uri, String p, int frames, double sec, double mb) {
                        runOnUiThread(() -> {
                            comboRunning = false; comboOutputUri = uri;
                            comboStartBtn.setText("开始补帧超分"); styleMainBtn(comboStartBtn, true, false);
                            comboStageTv.setText("补帧超分完成 · 已存相册"); comboProgress.setProgress(1000); comboPctTv.setText("100%");
                            comboStatsTv.setText(String.format(Locale.US, "共 %d 帧 · %.1f MB · 耗时 %.1f 秒", frames, mb, sec));
                            comboDoneRow.setVisibility(View.VISIBLE);
                        });
                    }
                    @Override public void onError(String msg) {
                        runOnUiThread(() -> {
                            comboRunning = false;
                            comboStartBtn.setText("开始补帧超分"); styleMainBtn(comboStartBtn, true, false);
                            boolean cancel = msg != null && msg.contains("取消");
                            comboStageTv.setText(cancel ? "已停止" : "任务中断");
                            toast(msg);
                        });
                    }
                });
            } catch (Throwable e) {
                runOnUiThread(() -> { comboRunning = false; comboStartBtn.setText("开始补帧超分"); styleMainBtn(comboStartBtn, true, false); toast("补帧超分失败：" + e.getMessage()); });
            }
        }).start();
    }

}
