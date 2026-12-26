package com.videosr.app;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.content.res.Configuration;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.ClipDrawable;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.LayerDrawable;
import android.media.MediaMetadataRetriever;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.OpenableColumns;
import android.text.method.ScrollingMovementMethod;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.HorizontalScrollView;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.io.File;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Locale;

public class MainActivity extends Activity {
    private static final int REQ_PICK_VIDEO = 1001;
    private static final int REQ_PICK_MODEL = 1002;

    // 纯黑白配色（深浅色模式跟随系统，运行时决定）
    private boolean isNight;
    private int BG, CARD, TEXT, SUB, BORDER, CHIP_BG, PRIMARY_BG, PRIMARY_TEXT, TRACK;

    // 分辨率档位：{名称, 短边像素（0=模型原生）}
    private static final String[][] RES_PRESETS = {
            {"720P", "720"}, {"1080P", "1080"}, {"2K", "1440"}, {"4K", "2160"}, {"模型原生", "0"}
    };
    // 模型：{modelBase, 原生倍率, 名称, 一句话说明}
    private static final String[][] MODELS = {
            {"realesr-general-x4v3", "4", "通用高清（推荐）", "适合真人、风景和日常视频，细节清晰"},
            {"realesr-animevideov3-x2", "2", "极速模式", "速度最快，适合快速看效果"},
            {"realesrgan-x4plus-anime", "4", "动漫模式", "适合动画、插画、线条画面"},
            {"realesrgan-x4plus", "4", "极致精修（大模型）", "官方 23 层完整网络（67MB 权重），细节最强但速度慢"},
    };
    private static final String[] DUR_LABELS = {"前 3 秒", "前 5 秒", "前 10 秒", "完整"};
    private static final double[] DUR_VALUES = {3, 5, 10, 0};

    private int resIndex = 1;      // 默认 1080P
    private int modelIndex = 0;
    private int durIndex = 0;
    private int previewMode = 0;   // 0 整帧，1 细节
    private boolean showLog = false;

    private String selectedModelBase = MODELS[0][0];
    private int modelScale = 4;
    private double selectedDuration = 3.0;
    private int targetShortEdge = 1080;
    private int inputWGuess = 1920, inputHGuess = 1080;
    private String lastStats = "尚未开始处理";

    private Uri pickedVideoUri;
    private String pickedVideoName = "";
    private Uri outputUri;
    private Bitmap thumbOrig, thumbSr, thumbCropO, thumbCropS;

    private TextView tvGpuToggle;
    private TextView tvPickMain, tvPickSub, tvResHint, tvModelHint, tvStage, tvPct, tvStats, tvOutPath, tvLog;
    private TextView tvModeFull, tvModeDetail, tvModeSplit, tvLogToggle, btnChangePick;
    private CompareView compareView;
    private LinearLayout pvRow;
    private Button btnStart, btnStop, btnPlay, btnShare;
    private ProgressBar progressBar;
    private ImageView ivThumb, ivOrig, ivSr;
    private LinearLayout logContainer;
    private final List<View> resChips = new ArrayList<>();
    private final List<View> modelRows = new ArrayList<>();
    private final List<TextView> modelChecks = new ArrayList<>();
    private final List<String[]> modelItems = new ArrayList<>();
    private LinearLayout modelListContainer;
    private boolean importingModel = false;
    private final List<TextView> durChips = new ArrayList<>();
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private volatile boolean running = false;

    // ---------------- 基础样式工具 ----------------

    private void initColors() {
        int appMode = getSharedPreferences("vsr_prefs", MODE_PRIVATE).getInt("appearance", 0);
        int nightFlag = getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK;
        isNight = appMode == 1 ? false : (appMode == 2 ? true : (nightFlag == Configuration.UI_MODE_NIGHT_YES));
        if (isNight) {
            BG = Color.parseColor("#000000");
            CARD = Color.parseColor("#000000");
            TEXT = Color.parseColor("#FFFFFF");
            SUB = Color.parseColor("#A1A1A1");
            BORDER = Color.parseColor("#2E2E2E");
            CHIP_BG = Color.parseColor("#141414");
            PRIMARY_BG = Color.parseColor("#FFFFFF");
            PRIMARY_TEXT = Color.parseColor("#000000");
            TRACK = Color.parseColor("#262626");
        } else {
            BG = Color.parseColor("#FFFFFF");
            CARD = Color.parseColor("#FFFFFF");
            TEXT = Color.parseColor("#111111");
            SUB = Color.parseColor("#6E6E6E");
            BORDER = Color.parseColor("#E4E4E4");
            CHIP_BG = Color.parseColor("#F7F7F7");
            PRIMARY_BG = Color.parseColor("#111111");
            PRIMARY_TEXT = Color.parseColor("#FFFFFF");
            TRACK = Color.parseColor("#EBEBEB");
        }
        getWindow().setStatusBarColor(BG);
        getWindow().setNavigationBarColor(BG);
        int flags = View.SYSTEM_UI_FLAG_LAYOUT_STABLE;
        if (!isNight) flags |= View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR | View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
        getWindow().getDecorView().setSystemUiVisibility(flags);
    }

    private int dp(int v) {
        return (int) (v * getResources().getDisplayMetrics().density + 0.5f);
    }

    private int glassMode() {
        return getSharedPreferences("vsr_prefs", MODE_PRIVATE).getInt("glass_mode", 0);
    }

    private android.graphics.drawable.Drawable glassCardBg(boolean selected, float radiusDp) {
        return new GlassDrawable(isNight, true, selected, glassMode(), radiusDp);
    }

    private android.graphics.drawable.Drawable glassPillBg(boolean selected, float radiusDp) {
        if (glassMode() == 2) {
            return bg(selected ? CHIP_BG : CARD, radiusDp, selected ? TEXT : BORDER);
        }
        return new GlassDrawable(isNight, false, selected, glassMode(), radiusDp);
    }

    // 液态弹性微回弹：纯 GPU 变换（scale），不触发布局或背景重绘，性能开销极低
    private void liquidPop(View v) {
        if (glassMode() == 2 || v == null) return;
        v.animate().cancel();
        v.setScaleX(0.97f); v.setScaleY(0.97f);
        v.animate().scaleX(1f).scaleY(1f).setDuration(260)
                .setInterpolator(new android.view.animation.OvershootInterpolator(0.9f)).start();
    }

