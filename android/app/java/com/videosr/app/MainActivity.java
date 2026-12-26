package com.videosr.app;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ContentResolver;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.OpenableColumns;
import android.text.method.ScrollingMovementMethod;
import android.view.Gravity;
import android.view.View;
import android.view.Window;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.Spinner;
import android.widget.TextView;
import android.widget.Toast;

import java.io.File;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;

public class MainActivity extends Activity {
    private static final int REQ_PICK_VIDEO = 1001;

    private final int BG = Color.parseColor("#10131A");
    private final int CARD = Color.parseColor("#1B2030");
    private final int ACCENT = Color.parseColor("#7C5CFF");
    private final int TEXT_MAIN = Color.parseColor("#F2F4FA");
    private final int TEXT_SUB = Color.parseColor("#9AA3B8");

    private String selectedModelBase = "realesr-general-x4v3";
    private int selectedScale = 4;
    private double selectedDuration = 3.0;

    private Uri pickedVideoUri;
    private String pickedVideoName = "";
    private Uri outputUri;

    private Button btnPick, btnStart, btnCancel, btnPlay;
    private TextView tvSelected, tvStage, tvStats, tvLog, tvOutPath, tvStatsLine;
    private ProgressBar progressBar;
    private ImageView ivOrig, ivSr;
    private ScrollView logScroll;
    private volatile boolean running = false;

    private GradientDrawable roundBg(int color, float radiusDp) {
        GradientDrawable gd = new GradientDrawable();
        gd.setColor(color);
        gd.setCornerRadius(radiusDp * getResources().getDisplayMetrics().density);
        return gd;
    }

