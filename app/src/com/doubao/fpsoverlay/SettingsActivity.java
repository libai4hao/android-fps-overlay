package com.doubao.fpsoverlay;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.Settings;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileInputStream;
import java.io.InputStreamReader;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;

/**
 * 设置页：位置、关闭浮层、状态自检（权限 / 采集 / 历史）、关于。
 *
 * 自检放在这里的理由：浮层不显示或历史没数据时，第一件事就是看"采集进程还在不在、悬浮窗权限
 * 有没有被 ROM 收回"。以前这些只能靠 adb，用户和排查的人都要来回问。
 */
public class SettingsActivity extends Activity {

    private static final int C_BG = 0xFF101215;
    private static final int C_CARD = 0xFF1C1C1E;
    private static final int C_TEXT = 0xFFFFFFFF;
    private static final int C_DIM = 0xFF9A9A9A;
    private static final int C_ACCENT = 0xFF7BD88F;
    private static final int C_WARN = 0xFFFFB86B;
    private static final int C_DANGER = 0xFFFF7B72;

    private String[][] items = new String[][]{
            {"左上角", "top_left"},
            {"右上角", "top_right"},
            {"左下角", "bottom_left"},
            {"右下角", "bottom_right"},
            {"顶部居中", "top_center"},
            {"右侧居中", "mid_right"}
    };

    private LinearLayout grid;
    private LinearLayout statusBox;
    private String curPos = "";