    private void bindGlassTouch(View v) {
        if (glassMode() == 2 || v == null) return;
        final float[] dx = {0};
        v.setOnTouchListener((view, ev) -> {
            switch (ev.getActionMasked()) {
                case android.view.MotionEvent.ACTION_DOWN:
                    view.animate().cancel();
                    view.animate().scaleX(0.965f).scaleY(0.965f).setDuration(80).start();
                    break;
                case android.view.MotionEvent.ACTION_UP:
                case android.view.MotionEvent.ACTION_CANCEL:
                    view.animate().cancel();
                    view.animate().scaleX(1f).scaleY(1f).setDuration(240)
                            .setInterpolator(new android.view.animation.OvershootInterpolator(0.8f)).start();
                    break;
            }
            return false;
        });
    }

    private GradientDrawable bg(int color, float radiusDp) {
        return bg(color, radiusDp, 0);
    }

    private GradientDrawable bg(int color, float radiusDp, int strokeColor) {
        GradientDrawable gd = new GradientDrawable();
        gd.setColor(color);
        gd.setCornerRadius(radiusDp * getResources().getDisplayMetrics().density);
        if (strokeColor != 0) {
            gd.setStroke(Math.max(1, dp(1)), strokeColor);
        }
        return gd;
    }

    private TextView tv(String text, float sp, int color, boolean bold) {
        TextView t = new TextView(this);
        t.setText(text);
        t.setTextSize(sp);
        t.setTextColor(color);
        if (bold) t.setTypeface(Typeface.DEFAULT_BOLD);
        return t;
    }

    private LinearLayout section(String title) {
        LinearLayout wrap = new LinearLayout(this);
        wrap.setOrientation(LinearLayout.VERTICAL);
        wrap.setPadding(0, dp(13), 0, dp(4));
        TextView h = tv(title, 16, TEXT, true);
        h.setPadding(0, 0, 0, dp(10));
        wrap.addView(h);
        return wrap;
    }

    private TextView makeChip(String text) {
        TextView t = tv(text, 13, SUB, false);
        t.setGravity(Gravity.CENTER);
        t.setPadding(dp(14), dp(9), dp(14), dp(9));
        t.setBackground(bg(CHIP_BG, 20, BORDER));
        return t;
    }

    private Button makePrimaryBtn(String text) {
        Button b = new Button(this);
        b.setText(text);
        b.setTextColor(PRIMARY_TEXT);
        b.setTextSize(15);
        b.setTypeface(Typeface.DEFAULT_BOLD);
        b.setAllCaps(false);
        b.setMinHeight(0);
        b.setBackground(bg(PRIMARY_BG, 14));
        return b;
    }

    private Button makeOutlineBtn(String text) {
        Button b = new Button(this);
        b.setText(text);
        b.setTextColor(TEXT);
        b.setTextSize(14);
        b.setTypeface(Typeface.DEFAULT_BOLD);
        b.setAllCaps(false);
        b.setMinHeight(0);
        b.setBackground(bg(CARD, 14, BORDER));
        return b;
    }

    // ---------------- 主界面 ----------------

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        initColors();