    private LinearLayout card() {
        LinearLayout l = new LinearLayout(this);
        l.setOrientation(LinearLayout.VERTICAL);
        int p = dp(12);
        l.setPadding(p, p, p, p);
        l.setBackground(roundBg(CARD, 14));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2);
        lp.setMargins(0, dp(8), 0, dp(8));
        l.setLayoutParams(lp);
        return l;
    }

    private TextView label(String text, float sp, int color, boolean bold) {
        TextView t = new TextView(this);
        t.setText(text);
        t.setTextSize(sp);
        t.setTextColor(color);
        if (bold) t.setTypeface(Typeface.DEFAULT_BOLD);
        return t;
    }

    private int dp(int v) {
        return (int) (v * getResources().getDisplayMetrics().density + 0.5f);
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        Window w = getWindow();
        w.setStatusBarColor(BG);
        w.setNavigationBarColor(BG);

        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(BG);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(14), dp(14), dp(14), dp(24));
        scroll.addView(root);

        root.addView(label("VideoSR · 本地 AI 视频超分", 21, TEXT_MAIN, true));
        TextView sub = label("Real-ESRGAN 通用高画质增强 · 手机本地推理 · 完成后保存到相册/Movies/VideoSR", 12, TEXT_SUB, false);
        LinearLayout.LayoutParams subLp = new LinearLayout.LayoutParams(-1, -2);
        subLp.setMargins(0, dp(4), 0, dp(8));
        sub.setLayoutParams(subLp);
        root.addView(sub);

        // 选视频卡片
        LinearLayout pickCard = card();
        btnPick = makeButton("点击添加素材（选择视频）", ACCENT, Color.WHITE);
        btnPick.setOnClickListener(v -> { if (!running) openVideoPicker(); });
        pickCard.addView(btnPick);
        tvSelected = label("尚未选择视频，也可以从相册直接「分享」视频到本 App", 13, TEXT_SUB, false);
        tvSelected.setPadding(0, dp(8), 0, 0);
        pickCard.addView(tvSelected);
        root.addView(pickCard);

        // 参数卡片
        LinearLayout optCard = card();
        optCard.addView(label("AI 超分模型", 12, TEXT_SUB, false));
        Spinner spModel = new Spinner(this);
        String[] models = {"通用高画质增强 · 4倍 [推荐 · 最快]", "轻量视频模型 · 2倍 [极速]", "轻量视频模型 · 3倍", "轻量视频模型 · 4倍", "动漫增强模型 · 4倍 [较慢]"};
        ArrayAdapter<String> mAdapter = new ArrayAdapter<String>(this, android.R.layout.simple_spinner_item, models) {
            @Override public View getView(int position, View convertView, android.view.ViewGroup parent) {
                View v = super.getView(position, convertView, parent);
                ((TextView) v).setTextColor(TEXT_MAIN);
                return v;
            }
            @Override public View getDropDownView(int position, View convertView, android.view.ViewGroup parent) {
                View v = super.getDropDownView(position, convertView, parent);
                v.setBackgroundColor(CARD);
                ((TextView) v).setTextColor(TEXT_MAIN);
                return v;
            }
        };
        mAdapter.setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item);
        spModel.setAdapter(mAdapter);
        spModel.setBackground(roundBg(Color.parseColor("#252B40"), 8));
        spModel.setOnItemSelectedListener(new android.widget.AdapterView.OnItemSelectedListener() {
            @Override public void onItemSelected(android.widget.AdapterView<?> parent, View view, int position, long id) {
                if (position == 0) { selectedModelBase = "realesr-general-x4v3"; selectedScale = 4; }
                else if (position == 1) { selectedModelBase = "realesr-animevideov3-x2"; selectedScale = 2; }
                else if (position == 2) { selectedModelBase = "realesr-animevideov3-x3"; selectedScale = 3; }
                else if (position == 3) { selectedModelBase = "realesr-animevideov3-x4"; selectedScale = 4; }
                else { selectedModelBase = "realesrgan-x4plus-anime"; selectedScale = 4; }
            }
            @Override public void onNothingSelected(android.widget.AdapterView<?> parent) {}
        });
        optCard.addView(spModel);

        TextView space = label("试跑范围", 12, TEXT_SUB, false);
        space.setPadding(0, dp(8), 0, 0);
        optCard.addView(space);
        Spinner spDur = new Spinner(this);
        String[] durs = {"仅试跑前 3 秒（极速看效果）", "仅试跑前 5 秒", "仅试跑前 10 秒", "仅试跑前 30 秒", "处理完整视频"};
        ArrayAdapter<String> dAdapter = new ArrayAdapter<String>(this, android.R.layout.simple_spinner_item, durs) {
            @Override public View getView(int position, View convertView, android.view.ViewGroup parent) {
                View v = super.getView(position, convertView, parent);
                ((TextView) v).setTextColor(TEXT_MAIN);
                return v;
            }
            @Override public View getDropDownView(int position, View convertView, android.view.ViewGroup parent) {
                View v = super.getDropDownView(position, convertView, parent);
                v.setBackgroundColor(CARD);
                ((TextView) v).setTextColor(TEXT_MAIN);
                return v;
            }
        };
        dAdapter.setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item);
        spDur.setAdapter(dAdapter);
        spDur.setOnItemSelectedListener(new android.widget.AdapterView.OnItemSelectedListener() {
            @Override public void onItemSelected(android.widget.AdapterView<?> parent, View view, int position, long id) {
                double[] vals = {3, 5, 10, 30, 0};
                selectedDuration = vals[position];
            }
            @Override public void onNothingSelected(android.widget.AdapterView<?> parent) {}
        });
        optCard.addView(spDur);

        LinearLayout btnRow = new LinearLayout(this);
        btnRow.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams rowLp = new LinearLayout.LayoutParams(-1, -2);
        rowLp.setMargins(0, dp(10), 0, 0);
        btnRow.setLayoutParams(rowLp);
        btnStart = makeButton("开始 AI 超分", ACCENT, Color.WHITE);
        LinearLayout.LayoutParams sLp = new LinearLayout.LayoutParams(0, dp(46), 1f);
        sLp.setMargins(0, 0, dp(6), 0);
        btnStart.setLayoutParams(sLp);
        btnStart.setOnClickListener(v -> startTask());
        btnCancel = makeButton("停止", Color.parseColor("#A32D3E"), Color.WHITE);
        btnCancel.setLayoutParams(sLp);
        btnCancel.setEnabled(false);
        btnCancel.setOnClickListener(v -> { if (running) VideoProcessor.cancel(); });
        btnRow.addView(btnStart);
        btnRow.addView(btnCancel);
        optCard.addView(btnRow);
        root.addView(optCard);

        // 进度与预览卡片
        LinearLayout progCard = card();
        LinearLayout stageRow = new LinearLayout(this);
        stageRow.setOrientation(LinearLayout.HORIZONTAL);
        tvStage = label("等待素材", 15, TEXT_MAIN, true);
        LinearLayout.LayoutParams stLp = new LinearLayout.LayoutParams(0, -2, 1f);
        tvStage.setLayoutParams(stLp);
        tvStats = label("0%", 20, Color.parseColor("#9B82FF"), true);
        stageRow.addView(tvStage);
        stageRow.addView(tvStats);
        progCard.addView(stageRow);

        progressBar = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        progressBar.setMax(1000);
        progressBar.setProgress(0);
        LinearLayout.LayoutParams pbLp = new LinearLayout.LayoutParams(-1, dp(10));
        pbLp.setMargins(0, dp(8), 0, dp(6));
        progressBar.setLayoutParams(pbLp);
        progCard.addView(progressBar);

        tvStatsLine = label("帧数: 0 | 速度: 0 帧/秒", 12, TEXT_SUB, false);
        progCard.addView(tvStatsLine);

        LinearLayout previewRow = new LinearLayout(this);
        previewRow.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams prLp = new LinearLayout.LayoutParams(-1, dp(180));
        prLp.setMargins(0, dp(10), 0, 0);
        previewRow.setLayoutParams(prLp);

        ivOrig = new ImageView(this);
        ivOrig.setScaleType(ImageView.ScaleType.FIT_CENTER);
        ivOrig.setBackgroundColor(Color.BLACK);
        LinearLayout.LayoutParams ivLp = new LinearLayout.LayoutParams(0, -1, 1f);
        ivLp.setMargins(0, 0, dp(4), 0);
        ivOrig.setLayoutParams(ivLp);

        ivSr = new ImageView(this);
        ivSr.setScaleType(ImageView.ScaleType.FIT_CENTER);
        ivSr.setBackgroundColor(Color.BLACK);
        LinearLayout.LayoutParams ivLp2 = new LinearLayout.LayoutParams(0, -1, 1f);
        ivLp2.setMargins(dp(4), 0, 0, 0);
        ivSr.setLayoutParams(ivLp2);

        previewRow.addView(ivOrig);
        previewRow.addView(ivSr);
        progCard.addView(previewRow);

        TextView hint = label("左：原始画面    右：AI 实时超分后画面", 11, TEXT_SUB, false);
        hint.setGravity(Gravity.CENTER);
        progCard.addView(hint);

        tvOutPath = label("", 13, Color.parseColor("#5ED897"), true);
        tvOutPath.setPadding(0, dp(8), 0, 0);
        progCard.addView(tvOutPath);

        btnPlay = makeButton("播放超分成品", Color.parseColor("#2C7A57"), Color.WHITE);
        btnPlay.setVisibility(View.GONE);
        LinearLayout.LayoutParams playLp = new LinearLayout.LayoutParams(-1, dp(44));
        playLp.setMargins(0, dp(8), 0, 0);
        btnPlay.setLayoutParams(playLp);
        btnPlay.setOnClickListener(v -> {
            if (outputUri != null) {
                Intent i = new Intent(Intent.ACTION_VIEW);
                i.setDataAndType(outputUri, "video/mp4");
                i.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
                try { startActivity(i); } catch (Exception e) { Toast.makeText(this, "未找到播放器", Toast.LENGTH_SHORT).show(); }
            }
        });
        progCard.addView(btnPlay);
        root.addView(progCard);

        // 日志卡片
        LinearLayout logCard = card();
        logCard.addView(label("AI 实时日志", 14, TEXT_MAIN, true));
        tvLog = label("", 11, TEXT_SUB, false);
        tvLog.setTypeface(Typeface.MONOSPACE);
        tvLog.setMovementMethod(new ScrollingMovementMethod());
        logScroll = new ScrollView(this);
        logScroll.setBackgroundColor(Color.parseColor("#11141D"));
        LinearLayout.LayoutParams lsLp = new LinearLayout.LayoutParams(-1, dp(170));
        lsLp.setMargins(0, dp(8), 0, 0);
        logScroll.setLayoutParams(lsLp);
        logScroll.addView(tvLog);
        logCard.addView(logScroll);
        root.addView(logCard);

        setContentView(scroll);
        log("App 已启动。选好视频后默认先跑 3 秒，方便快速对比效果。");

        // 处理分享进来的视频
        Intent intent = getIntent();
        if (Intent.ACTION_SEND.equals(intent.getAction())) {
            Uri uri = intent.getParcelableExtra(Intent.EXTRA_STREAM);
            if (uri != null) onVideoPicked(uri);
        }
        String testPath = intent.getStringExtra("testVideoPath");
        if (testPath != null) {
            String mb = intent.getStringExtra("modelBase");
            if (mb != null) selectedModelBase = mb;
            selectedScale = intent.getIntExtra("scale", selectedScale);
            pickedVideoName = new File(testPath).getName();
            tvSelected.setText("已选视频（测试）：" + pickedVideoName);
            tvSelected.setTextColor(TEXT_MAIN);
            VideoProcessor.currentInputFile = new File(testPath);
            new android.os.Handler(android.os.Looper.getMainLooper()).postDelayed(this::startTask, 1500);
        }
    }

    private Button makeButton(String text, int bg, int fg) {
        Button b = new Button(this);
        b.setText(text);
        b.setTextColor(fg);
        b.setTextSize(14);
        b.setBackground(roundBg(bg, 10));
        return b;
    }

    private void openVideoPicker() {
        Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        intent.addCategory(Intent.CATEGORY_OPENABLE);
        intent.setType("video/*");
        try {
            startActivityForResult(intent, REQ_PICK_VIDEO);
        } catch (Exception e) {
            Toast.makeText(this, "未找到文件选择器", Toast.LENGTH_SHORT).show();
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == REQ_PICK_VIDEO && resultCode == RESULT_OK && data != null && data.getData() != null) {
            onVideoPicked(data.getData());
        }
    }

    private void onVideoPicked(Uri uri) {
        pickedVideoUri = uri;
        pickedVideoName = queryName(uri);
        try { getContentResolver().takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION); } catch (Exception ignored) {}
        tvSelected.setText("已选视频：" + pickedVideoName);
        tvSelected.setTextColor(TEXT_MAIN);
        tvOutPath.setText("");
        btnPlay.setVisibility(View.GONE);
        log("已选择素材：" + pickedVideoName);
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
            logScroll.post(() -> logScroll.fullScroll(View.FOCUS_DOWN));
        });
    }

    private void startTask() {
        if (running) return;
        if (pickedVideoUri == null && VideoProcessor.currentInputFile == null) {
            Toast.makeText(this, "请先点击「添加素材」选择视频", Toast.LENGTH_SHORT).show();
            return;
        }
        running = true;
        btnStart.setEnabled(false);
        btnCancel.setEnabled(true);
        btnPlay.setVisibility(View.GONE);
        tvOutPath.setText("");
        progressBar.setProgress(0);
        tvStats.setText("0%");
        log("======== 开始超分任务 ========");

        new Thread(() -> {
            try {
                File f;
                if (pickedVideoUri != null) {
                    String path = VideoProcessor.findVideoPath(this, pickedVideoUri);
                    f = new File(path);
                } else {
                    f = VideoProcessor.currentInputFile;
                }
                VideoProcessor.run(this, f, baseName(pickedVideoName), selectedModelBase, selectedScale, selectedDuration,
                        new VideoProcessor.Callback() {
                            @Override public void onLog(String line) { log(line); }
                            @Override public void onProgress(double percent, int done, int total, double fps, double etaSec, long elapsedSec, String stage) {
                                runOnUiThread(() -> {
                                    tvStage.setText(stage);
                                    tvStats.setText(Math.round(percent) + "%");
                                    progressBar.setProgress((int) (percent * 10));
                                    tvStatsLine.setText(String.format(Locale.US, "已处理: %d/%d 帧 | 速度: %.1f 帧/秒 | 剩余: %.0f 秒 | 用时: %d 秒",
                                            done, total, fps, etaSec, elapsedSec));
                                });
                            }
                            @Override public void onPreview(android.graphics.Bitmap orig, android.graphics.Bitmap sr, int frameIdx, int outW, int outH) {
                                runOnUiThread(() -> {
                                    ivOrig.setImageBitmap(orig);
                                    ivSr.setImageBitmap(sr);
                                });
                            }
                            @Override public void onDone(Uri contentUri, String displayPath, int frames, double elapsedSec, double sizeMB) {
                                runOnUiThread(() -> {
                                    running = false;
                                    btnStart.setEnabled(true);
                                    btnCancel.setEnabled(false);
                                    tvStage.setText("完成 · 已保存到相册");
                                    progressBar.setProgress(1000);
                                    tvStats.setText("100%");
                                    outputUri = contentUri;
                                    tvOutPath.setText("已保存：" + displayPath + String.format(Locale.US, " (%.1f MB, %d 帧, %.1f 秒)", sizeMB, frames, elapsedSec));
                                    btnPlay.setVisibility(View.VISIBLE);
                                    Toast.makeText(MainActivity.this, "超分完成，已保存到相册/VideoSR", Toast.LENGTH_LONG).show();
                                });
                            }
                            @Override public void onError(String message) {
                                runOnUiThread(() -> {
                                    running = false;
                                    btnStart.setEnabled(true);
                                    btnCancel.setEnabled(false);
                                    tvStage.setText(message.startsWith("已取消") ? "已取消" : "出错：" + message);
                                    Toast.makeText(MainActivity.this, message, Toast.LENGTH_LONG).show();
                                });
                            }
                        });
            } catch (Exception e) {
                log("任务异常：" + e.getMessage());
                runOnUiThread(() -> {
                    running = false;
                    btnStart.setEnabled(true);
                    btnCancel.setEnabled(false);
                    tvStage.setText("失败：" + e.getMessage());
                });
            }
        }).start();
    }

    private String baseName(String name) {
        int dot = name.lastIndexOf('.');
        return dot > 0 ? name.substring(0, dot) : name;
    }
}