    private int dp(float v) {
        return (int) TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v,
                getResources().getDisplayMetrics());
    }

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        requestWindowFeature(android.view.Window.FEATURE_NO_TITLE);
        getWindow().setStatusBarColor(C_BG);
        getWindow().setNavigationBarColor(C_BG);
        setContentView(build());
    }

    @Override
    protected void onResume() {
        super.onResume();
        // 授权是从系统页返回的，回来必须重算
        refresh();
    }

    private View build() {
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(C_BG);
        root.setPadding(dp(16), dp(14), dp(16), dp(12));

        LinearLayout bar = new LinearLayout(this);
        bar.setOrientation(LinearLayout.HORIZONTAL);
        bar.setGravity(Gravity.CENTER_VERTICAL);
        bar.addView(chip("返回", new View.OnClickListener() {
            @Override public void onClick(View v) { finish(); }
        }));
        TextView title = tv("设置", 17, C_TEXT, true);
        LinearLayout.LayoutParams tp = new LinearLayout.LayoutParams(0,
                LinearLayout.LayoutParams.WRAP_CONTENT, 1);
        tp.leftMargin = dp(4);
        bar.addView(title, tp);
        root.addView(bar);

        ScrollView sv = new ScrollView(this);
        LinearLayout body = new LinearLayout(this);
        body.setOrientation(LinearLayout.VERTICAL);
        body.setPadding(0, dp(12), 0, dp(24));
        sv.addView(body);
        root.addView(sv);

        // ---- 位置
        body.addView(section("浮层位置"));
        grid = new LinearLayout(this);
        grid.setOrientation(LinearLayout.VERTICAL);
        body.addView(grid);

        // ---- 关闭
        TextView off = btn("关闭浮层", C_DANGER, 0x2AFF7B72, new View.OnClickListener() {
            @Override public void onClick(View v) {
                boolean saved = writePos("off");
                startForegroundService(new Intent(SettingsActivity.this, OverlayService.class)
                        .putExtra("pos", "off"));
                if (!saved) {
                    Toast.makeText(SettingsActivity.this, "pos.txt 没写成功，重启后浮层可能会回来",
                            Toast.LENGTH_LONG).show();
                } else {
                    Toast.makeText(SettingsActivity.this, "浮层已关闭", Toast.LENGTH_SHORT).show();
                }
            }
        });
        off.setPadding(0, dp(12), 0, dp(12));
        LinearLayout.LayoutParams olp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        olp.topMargin = dp(10);
        olp.bottomMargin = dp(2);
        body.addView(off, olp);

        // ---- 状态自检
        body.addView(section("状态自检"));
        statusBox = new LinearLayout(this);
        statusBox.setOrientation(LinearLayout.VERTICAL);
        statusBox.setPadding(dp(13), dp(12), dp(13), dp(12));
        GradientDrawable g = new GradientDrawable();
        g.setColor(C_CARD);
        g.setCornerRadius(dp(12));
        statusBox.setBackground(g);
        body.addView(statusBox);

        // ---- 关于
        body.addView(section("关于"));
        LinearLayout about = card();
        about.addView(tv("帧率浮层 " + version(), 13, C_TEXT, false));
        TextView desc = tv("不申请存储权限、不联网、不采集内容：只读系统帧统计与前台包名，"
                + "数据全部留在本机。历史文件保留 30 天后自动清理。", 12, C_DIM, false);
        desc.setPadding(0, dp(6), 0, dp(6));
        about.addView(desc);
        TextView dir = tv("历史目录：\n" + new File(OverlayService.dataDir(this), "history").getAbsolutePath(),
                11, C_DIM, false);
        dir.setTextIsSelectable(true);
        about.addView(dir);
        body.addView(about);
        return root;
    }

    private void refresh() {
        curPos = readPos();
        grid.removeAllViews();
        LinearLayout row = null;
        for (int i = 0; i < items.length; i++) {
            if (i % 2 == 0) {
                row = new LinearLayout(this);
                row.setOrientation(LinearLayout.HORIZONTAL);
                row.setGravity(Gravity.CENTER);
                LinearLayout.LayoutParams rp = new LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                rp.topMargin = dp(6);
                grid.addView(row, rp);
            }
            final String label = items[i][0], pos = items[i][1];
            boolean on = pos.equals(curPos);
            TextView t = btn(label + (on ? " ✓" : ""), C_TEXT, on ? 0x337BD88F : 0x22FFFFFF,
                    new View.OnClickListener() {
                        @Override public void onClick(View v) {
                            boolean saved = writePos(pos);
                            startForegroundService(new Intent(SettingsActivity.this, OverlayService.class)
                                    .putExtra("pos", pos));
                            if (!saved) {
                                Toast.makeText(SettingsActivity.this,
                                        "位置没能保存（重启后可能失效），浮层本轮仍会切换",
                                        Toast.LENGTH_LONG).show();
                            }
                            refresh();
                        }
                    });
            LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(0,
                    LinearLayout.LayoutParams.WRAP_CONTENT, 1);
            p.rightMargin = dp(6);
            row.addView(t, p);
        }

        statusBox.removeAllViews();
        boolean overlay = Settings.canDrawOverlays(this);
        boolean notify = Build.VERSION.SDK_INT < 33 || checkSelfPermission(
                Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED;
        boolean collecting = HistorySource.collecting(this);

        addStatus("悬浮窗权限", overlay ? "已授权" : "未授权", overlay ? C_ACCENT : C_DANGER,
                overlay ? null : new View.OnClickListener() {
                    @Override public void onClick(View v) {
                        try {
                            startActivity(new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                                    Uri.parse("package:" + getPackageName())));
                        } catch (Throwable t) {
                            Toast.makeText(SettingsActivity.this, "打不开系统授权页",
                                    Toast.LENGTH_SHORT).show();
                        }
                    }
                });
        addStatus("通知权限", notify ? "已授权" : "未授权（不影响浮层）", notify ? C_ACCENT : C_WARN,
                notify ? null : new View.OnClickListener() {
                    @Override public void onClick(View v) {
                        if (Build.VERSION.SDK_INT >= 33) {
                            requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, 1);
                        }
                    }
                });
        // 浮层服务与采集脚本是两条独立的链路：服务在跑不代表 shell 采集还活着，反之亦然。
        // 以前合成一行"采集"，点了还会去起服务，说的和做的不是一件事。
        long beat = overlayBeat();
        boolean svc = beat > 0 && (System.currentTimeMillis() / 1000 - beat) <= 30;
        addStatus("浮层服务", svc ? "运行中" : "未运行", svc ? C_ACCENT : C_WARN,
                new View.OnClickListener() {
                    @Override public void onClick(View v) {
                        startForegroundService(new Intent(SettingsActivity.this, OverlayService.class));
                        Toast.makeText(SettingsActivity.this, "已尝试拉起浮层", Toast.LENGTH_SHORT).show();
                        refreshLater();
                    }
                });
        addStatus("采集脚本", collecting ? "运行中" : "未运行", collecting ? C_ACCENT : C_WARN,
                new View.OnClickListener() {
                    @Override public void onClick(View v) {
                        // 采集是 adb shell 里的进程，App 无权拉起：只能提示去电脑端重跑
                        Toast.makeText(SettingsActivity.this,
                                collecting ? "采集在跑，数据每秒写一行"
                                        : "采集由电脑端 start-mobile 启动，重跑那一步即可",
                                Toast.LENGTH_LONG).show();
                    }
                });

        int files = 0;
        long bytes = 0;
        long newest = 0;
        File hd = HistorySource.dir(this);
        File[] list = hd.isDirectory() ? hd.listFiles() : null;
        if (list != null) {
            for (File f : list) {
                if (f.isFile() && HistorySource.dateOf(f.getName()) != null) {
                    files++;
                    bytes += f.length();
                    if (f.lastModified() > newest) newest = f.lastModified();
                }
            }
        }
        addStatus("历史文件", files + " 个 · " + (bytes / 1024) + " KB", C_TEXT, null);
        // 用历史文件的 mtime 而不是 fps.txt：fps.txt 只在游戏前台才每 2 秒写，
        // 桌面上读它永远停在最后一次对局，看起来像"采集停了"
        addStatus("最新数据", newest > 0
                ? new SimpleDateFormat("HH:mm:ss", Locale.US).format(new Date(newest))
                : "还没有数据", newest > 0 ? C_TEXT : C_WARN, null);
    }

    private void refreshLater() {
        new android.os.Handler(android.os.Looper.getMainLooper()).postDelayed(new Runnable() {
            @Override public void run() { refresh(); }
        }, 2500);
    }

    /** overlay.state 里的 beat（秒）；文件没有或读不出时返回 -1 */
    private long overlayBeat() {
        File f = new File(OverlayService.dataDir(this), "overlay.state");
        BufferedReader r = null;
        try {
            r = new BufferedReader(new InputStreamReader(new FileInputStream(f), "UTF-8"));
            String line;
            while ((line = r.readLine()) != null) {
                if (line.startsWith("beat=")) {
                    return Long.parseLong(line.substring(5).trim());
                }
            }
        } catch (Throwable ignored) {
        } finally {
            if (r != null) {
                try { r.close(); } catch (Throwable ignored) { }
            }
        }
        return -1;
    }

    private void addStatus(String k, String v, int color, View.OnClickListener click) {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(0, dp(5), 0, dp(5));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0,
                LinearLayout.LayoutParams.WRAP_CONTENT, 1);
        row.addView(tv(k, 13, C_DIM, false), lp);
        TextView right = tv(v, 13, color, true);
        row.addView(right);
        if (click != null) {
            right.setPadding(dp(6), dp(2), 0, dp(2));
            right.setOnClickListener(click);
            row.setOnClickListener(click);
        }
        statusBox.addView(row);
    }

    private String readPos() {
        File f = new File(OverlayService.dataDir(this), "pos.txt");
        BufferedReader r = null;
        try {
            r = new BufferedReader(new InputStreamReader(new FileInputStream(f), "UTF-8"));
            String line = r.readLine();
            return line == null ? "" : line.trim();
        } catch (Throwable t) {
            return "";
        } finally {
            if (r != null) {
                try { r.close(); } catch (Throwable ignored) { }
            }
        }
    }

    private boolean writePos(String pos) {
        return PosFile.save(OverlayService.dataDir(this), pos) == PosFile.Result.OK;
    }

    private String version() {
        try {
            return getPackageManager().getPackageInfo(getPackageName(), 0).versionName;
        } catch (Throwable t) {
            return "";
        }
    }

    private TextView section(String text) {
        TextView t = tv(text, 12, C_DIM, false);
        t.setPadding(dp(2), dp(16), 0, dp(8));
        return t;
    }

    private LinearLayout card() {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(13), dp(12), dp(13), dp(12));
        GradientDrawable g = new GradientDrawable();
        g.setColor(C_CARD);
        g.setCornerRadius(dp(12));
        box.setBackground(g);
        return box;
    }

    private TextView tv(String text, int size, int color, boolean bold) {
        TextView t = new TextView(this);
        t.setText(text);
        t.setTextSize(size);
        t.setTextColor(color);
        t.setIncludeFontPadding(false);
        if (bold) t.setTypeface(android.graphics.Typeface.DEFAULT_BOLD);
        return t;
    }

    private TextView chip(String text, View.OnClickListener click) {
        TextView t = tv(text, 13, C_TEXT, false);
        t.setGravity(Gravity.CENTER);
        t.setPadding(dp(10), dp(7), dp(10), dp(7));
        GradientDrawable g = new GradientDrawable();
        g.setColor(0x22FFFFFF);
        g.setCornerRadius(dp(9));
        t.setBackground(g);
        t.setOnClickListener(click);
        return t;
    }

    private TextView btn(String text, int color, int bg, View.OnClickListener click) {
        TextView t = tv(text, 14, color, false);
        t.setGravity(Gravity.CENTER);
        t.setPadding(0, dp(11), 0, dp(11));
        GradientDrawable g = new GradientDrawable();
        g.setColor(bg);
        g.setCornerRadius(dp(10));
        t.setBackground(g);
        t.setOnClickListener(click);
        return t;
    }
}