        ScrollView pageScroll = new ScrollView(this);
        pageScroll.setBackgroundColor(BG);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(18), dp(16), dp(18), dp(28));
        pageScroll.addView(root);

        // 头部（紧凑）
        LinearLayout titleRow = new LinearLayout(this);
        titleRow.setOrientation(LinearLayout.HORIZONTAL);
        titleRow.setGravity(Gravity.CENTER_VERTICAL);
        TextView titleTv = tv("ZHYRS", 24, TEXT, true);
        titleTv.setLayoutParams(new LinearLayout.LayoutParams(0, -2, 1f));
        titleRow.addView(titleTv);
        int appMode = getSharedPreferences("vsr_prefs", MODE_PRIVATE).getInt("appearance", 0);
        TextView appBtn = tv(appMode == 1 ? "浅色" : (appMode == 2 ? "深色" : "外观"), 11, TEXT, true);
        appBtn.setPadding(dp(10), dp(5), dp(10), dp(5));
        appBtn.setBackground(glassPillBg(false, 18));
        appBtn.setOnClickListener(v -> {
            int cur = getSharedPreferences("vsr_prefs", MODE_PRIVATE).getInt("appearance", 0);
            getSharedPreferences("vsr_prefs", MODE_PRIVATE).edit().putInt("appearance", (cur + 1) % 3).apply();
            recreate();
        });
        titleRow.addView(appBtn);
        root.addView(titleRow);
        TextView sub = tv("本地 AI 视频超分 · 不上传任何数据 · 自动保存到相册", 12, SUB, false);
        sub.setPadding(0, dp(4), 0, 0);
        root.addView(sub);

        // 1. 选择视频（整个区域可点）
        LinearLayout sPick = section("选择视频");
        LinearLayout pickBox = new LinearLayout(this);
        pickBox.setOrientation(LinearLayout.HORIZONTAL);
        pickBox.setGravity(Gravity.CENTER_VERTICAL);
        pickBox.setPadding(dp(16), dp(16), dp(16), dp(16));
        pickBox.setBackground(glassCardBg(false, 20));
        pickBox.setOnClickListener(v -> { if (!running) openVideoPicker(); });

        ivThumb = new ImageView(this);
        ivThumb.setScaleType(ImageView.ScaleType.CENTER_CROP);
        ivThumb.setBackground(bg(TRACK, 8));
        ivThumb.setClipToOutline(true);
        ivThumb.setVisibility(View.GONE);
        LinearLayout.LayoutParams thLp = new LinearLayout.LayoutParams(dp(100), dp(66));
        thLp.setMargins(0, 0, dp(14), 0);
        ivThumb.setLayoutParams(thLp);
        pickBox.addView(ivThumb);

        LinearLayout pickTexts = new LinearLayout(this);
        pickTexts.setOrientation(LinearLayout.VERTICAL);
        pickTexts.setLayoutParams(new LinearLayout.LayoutParams(0, -2, 1f));
        tvPickMain = tv("点击选择视频", 16, TEXT, true);
        pickTexts.addView(tvPickMain);
        tvPickSub = tv("支持 mp4 / mov 等，也可从相册分享过来", 12, SUB, false);
        tvPickSub.setPadding(0, dp(4), 0, 0);
        pickTexts.addView(tvPickSub);
        pickBox.addView(pickTexts);

        btnChangePick = tv("更换", 13, SUB, true);
        btnChangePick.setPadding(dp(10), dp(6), 0, dp(6));
        btnChangePick.setVisibility(View.GONE);
        btnChangePick.setOnClickListener(v -> { if (!running) openVideoPicker(); });
        pickBox.addView(btnChangePick);

        sPick.addView(pickBox);
        root.addView(sPick);

        // 2. 输出分辨率
        LinearLayout sRes = section("输出分辨率");
        HorizontalScrollView hsv = new HorizontalScrollView(this);
        hsv.setHorizontalScrollBarEnabled(false);
        LinearLayout chipsRow = new LinearLayout(this);
        chipsRow.setOrientation(LinearLayout.HORIZONTAL);
        for (int i = 0; i < RES_PRESETS.length; i++) {
            final int idx = i;
            TextView chip = makeChip(RES_PRESETS[i][0]);
            LinearLayout.LayoutParams cLp = new LinearLayout.LayoutParams(-2, -2);
            cLp.setMargins(0, 0, dp(8), 0);
            chip.setLayoutParams(cLp);
            chip.setOnClickListener(v -> { if (!running) selectRes(idx); });
            resChips.add(chip);
            chipsRow.addView(chip);
        }
        hsv.addView(chipsRow);
        sRes.addView(hsv);
        tvResHint = tv("", 12, SUB, false);
        tvResHint.setPadding(0, dp(8), 0, 0);
        sRes.addView(tvResHint);
        root.addView(sRes);

        // 3. AI 模型
        LinearLayout sModel = section("AI 模型");
        modelListContainer = new LinearLayout(this);
        modelListContainer.setOrientation(LinearLayout.VERTICAL);
        sModel.addView(modelListContainer);
        reloadModelItems();
        rebuildModelRows();
        LinearLayout hintRow = new LinearLayout(this);
        hintRow.setOrientation(LinearLayout.HORIZONTAL);
        hintRow.setGravity(Gravity.CENTER_VERTICAL);
        tvModelHint = tv("", 11, SUB, false);
        tvModelHint.setLayoutParams(new LinearLayout.LayoutParams(0, -2, 1f));
        hintRow.addView(tvModelHint);
        tvGpuToggle = tv("GPU 加速：开", 12, TEXT, true);
        tvGpuToggle.setPadding(dp(10), dp(6), 0, dp(6));
        tvGpuToggle.setOnClickListener(v -> {
            VideoProcessor.forceCpu = !VideoProcessor.forceCpu;
            refreshGpuLabel();
        });
        hintRow.addView(tvGpuToggle);
        sModel.addView(hintRow);

        Button btnImportModel = makeOutlineBtn(importingModel ? "正在导入模型…" : "导入外部模型包（.zip，最大 2GB）");
        btnImportModel.setTextSize(13);
        LinearLayout.LayoutParams ibLp = new LinearLayout.LayoutParams(-1, -2);
        ibLp.setMargins(0, dp(10), 0, dp(4));
        btnImportModel.setLayoutParams(ibLp);
        btnImportModel.setOnClickListener(v -> openModelZipPicker());
        sModel.addView(btnImportModel);
        TextView importTip = tv("支持 NCNN 格式：zip 内包含同名的 .param 和 .bin（倍率自动识别）。导入时会试跑验证，模型保存在 App 内。", 11, SUB, false);
        importTip.setPadding(0, dp(4), 0, dp(2));
        sModel.addView(importTip);
        // 液态玻璃显示模式三档（标准 / 省电 / 扁平黑白，无实时模糊保证流畅）
        LinearLayout glassCard = new LinearLayout(this);
        glassCard.setOrientation(LinearLayout.VERTICAL);
        glassCard.setPadding(dp(12), dp(10), dp(12), dp(10));
        glassCard.setBackground(glassCardBg(false, 20));
        LinearLayout.LayoutParams gcLp = new LinearLayout.LayoutParams(-1, -2);
        gcLp.setMargins(0, dp(4), 0, dp(4));
        glassCard.setLayoutParams(gcLp);
        TextView gTitle = tv("液态玻璃与性能模式", 12, TEXT, true);
        glassCard.addView(gTitle);
        LinearLayout gRow = new LinearLayout(this);
        gRow.setOrientation(LinearLayout.HORIZONTAL);
        gRow.setPadding(0, dp(8), 0, dp(2));
        String[] gNames = {"标准玻璃", "省电模式", "扁平黑白"};
        for (int gi = 0; gi < 3; gi++) {
            final int gm = gi;
            TextView gp = tv(gNames[gi], 11, glassMode() == gi ? TEXT : SUB, glassMode() == gi);
            gp.setGravity(Gravity.CENTER);
            gp.setPadding(0, dp(6), 0, dp(6));
            gp.setBackground(glassPillBg(glassMode() == gi, 18));
            LinearLayout.LayoutParams glLp = new LinearLayout.LayoutParams(0, -2, 1f);
            if (gi > 0) glLp.setMargins(dp(6), 0, 0, 0);
            gp.setLayoutParams(glLp);
            gp.setOnClickListener(v -> {
                getSharedPreferences("vsr_prefs", MODE_PRIVATE).edit().putInt("glass_mode", gm).apply();
                recreate();
            });
            gRow.addView(gp);
        }
        glassCard.addView(gRow);
        root.addView(glassCard);
        root.addView(sModel);

        // 4. 处理时长
        LinearLayout sDur = section("处理范围");
        LinearLayout durRow = new LinearLayout(this);
        durRow.setOrientation(LinearLayout.HORIZONTAL);
        for (int i = 0; i < DUR_LABELS.length; i++) {
            final int idx = i;
            TextView chip = makeChip(DUR_LABELS[i]);
            chip.setGravity(Gravity.CENTER);
            LinearLayout.LayoutParams cLp = new LinearLayout.LayoutParams(0, -2, 1f);
            cLp.setMargins(i == 0 ? 0 : dp(4), 0, i == DUR_LABELS.length - 1 ? 0 : dp(4), 0);
            chip.setLayoutParams(cLp);
            chip.setOnClickListener(v -> { if (!running) selectDuration(idx); });
            durChips.add(chip);
            durRow.addView(chip);
        }
        sDur.addView(durRow);
        root.addView(sDur);

        // 开始 / 停止 按钮
        LinearLayout actRow = new LinearLayout(this);
        actRow.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams arLp = new LinearLayout.LayoutParams(-1, -2);
        arLp.setMargins(0, dp(20), 0, 0);
        actRow.setLayoutParams(arLp);

        btnStart = makePrimaryBtn("开始超分");
        LinearLayout.LayoutParams sLp = new LinearLayout.LayoutParams(0, dp(52), 1f);
        sLp.setMargins(0, 0, dp(10), 0);
        btnStart.setLayoutParams(sLp);
        btnStart.setOnClickListener(v -> startTask());
        actRow.addView(btnStart);

        btnStop = makeOutlineBtn("停止");
        LinearLayout.LayoutParams stopLp = new LinearLayout.LayoutParams(dp(96), dp(52));
        btnStop.setLayoutParams(stopLp);
        btnStop.setOnClickListener(v -> { if (running) VideoProcessor.cancel(); });
        actRow.addView(btnStop);
        root.addView(actRow);

        // 进度与预览
        LinearLayout progCard = section("");
        progCard.removeAllViews();
        progCard.setBackground(bg(CHIP_BG, 14, BORDER));
        progCard.setPadding(dp(12), dp(12), dp(12), dp(12));
        LinearLayout.LayoutParams pcLp = new LinearLayout.LayoutParams(-1, -2);
        pcLp.setMargins(0, dp(20), 0, 0);
        progCard.setLayoutParams(pcLp);

        LinearLayout stRow = new LinearLayout(this);
        stRow.setOrientation(LinearLayout.HORIZONTAL);
        stRow.setGravity(Gravity.CENTER_VERTICAL);
        tvStage = tv("待开始", 14, TEXT, true);
        tvStage.setLayoutParams(new LinearLayout.LayoutParams(0, -2, 1f));
        stRow.addView(tvStage);
        tvPct = tv("0%", 18, TEXT, true);
        stRow.addView(tvPct);
        progCard.addView(stRow);

        progressBar = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        progressBar.setMax(1000);
        progressBar.setProgress(0);
        GradientDrawable track = bg(TRACK, 4);
        GradientDrawable fill = bg(PRIMARY_BG, 4);
        ClipDrawable clip = new ClipDrawable(fill, Gravity.START, ClipDrawable.HORIZONTAL);
        LayerDrawable layers = new LayerDrawable(new Drawable[]{track, clip});
        layers.setId(0, android.R.id.background);
        layers.setId(1, android.R.id.progress);
        progressBar.setProgressDrawable(layers);
        LinearLayout.LayoutParams pbLp = new LinearLayout.LayoutParams(-1, dp(6));
        pbLp.setMargins(0, dp(10), 0, dp(8));
        progressBar.setLayoutParams(pbLp);
        progCard.addView(progressBar);

        tvStats = tv("尚未开始处理", 12, SUB, false);
        progCard.addView(tvStats);

        // 预览模式切换（纯文字）
        LinearLayout modeRow = new LinearLayout(this);
        modeRow.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams mLp = new LinearLayout.LayoutParams(-1, -2);
        mLp.setMargins(0, dp(14), 0, dp(10));
        modeRow.setLayoutParams(mLp);

        tvModeFull = tv("滑块对比", 12, TEXT, true);
        tvModeFull.setPadding(0, dp(4), dp(16), dp(4));
        tvModeFull.setOnClickListener(v -> switchPreviewMode(0));
        modeRow.addView(tvModeFull);

        tvModeDetail = tv("1:1 滑块", 12, SUB, false);
        tvModeDetail.setPadding(0, dp(4), dp(16), dp(4));
        tvModeDetail.setOnClickListener(v -> switchPreviewMode(1));
        modeRow.addView(tvModeDetail);

        tvModeSplit = tv("双图并排", 12, SUB, false);
        tvModeSplit.setPadding(0, dp(4), 0, dp(4));
        tvModeSplit.setOnClickListener(v -> switchPreviewMode(2));
        modeRow.addView(tvModeSplit);
        progCard.addView(modeRow);

        compareView = new CompareView(this);
        LinearLayout.LayoutParams cvLp = new LinearLayout.LayoutParams(-1, dp(215));
        cvLp.setMargins(0, dp(6), 0, dp(2));
        compareView.setLayoutParams(cvLp);
        compareView.setBackground(bg(Color.BLACK, 12));
        compareView.setClipToOutline(true);
        progCard.addView(compareView);

        pvRow = new LinearLayout(this);
        pvRow.setOrientation(LinearLayout.HORIZONTAL);
        pvRow.addView(previewCol("原图", true));
        pvRow.addView(previewCol("超分后", false));
        progCard.addView(pvRow);

        tvOutPath = tv("", 12, TEXT, true);
        tvOutPath.setPadding(0, dp(12), 0, 0);
        progCard.addView(tvOutPath);

        LinearLayout outBtns = new LinearLayout(this);
        outBtns.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams obLp = new LinearLayout.LayoutParams(-1, dp(46));
        obLp.setMargins(0, dp(12), 0, 0);
        outBtns.setLayoutParams(obLp);
        outBtns.setVisibility(View.GONE);

        btnPlay = makePrimaryBtn("播放");
        LinearLayout.LayoutParams pLp = new LinearLayout.LayoutParams(0, -1, 1f);
        pLp.setMargins(0, 0, dp(8), 0);
        btnPlay.setLayoutParams(pLp);
        btnPlay.setVisibility(View.GONE);
        btnPlay.setOnClickListener(v -> playOutput());
        outBtns.addView(btnPlay);

        btnShare = makeOutlineBtn("分享");
        btnShare.setLayoutParams(new LinearLayout.LayoutParams(0, -1, 1f));
        btnShare.setVisibility(View.GONE);
        btnShare.setOnClickListener(v -> shareOutput());
        outBtns.addView(btnShare);
        progCard.addView(outBtns);
        root.addView(progCard);

        // 可折叠的运行日志
        LinearLayout logHead = new LinearLayout(this);
        logHead.setOrientation(LinearLayout.HORIZONTAL);
        logHead.setPadding(0, dp(20), 0, dp(8));
        logHead.setGravity(Gravity.CENTER_VERTICAL);
        TextView lt = tv("运行日志", 15, TEXT, true);
        lt.setLayoutParams(new LinearLayout.LayoutParams(0, -2, 1f));
        logHead.addView(lt);
        tvLogToggle = tv("展开 ▾", 12, SUB, false);
        tvLogToggle.setPadding(dp(10), dp(4), 0, dp(4));
        tvLogToggle.setOnClickListener(v -> toggleLog());
        logHead.addView(tvLogToggle);
        root.addView(logHead);

        logContainer = new LinearLayout(this);
        logContainer.setOrientation(LinearLayout.VERTICAL);
        logContainer.setVisibility(View.GONE);
        tvLog = tv("", 11, SUB, false);
        tvLog.setTypeface(Typeface.MONOSPACE);
        tvLog.setMovementMethod(new ScrollingMovementMethod());
        tvLog.setPadding(dp(12), dp(10), dp(12), dp(10));
        ScrollView ls = new ScrollView(this);
        ls.setBackground(bg(CHIP_BG, 10, BORDER));
        ls.setLayoutParams(new LinearLayout.LayoutParams(-1, dp(170)));
        ls.addView(tvLog);
        logContainer.addView(ls);
        root.addView(logContainer);

        setContentView(pageScroll);
        android.content.SharedPreferences prefs = getSharedPreferences("vsr_prefs", MODE_PRIVATE);
        int srIdx = Math.max(0, Math.min(RES_PRESETS.length - 1, prefs.getInt("last_res_idx", 1)));
        int sdIdx = Math.max(0, Math.min(DUR_LABELS.length - 1, prefs.getInt("last_dur_idx", 0)));
        selectRes(srIdx);
        selectModel(0);
        selectDuration(sdIdx);
        String savedModel = prefs.getString("last_model_base", MODELS[0][0]);
        if (savedModel != null) {
            for (int k = 0; k < modelItems.size(); k++) {
                if (modelItems.get(k)[0].equals(savedModel)) { selectModel(k); break; }
            }
        }
        switchPreviewMode(0);
        refreshButtons();
        log("ZHYRS 已启动（" + (isNight ? "深色" : "浅色") + "模式，跟随系统）");

        String savedUriStr = prefs.getString("last_video_uri", null);
        if (savedUriStr != null && pickedVideoUri == null && !intentHasTest(getIntent())) {
            try {
                android.net.Uri savedUri = android.net.Uri.parse(savedUriStr);
                onVideoPicked(savedUri);
            } catch (Exception ignored) {}
        }
        handleIntentExtras(getIntent());
    }

    private LinearLayout previewCol(String labelText, boolean left) {
        LinearLayout col = new LinearLayout(this);
        col.setOrientation(LinearLayout.VERTICAL);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, -2, 1f);
        lp.setMargins(left ? 0 : dp(6), 0, left ? dp(6) : 0, 0);
        col.setLayoutParams(lp);

        TextView t = tv(labelText, 12, SUB, false);
        t.setPadding(0, 0, 0, dp(6));
        col.addView(t);

        ImageView iv = new ImageView(this);
        iv.setScaleType(ImageView.ScaleType.FIT_CENTER);
        iv.setBackground(bg(TRACK, 8));
        iv.setClipToOutline(true);
        iv.setLayoutParams(new LinearLayout.LayoutParams(-1, dp(150)));
        col.addView(iv);
        if (left) ivOrig = iv; else ivSr = iv;
        return col;
    }

    // ---------------- 交互逻辑 ----------------

    private void selectRes(int idx) {
        resIndex = idx;
        targetShortEdge = Integer.parseInt(RES_PRESETS[idx][1]);
        getSharedPreferences("vsr_prefs", MODE_PRIVATE).edit().putInt("last_res_idx", idx).apply();
        for (int i = 0; i < resChips.size(); i++) {
            boolean sel = i == idx;
            TextView c = (TextView) resChips.get(i);
            c.setBackground(glassPillBg(sel, 22));
            c.setTextColor(sel ? TEXT : SUB);
            c.setTypeface(sel ? Typeface.DEFAULT_BOLD : Typeface.DEFAULT);
            if (sel) liquidPop(c);
        }
        refreshResHint();
    }

    private void refreshResHint() {
        if (tvResHint == null) return;
        if (targetShortEdge == 0) {
            tvResHint.setText("输出尺寸：使用模型原生倍率（当前 " + modelScale + " 倍）输出");
        } else {
            int w = inputWGuess, h = inputHGuess;
            double minSide = Math.min(w, h);
            double f = targetShortEdge / minSide;
            int ow = (int) Math.round(w * f) & ~1;
            int oh = (int) Math.round(h * f) & ~1;
            tvResHint.setText("预计输出：" + ow + " × " + oh + "（按视频原比例计算）");
        }
    }

    private void refreshGpuLabel() {
        tvGpuToggle.setText(VideoProcessor.forceCpu ? "稳定 CPU 模式" : "GPU 加速：开");
    }

    private void selectModel(int idx) {
        if (modelItems.isEmpty()) reloadModelItems();
        if (idx < 0 || idx >= modelItems.size()) idx = 0;
        modelIndex = idx;
        selectedModelBase = modelItems.get(idx)[0];
        getSharedPreferences("vsr_prefs", MODE_PRIVATE).edit().putString("last_model_base", selectedModelBase).apply();
        modelScale = Integer.parseInt(modelItems.get(idx)[1]);
        for (int i = 0; i < modelRows.size(); i++) {
            boolean sel = i == idx;
            modelRows.get(i).setBackground(glassCardBg(sel, 20));
            modelChecks.get(i).setVisibility(sel ? View.VISIBLE : View.INVISIBLE);
        }
        if (tvModelHint != null) {
            tvModelHint.setText("AI 原生超分 " + modelScale + " 倍，再按你选的分辨率输出");
        }
        refreshResHint();
    }

    private void selectDuration(int idx) {
        durIndex = idx;
        selectedDuration = DUR_VALUES[idx];
        getSharedPreferences("vsr_prefs", MODE_PRIVATE).edit().putInt("last_dur_idx", idx).apply();
        for (int i = 0; i < durChips.size(); i++) {
            boolean sel = i == idx;
            TextView c = (TextView) durChips.get(i);
            c.setBackground(glassPillBg(sel, 20));
            c.setTextColor(sel ? TEXT : SUB);
            c.setTypeface(sel ? Typeface.DEFAULT_BOLD : Typeface.DEFAULT);
            if (sel) liquidPop(c);
        }
    }

    private void switchPreviewMode(int mode) {
        previewMode = mode;
        if (tvModeFull == null) return;
        tvModeFull.setTextColor(mode == 0 ? TEXT : SUB);
        tvModeDetail.setTextColor(mode == 1 ? TEXT : SUB);
        if (tvModeSplit != null) tvModeSplit.setTextColor(mode == 2 ? TEXT : SUB);
        tvModeFull.setTypeface(mode == 0 ? Typeface.DEFAULT_BOLD : Typeface.DEFAULT);
        tvModeDetail.setTypeface(mode == 1 ? Typeface.DEFAULT_BOLD : Typeface.DEFAULT);
        if (tvModeSplit != null) tvModeSplit.setTypeface(mode == 2 ? Typeface.DEFAULT_BOLD : Typeface.DEFAULT);
        if (compareView != null) compareView.setVisibility(mode == 2 ? View.GONE : View.VISIBLE);
        if (pvRow != null) pvRow.setVisibility(mode == 2 ? View.VISIBLE : View.GONE);
        refreshPreview();
    }

    private void refreshPreview() {
        if (compareView != null && previewMode != 2) {
            if (previewMode == 0) compareView.setImages(thumbOrig, thumbSr);
            else compareView.setImages(thumbCropO, thumbCropS);
        }
        if (pvRow != null && previewMode == 2) {
            if (thumbOrig != null) ivOrig.setImageBitmap(thumbOrig);
            if (thumbSr != null) ivSr.setImageBitmap(thumbSr);
        }
    }

    private void toggleLog() {
        showLog = !showLog;
        logContainer.setVisibility(showLog ? View.VISIBLE : View.GONE);
        tvLogToggle.setText(showLog ? "收起 ▴" : "展开 ▾");
    }

    private void refreshButtons() {
        btnStart.setEnabled(!running);
        btnStart.setAlpha(running ? 0.5f : 1f);
        btnStop.setEnabled(running);
        btnStop.setAlpha(running ? 1f : 0.5f);
    }

    private boolean intentHasTest(Intent intent) {
        return intent != null && (intent.getStringExtra("testVideoPath") != null || intent.getStringExtra("importModelZipPath") != null);
    }

    private void handleIntentExtras(Intent intent) {
        if (intent == null) return;
        if (Intent.ACTION_SEND.equals(intent.getAction())) {
            Uri uri = intent.getParcelableExtra(Intent.EXTRA_STREAM);
            if (uri != null) onVideoPicked(uri);
        }
        String importZipPath = intent.getStringExtra("importModelZipPath");
        if (importZipPath != null) {
            startImportModelZip(android.net.Uri.fromFile(new File(importZipPath)));
        }
        String testPath = intent.getStringExtra("testVideoPath");
        if (testPath != null) {
            String mb = intent.getStringExtra("modelBase");
            if (mb != null) {
                reloadModelItems();
                for (int i = 0; i < modelItems.size(); i++) {
                    if (modelItems.get(i)[0].equals(mb)) { rebuildModelRows(); selectModel(i); break; }
                }
            }
            int se = intent.getIntExtra("targetShortEdge", targetShortEdge);
            for (int i = 0; i < RES_PRESETS.length; i++) {
                if (Integer.parseInt(RES_PRESETS[i][1]) == se) { selectRes(i); break; }
            }
            targetShortEdge = se;
            refreshResHint();
            switchPreviewMode(intent.getIntExtra("previewMode", 0));
            float maxDur = intent.getFloatExtra("maxDuration", -1f);
            if (maxDur >= 0) selectedDuration = maxDur;
            pickedVideoName = new File(testPath).getName();
            tvPickMain.setText(pickedVideoName);
            tvPickSub.setText("测试素材");
            btnChangePick.setVisibility(View.VISIBLE);
            VideoProcessor.currentInputFile = new File(testPath);
            mainHandler.postDelayed(this::startTask, 1200);
        }
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        handleIntentExtras(intent);
    }

    private void openVideoPicker() {
        Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        intent.addCategory(Intent.CATEGORY_OPENABLE);
        intent.setType("video/*");
        try { startActivityForResult(intent, REQ_PICK_VIDEO); }
        catch (Exception e) { Toast.makeText(this, "未找到文件选择器", Toast.LENGTH_SHORT).show(); }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == REQ_PICK_VIDEO && resultCode == RESULT_OK && data != null && data.getData() != null) {
            onVideoPicked(data.getData());
        } else if (requestCode == REQ_PICK_MODEL && resultCode == RESULT_OK && data != null && data.getData() != null) {
            startImportModelZip(data.getData());
        }
    }

    private void reloadModelItems() {
        modelItems.clear();
        for (String[] m : MODELS) modelItems.add(new String[]{m[0], m[1], m[2], m[3]});
        for (CustomModelStore.Record r : CustomModelStore.list(this)) {
            modelItems.add(new String[]{"custom:" + r.id, String.valueOf(r.scale), r.title,
                    "自定义 · " + r.scale + "× · " + CustomModelStore.formatSize(r.bytes) + " · NCNN"});
        }
    }

    private void rebuildModelRows() {
        if (modelListContainer == null) return;
        modelListContainer.removeAllViews();
        modelRows.clear();
        modelChecks.clear();
        for (int i = 0; i < modelItems.size(); i++) {
            final int idx = i;
            final boolean isCustom = modelItems.get(i)[0].startsWith("custom:");
            LinearLayout row = new LinearLayout(this);
            row.setOrientation(LinearLayout.HORIZONTAL);
            row.setGravity(Gravity.CENTER_VERTICAL);
            row.setPadding(dp(16), dp(13), dp(10), dp(13));
            LinearLayout.LayoutParams rLp = new LinearLayout.LayoutParams(-1, -2);
            rLp.setMargins(0, 0, 0, dp(8));
            row.setLayoutParams(rLp);

            TextView check = tv("✓", 15, TEXT, true);
            check.setPadding(0, 0, dp(10), 0);
            row.addView(check);
            modelChecks.add(check);

            LinearLayout texts = new LinearLayout(this);
            texts.setOrientation(LinearLayout.VERTICAL);
            texts.addView(tv(modelItems.get(i)[2], 14, TEXT, true));
            TextView desc = tv(modelItems.get(i)[3], 12, SUB, false);
            desc.setPadding(0, dp(2), 0, 0);
            texts.addView(desc);
            LinearLayout.LayoutParams tLp = new LinearLayout.LayoutParams(0, -2, 1f);
            texts.setLayoutParams(tLp);
            row.addView(texts);

            if (isCustom) {
                TextView del = tv("删除", 12, SUB, true);
                del.setPadding(dp(10), dp(6), dp(6), dp(6));
                final String baseId = modelItems.get(i)[0];
                del.setOnClickListener(v -> {
                    if (running) return;
                    new AlertDialog.Builder(this)
                            .setTitle("删除自定义模型？")
                            .setMessage("将从手机中移除该模型文件，不影响原压缩包。")
                            .setNegativeButton("取消", null)
                            .setPositiveButton("删除", (d, w) -> {
                                CustomModelStore.delete(MainActivity.this, baseId.substring("custom:".length()));
                                boolean stillExists = false;
                                reloadModelItems();
                                rebuildModelRows();
                                for (int k = 0; k < modelItems.size(); k++) {
                                    if (modelItems.get(k)[0].equals(selectedModelBase)) { selectModel(k); stillExists = true; break; }
                                }
                                if (!stillExists) selectModel(0);
                            })
                            .show();
                });
                row.addView(del);
            }

            row.setOnClickListener(v -> { if (!running && !importingModel) { selectModel(idx); liquidPop(row); } });
            modelRows.add(row);
            modelListContainer.addView(row);
        }
    }

    private void openModelZipPicker() {
        if (importingModel || running) return;
        Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        intent.addCategory(Intent.CATEGORY_OPENABLE);
        intent.setType("*/*");
        try { startActivityForResult(intent, REQ_PICK_MODEL); }
        catch (Exception e) { Toast.makeText(this, "未找到文件选择器", Toast.LENGTH_SHORT).show(); }
    }

    private void startImportModelZip(Uri uri) {
        if (importingModel) return;
        importingModel = true;
        tvModelHint.setText("正在解压并试跑验证模型，请稍候…");
        Toast.makeText(this, "开始导入模型，大模型试跑可能需要十几秒", Toast.LENGTH_LONG).show();
        log("开始导入外部模型包…");
        new Thread(() -> {
            try {
                CustomModelStore.Record rec = CustomModelStore.importFromZip(MainActivity.this, uri);
                runOnUiThread(() -> {
                    importingModel = false;
                    reloadModelItems();
                    rebuildModelRows();
                    for (int i = 0; i < modelItems.size(); i++) {
                        if (modelItems.get(i)[0].equals("custom:" + rec.id)) { selectModel(i); break; }
                    }
                    Toast.makeText(this, "模型导入成功：" + rec.title, Toast.LENGTH_LONG).show();
                    log("模型导入成功：" + rec.title + "（" + rec.scale + "×，" + CustomModelStore.formatSize(rec.bytes) + "）");
                    android.util.Log.i("VideoSR_Test", "IMPORT_OK id=" + rec.id + " scale=" + rec.scale);
                });
            } catch (Throwable e) {
                runOnUiThread(() -> {
                    importingModel = false;
                    selectModel(modelIndex);
                    String msg = e.getMessage() != null ? e.getMessage() : "未知错误";
                    new AlertDialog.Builder(this)
                            .setTitle("模型导入失败")
                            .setMessage(msg)
                            .setPositiveButton("知道了", null)
                            .show();
                    log("模型导入失败：" + msg);
                    android.util.Log.i("VideoSR_Test", "IMPORT_FAIL " + msg);
                });
            }
        }).start();
    }

    private void onVideoPicked(Uri uri) {
        if (running) return;
        pickedVideoUri = uri;
        pickedVideoName = queryName(uri);
        try { getContentResolver().takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION); } catch (Exception ignored) {}
        getSharedPreferences("vsr_prefs", MODE_PRIVATE).edit().putString("last_video_uri", uri.toString()).apply();
        tvPickMain.setText(pickedVideoName);
        tvPickSub.setText("正在读取视频信息…");
        btnChangePick.setVisibility(View.VISIBLE);
        tvOutPath.setText("");
        btnPlay.setVisibility(View.GONE);
        btnShare.setVisibility(View.GONE);
        LinearLayout ob = (LinearLayout) btnPlay.getParent();
        if (ob != null) ob.setVisibility(View.GONE);
        log("已选择视频：" + pickedVideoName);

        new Thread(() -> {
            try {
                MediaMetadataRetriever mmr = new MediaMetadataRetriever();
                mmr.setDataSource(this, uri);
                String ws = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH);
                String hs = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT);
                String ds = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION);
                String rs = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION);
                Bitmap frame = mmr.getFrameAtTime(0);
                mmr.release();
                int w = ws != null ? Integer.parseInt(ws) : 0;
                int h = hs != null ? Integer.parseInt(hs) : 0;
                int rot = rs != null ? Integer.parseInt(rs) % 360 : 0;
                if (rot == 90 || rot == 270) { int t = w; w = h; h = t; }
                final int fw = w, fh = h;
                long durMs = ds != null ? Long.parseLong(ds) : 0;
                mainHandler.post(() -> {
                    inputWGuess = Math.max(1, fw);
                    inputHGuess = Math.max(1, fh);
                    refreshResHint();
                    if (frame != null) { ivThumb.setImageBitmap(frame); ivThumb.setVisibility(View.VISIBLE); }
                    tvPickSub.setText(fw + "×" + fh + " · " + String.format(Locale.US, "%.1f 秒", durMs / 1000.0));
                });
            } catch (Exception e) {
                mainHandler.post(() -> tvPickSub.setText("已选视频，可直接开始"));
            }
        }).start();
    }

    private String queryName(Uri uri) {
        String result = null;
        try (Cursor c = getContentResolver().query(uri, null, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                int idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME);
                if (idx >= 0) result = c.getString(idx);
            }
        } catch (Exception ignored) {}
        if (result == null) result = "video.mp4";
        return result;
    }

    private void log(String msg) {
        android.util.Log.i("VideoSRApp", msg);
        runOnUiThread(() -> {
            String stamp = new SimpleDateFormat("HH:mm:ss", Locale.US).format(new Date());
            tvLog.append("[" + stamp + "] " + msg + "\n");
            View parent = (View) tvLog.getParent();
            if (parent != null) parent.post(() -> ((ScrollView) parent).fullScroll(View.FOCUS_DOWN));
        });
    }

    private void startTask() {
        if (running) return;
        if (pickedVideoUri == null && VideoProcessor.currentInputFile == null) {
            Toast.makeText(this, "请先选择视频", Toast.LENGTH_SHORT).show();
            return;
        }
        if (VideoProcessor.hadUncleanRun(this)) {
            VideoProcessor.forceCpu = true;
            refreshGpuLabel();
            Toast.makeText(this, "检测到上次任务异常中断，本次已自动切换稳定 CPU 模式", Toast.LENGTH_LONG).show();
            log("安全保护：上次任务非正常结束，自动改用 CPU 稳定模式运行");
        }
        running = true;
        refreshButtons();
        btnPlay.setVisibility(View.GONE);
        btnShare.setVisibility(View.GONE);
        LinearLayout ob = (LinearLayout) btnPlay.getParent();
        if (ob != null) ob.setVisibility(View.GONE);
        tvOutPath.setText("");
        progressBar.setProgress(0);
        tvPct.setText("0%");
        log("开始：目标分辨率 " + (targetShortEdge == 0 ? "模型原生" : RES_PRESETS[resIndex][0]) + "，" + modelItems.get(modelIndex)[2] + "，" + DUR_LABELS[durIndex]);

        new Thread(() -> {
            try {
                File f;
                if (pickedVideoUri != null) {
                    String path = VideoProcessor.findVideoPath(this, pickedVideoUri);
                    f = new File(path);
                } else {
                    f = VideoProcessor.currentInputFile;
                }
                VideoProcessor.run(this, f, baseName(pickedVideoName), selectedModelBase, modelScale, selectedDuration, targetShortEdge,
                        new VideoProcessor.Callback() {
                            @Override public void onLog(String line) { log(line); }
                            @Override public void onProgress(double percent, int done, int total, double fps, double etaSec, long elapsedSec, String stage) {
                                runOnUiThread(() -> {
                                    tvStage.setText(stage);
                                    tvPct.setText(Math.round(percent) + "%");
                                    progressBar.setProgress((int) (percent * 10));
                                    lastStats = String.format(Locale.US, "已处理 %d/%d 帧 · %.1f 帧/秒 · 预计剩余 %.0f 秒 · 用时 %d 秒",
                                            done, total, fps, etaSec, elapsedSec);
                                    tvStats.setText(lastStats);
                                });
                            }
                            @Override public void onPreview(Bitmap orig, Bitmap sr, Bitmap cropOrig, Bitmap cropSr, int frameIdx, int outW, int outH) {
                                runOnUiThread(() -> {
                                    thumbOrig = orig; thumbSr = sr; thumbCropO = cropOrig; thumbCropS = cropSr;
                                    tvStats.setText(lastStats + "\n输出分辨率：" + outW + " × " + outH);
                                    refreshPreview();
                                });
                            }
                            @Override public void onDone(Uri contentUri, String displayPath, int frames, double elapsedSec, double sizeMB) {
                                runOnUiThread(() -> {
                                    running = false;
                                    refreshButtons();
                                    tvStage.setText("完成 · 已保存到相册");
                                    progressBar.setProgress(1000);
                                    tvPct.setText("100%");
                                    tvStats.setText(String.format(Locale.US, "共 %d 帧 · 用时 %.1f 秒 · 文件大小 %.1f MB", frames, elapsedSec, sizeMB));
                                    outputUri = contentUri;
                                    tvOutPath.setText("✓ 已保存到相册 Movies/VideoSR（点下方播放查看）");
                                    btnPlay.setVisibility(View.VISIBLE);
                                    btnShare.setVisibility(View.VISIBLE);
                                    LinearLayout ob = (LinearLayout) btnPlay.getParent();
                                    if (ob != null) ob.setVisibility(View.VISIBLE);
                                    Toast.makeText(MainActivity.this, "超分完成，已保存到相册", Toast.LENGTH_LONG).show();
                                });
                            }
                            @Override public void onError(String message) {
                                runOnUiThread(() -> {
                                    running = false;
                                    refreshButtons();
                                    tvStage.setText(message.startsWith("已取消") ? "已取消" : "出错：" + message);
                                    Toast.makeText(MainActivity.this, message, Toast.LENGTH_LONG).show();
                                });
                            }
                        });
            } catch (Throwable e) {
                log("任务异常：" + e.getMessage() + "（可在日志中查看）");
                runOnUiThread(() -> {
                    running = false;
                    refreshButtons();
                    tvStage.setText("失败：" + e.getMessage());
                });
            }
        }).start();
    }

    private void playOutput() {
        if (outputUri != null) {
            Intent i = new Intent(Intent.ACTION_VIEW);
            i.setDataAndType(outputUri, "video/mp4");
            i.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
            try { startActivity(i); } catch (Exception e) { Toast.makeText(this, "未找到播放器", Toast.LENGTH_SHORT).show(); }
        }
    }

    private void shareOutput() {
        if (outputUri != null) {
            Intent i = new Intent(Intent.ACTION_SEND);
            i.setType("video/mp4");
            i.putExtra(Intent.EXTRA_STREAM, outputUri);
            i.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
            try { startActivity(Intent.createChooser(i, "分享超分成品")); } catch (Exception e) { Toast.makeText(this, "分享失败", Toast.LENGTH_SHORT).show(); }
        }
    }

    private String baseName(String name) {
        int dot = name.lastIndexOf('.');
        return dot > 0 ? name.substring(0, dot) : name;
    }
}
