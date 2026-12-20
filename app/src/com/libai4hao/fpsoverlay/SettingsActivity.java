package com.libai4hao.fpsoverlay;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.Settings;
import android.util.Log;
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
import java.io.RandomAccessFile;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;

import rikka.shizuku.Shizuku;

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
    private LinearLayout modeRow;
    private LinearLayout statusBox;
    /** 「停止采集 / 恢复采集」按钮：文案随 collect.txt 变 */
    private TextView collectBtn;
    private String curPos = "";
    private String curMode = "";
    /** 上一轮后台取到的 Shizuku 状态；null = 还没取到（首帧显示"检测中…"） */
    private volatile ShizukuBridge.State shzStateCache;
    /** 自检区里 Shizuku 那一行的右值，后台取到状态后就地改它，不整页重画 */
    private TextView shzValue;
    /** 上一轮后台读到的 fpsd.log 末尾几行：重画时先用它顶上，免得每次进设置页都闪一下"读取中…" */
    private volatile String logTailCache;

    // ---- 1.8.2 性能项（M6）：refresh() 读文件挪后台线程 ----
    /** 上一轮采集开关（collect.txt = off）；采集按钮点击时直接用它算下一个值，不在主线程再读文件 */
    private volatile boolean curCollectOff;
    /** 每次 refresh 自增；后台读完回主线程时若已不是最新一轮就丢弃，防止慢 FUSE 把新状态盖回旧的 */
    private volatile int refreshSeq;

    /** refresh() 后台线程采集的文件快照：全是不可变值，主线程只拿它渲染 */
    private static final class Snap {
        String pos;
        boolean collectOff;
        String mode;
        boolean collecting;
        long beat;
        String scriptVer;
        int histFiles;
        long histBytes;
        long histNewest;
    }

    // ---- 应用更新（1.8.0）：手动检查 GitHub 最新 Release → 下载校验 → 系统安装器 ----
    // 状态放 static：下载在后台线程跑，退出设置页再进来时要能接上进度，而不是回到空闲、
    // 再点一次「下载并安装」跟原线程抢同一个 app.apk.part。updBusy 是进程级单飞闸；
    // 所有状态只在主线程渲染，后台线程改完静态字段后统一用 notifyUpdate() 通知活着的设置页。
    private static final int UPD_IDLE = 0;
    private static final int UPD_CHECKING = 1;
    private static final int UPD_LATEST = 2;
    private static final int UPD_FOUND = 3;
    private static final int UPD_DOWNLOADING = 4;
    private static final int UPD_DOWNLOADED = 5;
    private static final int UPD_ERROR = 6;
    /**
     * 1.8.2 起：安装包校验没过（签名与本机不一致 / 读不出签名 / 文件损坏）。终态，不参与
     * syncUpdateCache 的自动切换——缓存里的那个包已经被判不可装，回到设置页时不能被
     * "有缓存的已下载包"覆盖成 UPD_DOWNLOADED 再让人点一次安装（1.8.0/1.8.1 的提示就是这样
     * 一离开设置页就消失的）。只能由用户点「重新检查」离开这个状态。
     */
    private static final int UPD_BLOCKED = 7;
    private static final String MSG_ALLOW_INSTALL = "请先允许「帧率浮层」安装未知应用，返回后再点安装";
    private static final Object UPD_LOCK = new Object();
    private static final android.os.Handler UPD_MAIN =
            new android.os.Handler(android.os.Looper.getMainLooper());
    private static volatile int updState = UPD_IDLE;
    private static volatile String updMsg = "";
    private static volatile AppUpdate.Release updRelease;
    private static volatile String updCachedVersion = "";
    private static volatile boolean updCancel;
    private static volatile boolean updBusy;
    /** 「安装」点下后正在后台比签名，防连点拉起两次系统安装器 */
    private static volatile boolean updInstalling;
    /** 当前还活着的设置页（弱引用：退出后自动失效，后台线程不会攥着旧 Activity 不放） */
    private static java.lang.ref.WeakReference<SettingsActivity> updScreen;
    private TextView updStatus;
    private TextView updBtn;
    /** 已下载状态下的次要按钮「重新检查」：缓存里有新版时仍能发现更新的发布 */
    private TextView updBtn2;

    /** Shizuku 授权结果回来时刷新自检区（授权框是另一个应用画的，只能等回调） */
    private final Shizuku.OnRequestPermissionResultListener permListener =
            new Shizuku.OnRequestPermissionResultListener() {
                @Override
                public void onRequestPermissionResult(int requestCode, int grantResult) {
                    if (requestCode != ShizukuBridge.REQ_CODE) return;
                    Toast.makeText(SettingsActivity.this,
                            grantResult == PackageManager.PERMISSION_GRANTED ? "Shizuku 已授权" : "Shizuku 授权被拒",
                            Toast.LENGTH_SHORT).show();
                    refresh();
                }
            };

    /** 用户可能在设置页停留时去启动 Shizuku，服务一起来这条回调就会触发 */
    private final Shizuku.OnBinderReceivedListener binderListener =
            new Shizuku.OnBinderReceivedListener() {
                @Override
                public void onBinderReceived() {
                    refresh();
                }
            };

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
        // 这些回调必须在有界面的 Activity 里注册；Shizuku 没装时类仍在 dex 里，
        // 但 pingBinder 之类的调用会走进去，统一包一层 try 免得设置页打不开。
        try {
            Shizuku.addRequestPermissionResultListener(permListener);
            Shizuku.addBinderReceivedListenerSticky(binderListener);
        } catch (Throwable t) {
            Log.w("FpsOverlay", "注册 Shizuku 回调失败: " + t);
        }
    }

    @Override
    protected void onDestroy() {
        try {
            Shizuku.removeRequestPermissionResultListener(permListener);
            Shizuku.removeBinderReceivedListener(binderListener);
        } catch (Throwable ignored) { }
        if (updScreen != null && updScreen.get() == this) updScreen = null;
        super.onDestroy();
    }

    @Override
    protected void onResume() {
        super.onResume();
        // 回到设置页：重新挂上更新区（下载若在后台继续，这里会显示实时进度）
        syncUpdateCache();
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

        // ---- 显示形态：极简（只有帧率）/ 标准（加第二行）/ 图表（再加 40 拍折线）
        // 不挂在浮层上的手势里：窗口带 FLAG_NOT_TOUCHABLE，改成可点就会吃掉游戏触摸，
        // 而"不拦截触摸"是这套浮层的硬约束（见 docs/architecture.md §6）。
        body.addView(section("浮层显示"));
        TextView mdesc = tv("极简只有一个帧率数字（默认）；标准多一行帧间隔 / 卡顿 / 温度；"
                + "图表再加最近 40 拍的折线。", 12, C_DIM, false);
        mdesc.setPadding(0, 0, 0, dp(8));
        body.addView(mdesc);
        modeRow = new LinearLayout(this);
        modeRow.setOrientation(LinearLayout.HORIZONTAL);
        body.addView(modeRow);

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

        // ---- 采集开关：与「关闭浮层」分开。关浮层只是不显示，采集照常跑（CSV 继续记）；
        // 想彻底停下来——不 dump TimeStats、不写 CSV、守护脚本也不再拉起——用这个。
        body.addView(section("采集"));
        LinearLayout colCard = card();
        TextView cdesc = tv("「关闭浮层」只是把浮层藏起来，采集照常跑、CSV 照常记。"
                + "这里停掉后，采集进程 5 秒内退出并关掉 TimeStats，守护脚本也不再拉起；"
                + "想恢复点同一个按钮，最多 20 秒自己回来。",
                12, C_DIM, false);
        cdesc.setPadding(0, 0, 0, dp(8));
        colCard.addView(cdesc);
        collectBtn = btn("停止采集", C_DANGER, 0x2AFF7B72, new View.OnClickListener() {
            @Override public void onClick(View v) {
                boolean wasOff = curCollectOff;
                String next = wasOff ? "on" : "off";
                if (PosFile.save(OverlayService.dataDir(SettingsActivity.this), "collect.txt", next)
                        != PosFile.Result.OK) {
                    Toast.makeText(SettingsActivity.this, "collect.txt 没写成功，采集状态没变",
                            Toast.LENGTH_LONG).show();
                    return;
                }
                curCollectOff = "off".equals(next);
                Toast.makeText(SettingsActivity.this, wasOff
                        ? "已恢复采集：采集进程最多 20 秒后自己回来"
                        : "已停止采集：5 秒内退出并关掉 TimeStats", Toast.LENGTH_LONG).show();
                refresh();
            }
        });
        colCard.addView(collectBtn);
        body.addView(colCard);

        // ---- 免电脑启动：脚本随 APK 带，Shizuku 负责把它放到 /data/local/tmp 并起守护
        body.addView(section("免电脑启动（Shizuku）"));
        LinearLayout shz = card();
        TextView sdesc = tv("手机装了 Shizuku 并授权后，可以直接在手机上起采集，不用再连电脑。"
                + "Android 17 起系统收回了 shell 的授权权限，Shizuku 免电脑启动在这类系统上不可用"
                + "（状态会标出「当前系统不支持授权」）；没装 / 没运行 / 没授权时一切照旧，仍然用电脑端 start-mobile。",
                12, C_DIM, false);
        sdesc.setPadding(0, 0, 0, dp(8));
        shz.addView(sdesc);
        shz.addView(btn("用 Shizuku 启动采集", C_TEXT, 0x227BD88F, new View.OnClickListener() {
            @Override public void onClick(View v) {
                startCollect();
            }
        }));
        body.addView(shz);

        // ---- 应用更新（实验性）：手动检查 GitHub 最新 Release → 下载 → 校验 sha256 与签名 → 系统安装器
        // 标"实验性"是 1.8.2 的决定：这条链路没有真机端到端跑过，Shizuku 路径在 Android 17 也被堵；
        // 电脑端 tools/update.ps1 与 tools/install.ps1 才是稳妥的升级路径。
        body.addView(section("应用更新（实验性）"));
        LinearLayout upd = card();
        // 措辞要点（1.8.2）：sha256 与 APK 来自同一个 Release、同一条 HTTPS 链路，只能防传输损坏，
        // 防不了发布源被篡改。真正的防线是：下载包必须恰好由 App 里写死的官方发布证书指纹签名，
// 且与本机已装包的签名一致，再加上系统安装器自己的同签名检查——别让用户把 sha256 当成签名校验。
        TextView udesc = tv("（实验性）点「检查更新」才会联网：从 GitHub 取最新发布包，下载后核对 app.apk.sha256"
                + "（与安装包同源，只防传输损坏），再核对安装包是否由官方发布证书签名、包名 / 版本是否与本次发布一致"
                + "且可覆盖升级（versionCode 大于本机），"
                + "才交给系统安装器覆盖安装（悬浮窗权限与历史数据保留）。证书指纹比对与系统安装器的同签名检查"
                + "才是防篡改的防线；没把握时优先用电脑端 tools/update.ps1。", 12, C_DIM, false);
        udesc.setPadding(0, 0, 0, dp(8));
        upd.addView(udesc);
        updStatus = tv("", 12, C_DIM, false);
        updStatus.setPadding(0, 0, 0, dp(8));
        upd.addView(updStatus);
        LinearLayout updRow = new LinearLayout(this);
        updRow.setOrientation(LinearLayout.HORIZONTAL);
        updBtn = btn("检查更新", C_TEXT, 0x227BD88F, new View.OnClickListener() {
            @Override public void onClick(View v) {
                onUpdateClick();
            }
        });
        updRow.addView(updBtn, new LinearLayout.LayoutParams(0,
                LinearLayout.LayoutParams.WRAP_CONTENT, 1));
        updBtn2 = btn("重新检查", C_TEXT, 0x14FFFFFF, new View.OnClickListener() {
            @Override public void onClick(View v) {
                startCheck();
            }
        });
        LinearLayout.LayoutParams ulp = new LinearLayout.LayoutParams(0,
                LinearLayout.LayoutParams.WRAP_CONTENT, 1);
        ulp.leftMargin = dp(8);
        updRow.addView(updBtn2, ulp);
        updBtn2.setVisibility(View.GONE);
        upd.addView(updRow);
        body.addView(upd);
        syncUpdateCache();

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
        TextView desc = tv("不申请存储权限、不采集内容；平时不联网，只有点「应用更新 → 检查更新」时"
                + "才会访问 GitHub 下载安装包。数据全部留在本机。历史文件保留 30 天后自动清理。",
                12, C_DIM, false);
        desc.setPadding(0, dp(6), 0, dp(6));
        about.addView(desc);
        TextView dir = tv("历史目录：\n" + new File(OverlayService.dataDir(this), "history").getAbsolutePath(),
                11, C_DIM, false);
        dir.setTextIsSelectable(true);
        about.addView(dir);
        body.addView(about);
        return root;
    }

    /**
     * 重画设置页。1.8.2 性能项（M6）：pos / collect / mode / overlay.state / fpsd.beat /
     * fpsd.ver / 历史目录列表全是 `/sdcard`（FUSE）或 /data/local/tmp 文件读，以前在 onResume
     * 的主线程上直接读，FUSE 一卡就把进设置页冻住几百毫秒。现在整包丢到后台线程采集，
     * 回主线程只做一次渲染；更晚发起的 refresh 会让旧结果作废（refreshSeq）。
     */
    private void refresh() {
        final int seq;
        synchronized (this) { seq = ++refreshSeq; }
        new Thread(new Runnable() {
            @Override public void run() {
                final Snap snap = gather();
                runOnUiThread(new Runnable() {
                    @Override public void run() {
                        if (isFinishing() || isDestroyed()) return;
                        if (seq != refreshSeq) return;
                        renderSnap(snap);
                    }
                });
            }
        }, "settings-refresh").start();
    }

    /** 后台线程跑：把 refresh() 需要读的文件一次读齐（FUSE 读全都留在这里，不碰主线程） */
    private Snap gather() {
        Snap s = new Snap();
        s.pos = readPos();
        s.collectOff = "off".equals(readCollect());
        s.mode = readMode();
        s.collecting = HistorySource.collecting(this);
        s.beat = overlayBeat();
        s.scriptVer = readScriptVersion();
        File hd = HistorySource.dir(this);
        File[] list = hd.isDirectory() ? hd.listFiles() : null;
        if (list != null) {
            for (File f : list) {
                if (f.isFile() && HistorySource.dateOf(f.getName()) != null) {
                    s.histFiles++;
                    s.histBytes += f.length();
                    if (f.lastModified() > s.histNewest) s.histNewest = f.lastModified();
                }
            }
        }
        return s;
    }

    /** 主线程跑：只按后台采集好的快照渲染界面，不再读文件 */
    private void renderSnap(Snap s) {
        curPos = s.pos;
        curCollectOff = s.collectOff;
        refreshCollect(s.collectOff);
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

        // 显示形态：与位置同一套"点一下即生效"的做法，只是写到 mode.txt
        curMode = s.mode;
        modeRow.removeAllViews();
        String[][] modes = new String[][]{
                {"极简", Reading.MODE_MINIMAL},
                {"标准", Reading.MODE_STANDARD},
                {"图表", Reading.MODE_CHART}};
        for (int i = 0; i < modes.length; i++) {
            final String label = modes[i][0], mode = modes[i][1];
            boolean on = mode.equals(curMode);
            TextView t = btn(label + (on ? " ✓" : ""), C_TEXT, on ? 0x337BD88F : 0x22FFFFFF,
                    new View.OnClickListener() {
                        @Override public void onClick(View v) {
                            writeMode(mode);
                            refresh();
                        }
                    });
            LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(0,
                    LinearLayout.LayoutParams.WRAP_CONTENT, 1);
            p.rightMargin = dp(6);
            modeRow.addView(t, p);
        }

        statusBox.removeAllViews();
        boolean overlay = Settings.canDrawOverlays(this);
        boolean notify = Build.VERSION.SDK_INT < 33 || checkSelfPermission(
                Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED;
        boolean collecting = s.collecting;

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
        long beat = s.beat;
        boolean svc = beat > 0 && (System.currentTimeMillis() / 1000 - beat) <= 30;
        addStatus("浮层服务", svc ? "运行中" : "未运行", svc ? C_ACCENT : C_WARN,
                new View.OnClickListener() {
                    @Override public void onClick(View v) {
                        startForegroundService(new Intent(SettingsActivity.this, OverlayService.class));
                        Toast.makeText(SettingsActivity.this, "已尝试拉起浮层", Toast.LENGTH_SHORT).show();
                        refreshLater();
                    }
                });
        // 脚本版本对齐（1.8.2）：fpsd.sh 启动时把 SCRIPT_VER 写到 /data/local/tmp/fpsd.ver（0644，
        // App 可读）。应用内更新只换 APK，/data/local/tmp 里的脚本要另行部署（Shizuku 启动采集
        // 或电脑端 start-mobile / update.ps1）；版本对不上时直接写在这一行里，不让用户猜
        // 为什么新功能没生效。老脚本不写这个文件 → 版本未知，同样提示重新部署。
        String scriptVer = s.scriptVer;
        String appVer = version();
        final boolean verMatch = scriptVer.length() > 0 && scriptVer.equals(appVer);
        String scriptText;
        int scriptColor;
        if (!collecting) {
            scriptText = scriptVer.length() > 0 ? "未运行 · 脚本 " + scriptVer : "未运行";
            scriptColor = C_WARN;
        } else if (scriptVer.length() == 0) {
            scriptText = "运行中 · 脚本版本未知（需重新部署）";
            scriptColor = C_WARN;
        } else if (verMatch) {
            scriptText = "运行中 · 脚本 " + scriptVer;
            scriptColor = C_ACCENT;
        } else {
            scriptText = "运行中 · 脚本 " + scriptVer + "（App " + appVer + "，采集脚本需重新部署）";
            scriptColor = C_WARN;
        }
        addStatus("采集脚本", scriptText, scriptColor,
                new View.OnClickListener() {
                    @Override public void onClick(View v) {
                        // 采集是 adb shell 里的进程，App 无权拉起：只能提示去电脑端（或 Shizuku）重跑
                        Toast.makeText(SettingsActivity.this,
                                collecting
                                        ? (verMatch ? "采集在跑，数据每秒写一行"
                                                : "采集脚本与 App 版本不一致：用「用 Shizuku 启动采集」或电脑端 start-mobile 重新部署")
                                        : "采集由电脑端 start-mobile 启动，重跑那一步即可",
                                Toast.LENGTH_LONG).show();
                    }
                });
        // Shizuku 有四种状态，点一下做的事各不相同：没装/没运行/没授权/就绪。
        // 不把"启动"合并进这一行，是因为就绪之前点它什么也做不了，容易让人以为坏了。
        // 状态读取要过 binder 与 Shizuku 的 provider（checkSelfPermission），那服务卡住时
        // 会把设置页冻住几百毫秒：所以这里先用上一轮的缓存画，后台再取一次校准。
        final ShizukuBridge.State shzState = shzStateCache;
        shzValue = addStatus("Shizuku",
                shzState == null ? "检测中…" : shzText(shzState),
                shzState == ShizukuBridge.State.READY ? C_ACCENT
                        : (shzState == null || shzState == ShizukuBridge.State.NO_APP ? C_DIM : C_WARN),
                new View.OnClickListener() {
                    @Override public void onClick(View v) {
                        // 点的时候用当下最新的缓存，而不是建这一行时的快照
                        ShizukuBridge.State cur = shzStateCache;
                        if (cur == null) cur = ShizukuBridge.State.NOT_RUNNING;
                        // Android 17+ 未授权：明说系统不支持，不再跳 Shizuku / 弹授权让人反复点
                        if (cur != ShizukuBridge.State.NO_APP) {
                            String hint = ShizukuPolicy.clickHint(
                                    ShizukuPolicy.authBlocked(Build.VERSION.SDK_INT),
                                    cur == ShizukuBridge.State.READY);
                            if (hint != null) {
                                Toast.makeText(SettingsActivity.this, hint, Toast.LENGTH_LONG).show();
                                return;
                            }
                        }
                        switch (cur) {
                            case NO_APP:
                                Toast.makeText(SettingsActivity.this,
                                        "没装 Shizuku：继续用电脑端 start-mobile 即可", Toast.LENGTH_LONG).show();
                                break;
                            case NOT_RUNNING:
                                openShizuku();
                                break;
                            case NO_PERMISSION:
                                ShizukuBridge.requestPermission();
                                break;
                            default:
                                startCollect();
                        }
                    }
                });
        probeShizukuState();

        // 历史文件统计已在后台 gather() 里算好（原先是主线程 listFiles/length/lastModified 逐个 stat FUSE）
        addStatus("历史文件", s.histFiles + " 个 · " + (s.histBytes / 1024) + " KB", C_TEXT, null);
        // 用历史文件的 mtime 而不是 fps.txt：fps.txt 只在游戏前台才每 2 秒写，
        // 桌面上读它永远停在最后一次对局，看起来像"采集停了"
        addStatus("最新数据", s.histNewest > 0
                ? new SimpleDateFormat("HH:mm:ss", Locale.US).format(new Date(s.histNewest))
                : "还没有数据", s.histNewest > 0 ? C_TEXT : C_WARN, null);

        // 采集脚本的最近日志（/data/local/tmp/fpsd.log 末尾 3 行）：没接电脑时靠它判断卡在哪
        // （缺 awk、publish 失败、nolayer 重新 -enable 等都写在这里，写失败类一分钟限一条）。
        // 读文件放后台线程，主线程只负责把结果贴到刚建好的 TextView 上。
        TextView logHead = tv("采集脚本日志（fpsd.log 末尾 3 行）", 12, C_DIM, false);
        logHead.setPadding(0, dp(8), 0, dp(2));
        statusBox.addView(logHead);
        final TextView logTail = tv(logTailCache != null ? logTailCache : "读取中…", 11, C_TEXT, false);
        logTail.setTypeface(android.graphics.Typeface.MONOSPACE);
        logTail.setTextIsSelectable(true);
        statusBox.addView(logTail);
        loadLogTail(logTail);
        renderUpdate();
    }

    /** 后台读 fpsd.log 末尾，再回主线程贴到 target 上（target 已被下一次 refresh 换掉就作废） */
    private void loadLogTail(final TextView target) {
        new Thread(new Runnable() {
            @Override public void run() {
                final String tail = readLogTail();
                logTailCache = tail;
                runOnUiThread(new Runnable() {
                    @Override public void run() {
                        if (isFinishing()) return;
                        if (target.getParent() != null) target.setText(tail);
                    }
                });
            }
        }, "fpsd-log-tail").start();
    }

    /**
     * /data/local/tmp/fpsd.log 的最后 3 条非空行。日志只追加不轮转，所以从文件尾部 seek
     * 取最后 4KB，绝不整份读进内存；尾部窗口第一行可能是半行，截断的不要。
     * 单行超过 120 字符截断，避免一条长 dump 把卡片撑爆。
     */
    private static String readLogTail() {
        File f = new File("/data/local/tmp/fpsd.log");
        if (!f.isFile()) return "（没有 fpsd.log：采集脚本可能还没启动过，或日志被清理）";
        RandomAccessFile raf = null;
        try {
            raf = new RandomAccessFile(f, "r");
            long len = raf.length();
            if (len <= 0) return "（fpsd.log 是空的）";
            int want = (int) Math.min(len, 4096);
            byte[] buf = new byte[want];
            raf.seek(len - want);
            raf.readFully(buf);
            String text = new String(buf, "UTF-8");
            String[] lines = text.split("\r?\n");
            java.util.List<String> keep = new java.util.ArrayList<String>();
            for (int i = lines.length - 1; i >= 0 && keep.size() < 3; i--) {
                String s = lines[i].trim();
                if (s.length() == 0) continue;
                // seek 落在一行中间时，窗口里的第一行只有后半截，跳过它
                if (i == 0 && want < len) continue;
                if (s.length() > 120) s = s.substring(0, 120) + "…";
                keep.add(0, s);
            }
            if (keep.isEmpty()) return "（fpsd.log 里还没有内容）";
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < keep.size(); i++) {
                if (i > 0) sb.append('\n');
                sb.append(keep.get(i));
            }
            return sb.toString();
        } catch (Throwable t) {
            return "（读不到 fpsd.log：" + t.getClass().getSimpleName() + "）";
        } finally {
            if (raf != null) {
                try { raf.close(); } catch (Throwable ignored) { }
            }
        }
    }

    /** /data/local/tmp/fpsd.ver：fpsd.sh 启动时写下的脚本版本（0644，App 可读）；没有返回 "" */
    private String readScriptVersion() {
        File f = new File("/data/local/tmp/fpsd.ver");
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

    // ================= 应用更新 =================

    private static SettingsActivity liveScreen() {
        java.lang.ref.WeakReference<SettingsActivity> ref = updScreen;
        return ref == null ? null : ref.get();
    }

    /** 后台线程改完静态状态后调这个：主线程把新状态画到当前还活着的设置页上 */
    private static void notifyUpdate() {
        UPD_MAIN.post(new Runnable() {
            @Override public void run() {
                SettingsActivity a = liveScreen();
                if (a != null && !a.isFinishing()) a.renderUpdate();
            }
        });
    }

    private static void setUpdateState(int state, String msg) {
        updState = state;
        updMsg = msg;
        notifyUpdate();
    }

    /**
     * 进入 / 回到设置页时把更新区挂到本页面，并跟缓存对一下：
     * 有比本机新的已下载包就切到「安装」；缓存被清（或版本已追上）就退回空闲。
     * 检查 / 下载正在进行时什么都不改，由后台线程继续通过 notifyUpdate() 刷进度。
     */
    private void syncUpdateCache() {
        updScreen = new java.lang.ref.WeakReference<SettingsActivity>(this);
        boolean busy;
        synchronized (UPD_LOCK) { busy = updBusy; }
        if (busy) {
            // 检查 / 下载还在后台跑：先按静态状态画出当前进度（或「检查中…」），进度更新会继续刷
            renderUpdate();
            return;
        }
        String cur = AppUpdate.currentVersion(this);
        String cached = AppUpdate.downloadedVersion(this);
        boolean newer = cached.length() > 0 && UpdatePolicy.isNewer(cached, cur);
        if (newer) {
            updCachedVersion = cached;
            String readyMsg = "已下载 " + cached + "（sha256 校验通过），点下面安装";
            // 不覆盖 UPD_FOUND：已发现比缓存更新的 Release 时，不能被缓存里的旧包盖掉提示；
            // 也不覆盖 UPD_BLOCKED：被签名校验拦下的包不能被重新认成"可安装"。
            if (updState == UPD_IDLE || updState == UPD_LATEST || updState == UPD_ERROR) {
                updState = UPD_DOWNLOADED;
                updMsg = readyMsg;
            } else if (updState == UPD_DOWNLOADED) {
                // 1.8.3：从「安装未知应用」系统页授权返回时，把过期的权限引导换成常规已下载提示
                String refreshed = UpdatePolicy.grantedResumeMsg(
                        AppUpdate.canInstall(this), updMsg, MSG_ALLOW_INSTALL, readyMsg);
                if (refreshed != null) updMsg = refreshed;
            }
        } else {
            updCachedVersion = "";
            if (updState == UPD_DOWNLOADED) {
                updState = UPD_IDLE;
                updMsg = "当前版本 " + cur + "，点下面检查 GitHub 最新发布";
            }
        }
        if (updState == UPD_IDLE && (updMsg == null || updMsg.length() == 0)) {
            updMsg = "当前版本 " + (cur.length() > 0 ? cur : "未知") + "，点下面检查 GitHub 最新发布";
        }
        renderUpdate();
    }

    private void renderUpdate() {
        if (updStatus == null || updBtn == null) return;
        int state = updState;
        String txt = updMsg;
        String btnText = "检查更新";
        int color = C_TEXT;
        int bg = 0x227BD88F;
        switch (state) {
            case UPD_CHECKING:
                txt = "正在检查更新…"; btnText = "检查中…"; color = C_DIM; bg = 0x14FFFFFF; break;
            case UPD_LATEST:
                btnText = "重新检查"; break;
            case UPD_FOUND:
                btnText = "下载并安装 " + (updRelease != null ? updRelease.version : "新版本"); break;
            case UPD_DOWNLOADING:
                btnText = "取消下载"; color = C_DANGER; bg = 0x2AFF7B72; break;
            case UPD_DOWNLOADED:
                btnText = "安装 " + updCachedVersion; break;
            case UPD_ERROR:
                btnText = "重试"; break;
            case UPD_BLOCKED:
                btnText = "重新检查"; color = C_WARN; bg = 0x14FFFFFF; break;
            default:
                break;
        }
        updStatus.setText(txt);
        updStatus.setTextColor(state == UPD_ERROR || state == UPD_BLOCKED ? C_WARN : C_DIM);
        updBtn.setText(btnText);
        updBtn.setTextColor(color);
        GradientDrawable g = new GradientDrawable();
        g.setColor(bg);
        g.setCornerRadius(dp(10));
        updBtn.setBackground(g);
        if (updBtn2 != null) {
            // 已下载好新版时保留「重新检查」：期间要是又发了更新的发布，不用先装旧的
            updBtn2.setVisibility(state == UPD_DOWNLOADED ? View.VISIBLE : View.GONE);
        }
    }

    private void onUpdateClick() {
        switch (updState) {
            case UPD_DOWNLOADING:
                updCancel = true;
                updMsg = "正在取消下载…";
                renderUpdate();
                break;
            case UPD_FOUND:
                startDownload();
                break;
            case UPD_DOWNLOADED:
                doInstall();
                break;
            case UPD_CHECKING:
                break;
            default:
                startCheck();
                break;
        }
    }

    private void startCheck() {
        synchronized (UPD_LOCK) {
            if (updBusy || updInstalling) return;
            updBusy = true;
        }
        updCancel = false;
        updRelease = null;
        setUpdateState(UPD_CHECKING, "正在检查更新…");
        final android.content.Context app = getApplicationContext();
        final String localVersion = AppUpdate.currentVersion(app);
        new Thread(new Runnable() {
            @Override public void run() {
                AppUpdate.Release r = null;
                String err = null;
                try {
                    r = AppUpdate.fetchLatest();
                } catch (Throwable t) {
                    err = AppUpdate.describe(t);
                }
                synchronized (UPD_LOCK) { updBusy = false; }
                // 缓存里校验过、且比本机新的包：即便这次检查失败/没查到更新，也还能直接装它
                String cached = AppUpdate.downloadedVersion(app);
                boolean hasCached = cached.length() > 0 && UpdatePolicy.isNewer(cached, localVersion);
                if (err != null) {
                    if (hasCached) {
                        updCachedVersion = cached;
                        setUpdateState(UPD_DOWNLOADED, "检查失败：" + err + "；已下载的 " + cached + " 仍可安装");
                    } else {
                        setUpdateState(UPD_ERROR, "检查失败：" + err);
                    }
                    return;
                }
                if (UpdatePolicy.isNewer(r.version, localVersion)) {
                    updRelease = r;
                    if (r.version.equals(cached) && AppUpdate.apkFile(app).isFile()) {
                        updCachedVersion = cached;
                        setUpdateState(UPD_DOWNLOADED, "已下载 " + r.version + "（sha256 校验通过），点下面安装");
                    } else {
                        setUpdateState(UPD_FOUND, "发现新版本 " + r.tag + "（" + UpdatePolicy.formatSize(r.size) + "）");
                    }
                } else if (hasCached) {
                    updCachedVersion = cached;
                    setUpdateState(UPD_DOWNLOADED, "已下载 " + cached + "（sha256 校验通过；最新发布 " + r.tag + "）");
                } else {
                    setUpdateState(UPD_LATEST, "已是最新版本（当前 " + localVersion + "，最新发布 " + r.tag + "）");
                }
            }
        }, "update-check").start();
    }

    private void startDownload() {
        synchronized (UPD_LOCK) {
            if (updBusy || updInstalling || updRelease == null) return;
            updBusy = true;
        }
        final AppUpdate.Release r = updRelease;
        final android.content.Context app = getApplicationContext();
        updCancel = false;
        setUpdateState(UPD_DOWNLOADING, "正在下载 " + r.version + "… 0%");
        new Thread(new Runnable() {
            @Override public void run() {
                Throwable err = null;
                boolean cancelled = false;
                try {
                    AppUpdate.download(app, r, new AppUpdate.Progress() {
                        private int last = -1;
                        @Override public void onProgress(int pct, long done, long total) {
                            if (pct == last) return;
                            last = pct;
                            if (updState != UPD_DOWNLOADING) return;
                            updMsg = "正在下载 " + r.version + "… " + pct + "%（"
                                    + UpdatePolicy.formatSize(done) + " / "
                                    + UpdatePolicy.formatSize(total) + "）";
                            notifyUpdate();
                        }
                    }, new AppUpdate.Cancel() {
                        @Override public boolean cancelled() {
                            return updCancel;
                        }
                    });
                } catch (AppUpdate.Cancelled ce) {
                    cancelled = true;
                } catch (Throwable t) {
                    err = t;
                }
                synchronized (UPD_LOCK) { updBusy = false; }
                if (cancelled) {
                    setUpdateState(UPD_IDLE, "已取消下载");
                    return;
                }
                if (err != null) {
                    setUpdateState(UPD_ERROR, "下载失败：" + AppUpdate.describe(err));
                    return;
                }
                updCachedVersion = r.version;
                setUpdateState(UPD_DOWNLOADED, "已下载 " + r.version + "（sha256 校验通过），点下面安装");
            }
        }, "update-download").start();
    }

    private void doInstall() {
        final File apk = AppUpdate.apkFile(this);
        if (!apk.isFile()) {
            updState = UPD_ERROR;
            updMsg = "安装包不在了（可能被系统清理），请重新下载";
            renderUpdate();
            return;
        }
        // Android 8+ 每个应用要单独允许"安装未知应用"；没有就先跳系统页，回来再点一次
        if (!AppUpdate.canInstall(this)) {
            try {
                startActivity(AppUpdate.unknownSourcesIntent(this));
                updMsg = MSG_ALLOW_INSTALL;
                renderUpdate();
            } catch (Throwable t) {
                updState = UPD_ERROR;
                updMsg = "打不开「安装未知应用」设置页，请到系统设置里手动允许";
                renderUpdate();
            }
            return;
        }
        synchronized (UPD_LOCK) {
            if (updInstalling) return;
            updInstalling = true;
        }
        // 签名比对要解包读证书，放后台线程做，不卡主线程
        final android.content.Context app = getApplicationContext();
        updMsg = "正在校验安装包签名…";
        renderUpdate();
        new Thread(new Runnable() {
            @Override public void run() {
                final String problem = AppUpdate.signatureProblem(app, apk);
                UPD_MAIN.post(new Runnable() {
                    @Override public void run() {
                        synchronized (UPD_LOCK) {
                            updInstalling = false;
                        }
                        SettingsActivity a = liveScreen();
                        if (problem != null) {
                            // 终态：签名对不上 / 读不出签名的包不能再被当成"已下载可安装"
                            updState = UPD_BLOCKED;
                            updMsg = problem;
                            if (a != null && !a.isFinishing()) a.renderUpdate();
                            return;
                        }
                        try {
                            app.startActivity(AppUpdate.installIntent());
                            updMsg = "已交给系统安装器：按提示点「安装」；装完会自动重新拉起浮层";
                        } catch (Throwable t) {
                            updState = UPD_ERROR;
                            updMsg = "拉起系统安装器失败：" + AppUpdate.describe(t);
                        }
                        if (a != null && !a.isFinishing()) a.renderUpdate();
                    }
                });
            }
        }, "update-verify").start();
    }

    /** collect.txt：off = 用户停掉了采集；其余（含文件不存在）都按 on */
    private String readCollect() {
        File f = new File(OverlayService.dataDir(this), "collect.txt");
        BufferedReader r = null;
        try {
            r = new BufferedReader(new InputStreamReader(new FileInputStream(f), "UTF-8"));
            String s = r.readLine();
            return "off".equalsIgnoreCase(s == null ? "" : s.trim()) ? "off" : "on";
        } catch (Throwable t) {
            return "on";
        } finally {
            if (r != null) {
                try { r.close(); } catch (Throwable ignored) { }
            }
        }
    }

    private void refreshCollect(boolean off) {
        if (collectBtn == null) return;
        collectBtn.setText(off ? "恢复采集" : "停止采集");
        collectBtn.setTextColor(off ? C_TEXT : C_DANGER);
        GradientDrawable g = new GradientDrawable();
        g.setColor(off ? 0x227BD88F : 0x2AFF7B72);
        g.setCornerRadius(dp(10));
        collectBtn.setBackground(g);
    }

    /** mode.txt：minimal（默认，读不到时也按它）/ standard / chart；老值 compact 折成 standard */
    private String readMode() {
        File f = new File(OverlayService.dataDir(this), "mode.txt");
        BufferedReader r = null;
        try {
            r = new BufferedReader(new InputStreamReader(new FileInputStream(f), "UTF-8"));
            return Reading.displayMode(r.readLine());
        } catch (Throwable t) {
            return Reading.MODE_MINIMAL;
        } finally {
            if (r != null) {
                try { r.close(); } catch (Throwable ignored) { }
            }
        }
    }

    /**
     * 写 mode.txt 就算生效：浮层的读线程与 pos.txt 走同一条通路，1 秒内自己会看到
     * （读线程与 UI 各 500ms 一拍，最坏跨两拍），不需要额外命令通道，也不会因为
     * 服务没在跑而报错（文件留着，下次起来照样是图表）。
     */
    private void writeMode(String mode) {
        if (PosFile.save(OverlayService.dataDir(this), "mode.txt", mode) != PosFile.Result.OK) {
            Toast.makeText(this, "显示形态没保存成功（重启后可能失效）", Toast.LENGTH_LONG).show();
        }
    }

    /** 打开 Shizuku 应用，让用户点它自己的「启动」 */
    private void openShizuku() {
        try {
            Intent i = getPackageManager().getLaunchIntentForPackage(ShizukuBridge.SHIZUKU_PKG);
            if (i != null) {
                startActivity(i);
                return;
            }
        } catch (Throwable ignored) { }
        Toast.makeText(this, "请手动打开 Shizuku，点「启动」再回来", Toast.LENGTH_LONG).show();
    }

    /** 用 Shizuku 起采集：释放脚本、复制到 /data/local/tmp、起守护，全在后台线程 */
    private void startCollect() {
        // state() 会走 binder 与 Shizuku 的 provider（pingBinder / checkSelfPermission），
        // 那个服务卡住时能把设置页冻住几百毫秒。取状态也放后台，用户点一下按钮多这一跳没感觉。
        new Thread(new Runnable() {
            @Override public void run() {
                final ShizukuBridge.State st = ShizukuBridge.state(SettingsActivity.this);
                runOnUiThread(new Runnable() {
                    @Override public void run() { startCollectWith(st); }
                });
            }
        }, "shizuku-state").start();
    }

    private void startCollectWith(ShizukuBridge.State st) {
        // Android 17+ 未就绪：不弹授权、不打开 Shizuku，直接说明系统不支持并给电脑端路径
        String hint = ShizukuPolicy.clickHint(
                ShizukuPolicy.authBlocked(Build.VERSION.SDK_INT), st == ShizukuBridge.State.READY);
        if (hint != null) {
            Toast.makeText(this, hint, Toast.LENGTH_LONG).show();
            return;
        }
        if (st != ShizukuBridge.State.READY) {
            Toast.makeText(this, "Shizuku " + ShizukuBridge.stateText(st) + "，先装好 / 启动 / 授权",
                    Toast.LENGTH_LONG).show();
            if (st == ShizukuBridge.State.NO_PERMISSION) ShizukuBridge.requestPermission();
            else if (st == ShizukuBridge.State.NOT_RUNNING) openShizuku();
            return;
        }
        Toast.makeText(this, "正在通过 Shizuku 启动采集…", Toast.LENGTH_SHORT).show();
        new Thread(new Runnable() {
            @Override public void run() {
                final ShizukuBridge.StartResult r = ShizukuBridge.start(SettingsActivity.this);
                runOnUiThread(new Runnable() {
                    @Override public void run() {
                        Toast.makeText(SettingsActivity.this, r.msg, Toast.LENGTH_LONG).show();
                        // 采集真起来之后才顺带拉浮层：没起来还拉，屏幕上会出现上一局的残留数字，
                        // 用户以为成功了（浮层自己不会说"这是旧数据"）。
                        if (r.ok) {
                            startForegroundService(new Intent(SettingsActivity.this, OverlayService.class));
                        }
                        refreshLater();
                    }
                });
            }
        }, "shizuku-start").start();
    }

    private void refreshLater() {
        new android.os.Handler(android.os.Looper.getMainLooper()).postDelayed(new Runnable() {
            @Override public void run() { refresh(); }
        }, 2500);
    }

    /**
     * 后台取一次 Shizuku 状态再回主线程校准。
     * 状态变了就整页重画（此时缓存已经更新，重画后再次 probe 会走"没变"分支，不会递归）；
     * 没变就只改那一行的文字与颜色——那条路每进一次设置页都会走，不能每次都重建全页。
     */
    private void probeShizukuState() {
        final TextView target = shzValue;
        new Thread(new Runnable() {
            @Override public void run() {
                final ShizukuBridge.State st = ShizukuBridge.state(SettingsActivity.this);
                runOnUiThread(new Runnable() {
                    @Override public void run() {
                        if (isFinishing()) return;
                        if (shzStateCache != st) {
                            shzStateCache = st;
                            refresh();
                            return;
                        }
                        // target 可能已经被下一次 refresh 换掉了，那就别再改这个旧的
                        if (target != null && target == shzValue) {
                            target.setText(shzText(st));
                            target.setTextColor(st == ShizukuBridge.State.READY ? C_ACCENT
                                    : (st == ShizukuBridge.State.NO_APP ? C_DIM : C_WARN));
                        }
                    }
                });
            }
        }, "shizuku-probe").start();
    }

    /**
     * Shizuku 状态行文案：Android 17+ 未就绪时带「当前系统不支持授权」（见 ShizukuPolicy）。
     * 只是显示层的收口；真正的启动 / 授权仍走 ShizukuBridge 原逻辑（Android 17 上会被同一限制挡住）。
     */
    private static String shzText(ShizukuBridge.State st) {
        return ShizukuPolicy.stateText(ShizukuBridge.stateText(st),
                ShizukuPolicy.authBlocked(Build.VERSION.SDK_INT),
                st == ShizukuBridge.State.READY);
    }

    /** overlay.state 里的 beat（秒）；文件没有或读不出时返回 -1 */
    private long overlayBeat() {
        File f = new File(OverlayService.dataDir(this), "overlay.state");
        BufferedReader r = null;
        try {
            r = new BufferedReader(new InputStreamReader(new FileInputStream(f), "UTF-8"));
            String line;
            while ((line = r.readLine()) != null) {
                // 解析走 Reading.overlayBeat：overlay.state 实际是单行空格分隔，旧实现
                // 对整行 substring(5) 直接 parseLong 会抛异常被吞，导致这里永远返回 -1
                long b = Reading.overlayBeat(line);
                if (b > 0) return b;
            }
        } catch (Throwable ignored) {
        } finally {
            if (r != null) {
                try { r.close(); } catch (Throwable ignored) { }
            }
        }
        return -1;
    }

    /** 加一行"键 → 值"；返回右边那个 TextView，给需要稍后再改值的地方用（如 Shizuku 状态） */
    private TextView addStatus(String k, String v, int color, View.OnClickListener click) {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(0, dp(5), 0, dp(5));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0,
                LinearLayout.LayoutParams.WRAP_CONTENT, 1);
        row.addView(tv(k, 13, C_DIM, false), lp);
        TextView right = tv(v, 13, color, true);
        // 右值可能是多行长文案（脚本版本不一致的提示、Shizuku 状态）：限宽 66% 让它自己换行。
        // 不限宽时右值按 wrap_content 一路撑满，左边 weight=1 的标签被挤成 0 宽，整行看不出
        // 是哪一项（真机 1.8.2 验证时发现）。
        right.setMaxWidth((int) (getResources().getDisplayMetrics().widthPixels * 0.66f));
        row.addView(right);
        if (click != null) {
            right.setPadding(dp(6), dp(2), 0, dp(2));
            right.setOnClickListener(click);
            row.setOnClickListener(click);
        }
        statusBox.addView(row);
        return right;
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
