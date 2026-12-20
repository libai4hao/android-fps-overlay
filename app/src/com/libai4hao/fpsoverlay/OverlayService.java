package com.libai4hao.fpsoverlay;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.graphics.Color;
import android.graphics.PixelFormat;
import android.graphics.drawable.GradientDrawable;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.Log;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileOutputStream;
import java.io.FileReader;
import java.io.OutputStreamWriter;
import java.util.Arrays;
import java.util.Comparator;

/**
 * 极简帧率浮层：屏幕上只有一个很小的数字，不拦截触摸、不抢焦点、不遮挡视野。
 * 数据来自 shell 侧 fpsd.sh 写入的 fps.txt，内容 "<fps> <hz> [帧间隔P95]"，游戏不在前台时为 "-- 0"。
 *
 * 日志：adb logcat -s FpsOverlay 可以看到授权失败、位置切换、生命周期等关键状态。
 */
public class OverlayService extends Service {

    private static final String TAG = "FpsOverlay";

    /** 超过这个时长没更新，视为采集侧断了，隐藏浮层 */
    private static final long STALE_MS = 6000;
    // 读线程轮询间隔见 Reading.readIntervalMs：活跃 500ms，空闲退避 2000ms
    /** UI tick 间隔；与读线程的节奏无关，各自跑各自的 */
    private static final long TICK_MS = 500;
    /** 没拿到悬浮窗权限时 addView 必然失败，按这个间隔重试，授权后自动出现 */
    private static final long ADD_RETRY_MS = 3000;
    private static final int ADD_RETRY_MAX = 40;
    /** 没有悬浮窗权限时多久重看一次（这个状态下不停服务，见 addRetryTask） */
    private static final long PERM_RECHECK_MS = 30000;
    /**
     * 服务健康状态文件（与 pos.txt 同目录）：看护脚本靠它区分"App 进程在"和"Service 真的在跑"。
     * 只按 pidof 判活的话，addView 重试到上限后 stopSelf() 的服务会被当成"已恢复"。
     */
    private static final String STATE_NAME = "overlay.state";
    /** 状态心跳间隔。guard 侧失联阈值是 30 秒，2 秒一跳足够密，也不会给 FUSE 添负担 */
    private static final long STATE_EVERY_MS = 2000;

    private WindowManager wm;
    private View root;
    private WindowManager.LayoutParams lp;
    private GradientDrawable boxBg;
    /**
     * 窗口几何（位置 + 无读数时收起的 1×1 透明可见占位，防 ColorOS 等 ROM 把无可见窗口的
     * App 冻进 freezer）与失败重试节奏；只在主线程读写。
     */
    private final OverlayLayout layout = new OverlayLayout("top_left", true);
    private TextView tvFps;
    /** 第二行：帧间隔 P95 / 卡顿占比 / 电池温度，只在标准与图表档显示 */
    private TextView tvMeta;
    /** 图表档（mode.txt = chart）：在读数下面挂一条最近 40 拍的折线，仍然不接收触摸 */
    private FrameSparklineView spark;
    /** 已应用的显示形态（Reading.MODE_*），只在翻转时改一次子 View 的可见性 */
    private String appliedMode = null;
    /** 上一次推进折线用的读数文件 mtime：一份文件 = 一拍，同一点不重复推 */
    private long lastPushStamp = 0;
    /** 上一拍推点的时刻（样本产出时间）：用来判"中间空了一大段"，见 CHART_GAP_MS */
    private long lastPushAt = 0;
    /**
     * 相邻两个折线点隔了多久就算"断了"：正常 1 秒一拍，退出游戏后脚本写 "--" 不再推点，
     * 回来时如果还接着画，上一局最后几拍会和这一局的头几拍连成一条线，看着像"这局一直在跑"。
     * 3 拍足够容忍偶发的一次丢拍，又不会把真正的换局糊过去。
     */
    private static final long CHART_GAP_MS = 3000;
    private final Handler h = new Handler(Looper.getMainLooper());
    /** 读线程要把它写进 overlay.state，故跨线程可见 */
    private volatile String curPos = "";
    private volatile boolean attached = false;
    private volatile int addRetry = 0;
    /** pos.txt 写了 off（或读到 off）后置位，tick 不再排队（读线程也据此退出，故 volatile） */
    private volatile boolean stopping = false;
    /**
     * 用户显式关了浮层。只有这种情况才在状态文件里写 stopping=1；服务被系统回收或
     * addView 重试到上限自停时必须留 stopping=0，否则看护脚本会以为"用户关了"而不恢复。
     */
    private volatile boolean userStopped = false;
    /** 上一次写状态文件的时刻，只在读线程里读写 */
    private long lastStateAt = 0;

    /** 上一次是否显示数字，只在翻转时打日志，避免刷屏 */
    private Boolean shown = null;
    /** 上一次读的读数文件，切换时打一条日志 */
    private String lastPath = "";
    /** tick 计数，用来出心跳日志 */
    private int beats = 0;
    /** 读线程产出的最新样本；主线程只读它 */
    private volatile Sample sample;
    /** 上一次已经刷到 UI 上的样本（内容相同就不重复 setText） */
    private Sample applied;
    /**
     * 最近一次收到位置/关闭命令的时刻。读线程每 500ms 读一次 pos.txt，主线程可能在命令生效
     * 之后才消费到"命令之前读出来的"那份样本——里面是旧位置，usePos 会拿它把刚设好的位置
     * 又切回去（真机上表现为"选了右下角，一秒钟后自己跳回左上角"）。比这个时刻更早产出的
     * 样本直接丢弃。
     *
     * 记的是 {@link SystemClock#elapsedRealtime()}（开机以来的单调毫秒），不是墙钟：
     * 手动校时或 NTP 回拨会让墙钟倒退，`s.at < cmdAt` 从此恒成立，浮层就停在原地再也不刷了。
     * 只有跟文件 mtime 比新鲜度的地方才用墙钟——mtime 本身是墙钟。
     */
    private volatile long cmdAt = 0;
    /** 读线程停摆（FUSE 卡住等）后置位，恢复时强制重刷一次 */
    private boolean stalled = false;
    private Thread reader;
    private long bornAt = 0;

    /**
     * 读线程产出的不可变样本：主线程拿到它只做两件事——判 pos 变更、按 fps 刷字。
     * 这样"读文件"这一步再慢也卡不到 UI 线程，卡住时最多表现为样本变旧。
     */
    private static final class Sample {
        final long at;          // 产出这份样本的时刻（单调毫秒，与 cmdAt 同一口径）
        final String pos;       // pos.txt 的内容，null 表示读不到
        final int fps;          // >= 0 有效；-1 表示该隐藏
        final int hz;           // 本窗口内有新增帧的最高刷新率，0 表示没拿到
        final String ft;        // 帧间隔 P95（"16.0" 这种），null 表示这一拍没有有效窗口
        final String jank;      // 卡顿占比（"1.2"），null 表示没有数据
        final String temp;      // 温度（"41"），null 表示没有数据
        final String tempSrc;   // 温度来源：BAT / SOC / CPU，null 表示老脚本（按电池显示）
        final String mode;      // mode.txt 的内容（chart / compact），null 表示读不到
        final String path;      // 读数来源文件
        final long age;         // 采样时该文件已多久没更新
        final long stamp;       // 读数文件的 mtime，一份文件 = 一拍；0 表示没有读数
        final String why;       // 隐藏原因

        Sample(long at, String pos, int fps, int hz, String ft, String jank, String temp, String tempSrc,
               String mode, String path, long age, long stamp, String why) {
            this.at = at; this.pos = pos; this.fps = fps; this.hz = hz;
            this.ft = ft; this.jank = jank; this.temp = temp; this.tempSrc = tempSrc; this.mode = mode;
            this.path = path; this.age = age; this.stamp = stamp; this.why = why;
        }

        boolean sameAs(Sample o) {
            if (o == null) return false;
            return fps == o.fps && hz == o.hz && eq(pos, o.pos) && eq(path, o.path) && eq(why, o.why)
                    && eq(ft, o.ft) && eq(jank, o.jank) && eq(temp, o.temp) && eq(tempSrc, o.tempSrc)
                    && eq(mode, o.mode);
        }

        private static boolean eq(String a, String b) { return a == null ? b == null : a.equals(b); }
    }

    private final Runnable tick = new Runnable() {
        @Override
        public void run() {
            try {
                // 主线程只读内存里的样本：不做任何文件 IO，FUSE 再慢也卡不住 UI
                Sample s = sample;
                long now = SystemClock.elapsedRealtime();   // 与 sample.at / bornAt 同口径，见 cmdAt
                if (s == null) {
                    if (!stalled && now - bornAt > STALE_MS) {
                        stalled = true;
                        showIdle("读线程 " + (now - bornAt) + "ms 还没产出样本");
                    }
                } else if (now - s.at > STALE_MS) {
                    if (!stalled) {
                        stalled = true;
                        showIdle("读线程已 " + (now - s.at) + "ms 没产出样本（读文件可能卡住）");
                    }
                } else {
                    if (stalled) { stalled = false; applied = null; }   // 恢复后强制重刷一次
                    apply(s);
                }
                // 位置/尺寸统一同步：上次 updateViewLayout 失败的话，按退避到点后在这里重试。
                // 必须放在 apply(s) 之外：内容没变时 apply 会因 sameAs 早退，失败的重试不能被它挡掉。
                ensureWindowSynced(now);
                // 每 30 秒留一条心跳：真机排查时能立刻判断 handler 是否还活着
                if (++beats % 60 == 0) Log.d(TAG, "心跳 " + beats + " attached=" + attached);
            } catch (Throwable t) {
                Log.w(TAG, "tick 失败", t);
            } finally {
                if (!stopping) h.postDelayed(this, TICK_MS);
            }
        }
    };

    private final Runnable addRetryTask = new Runnable() {
        @Override
        public void run() {
            if (stopping || attached) return;
            // 没有悬浮窗权限就别按 3 秒一次空转：guard 见心跳没了就唤醒，起来又重试 40 次再停，
            // 表现是"每两分钟自停自起"、通知反复闪、日志每轮刷一遍。这里留在原地、半分钟看一次，
            // 用户去设置页点开之后下一次检查就挂上了。
            if (!Settings.canDrawOverlays(OverlayService.this)) {
                if (addRetry < ADD_RETRY_MAX) Log.w(TAG, "缺少悬浮窗权限：等用户授权（每 30 秒重看）");
                addRetry = 0;
                showIdle("缺少悬浮窗权限：设置 → 特殊应用权限 → 悬浮窗");
                h.removeCallbacks(this);
                h.postDelayed(this, PERM_RECHECK_MS);
                return;
            }
            if (addRetry >= ADD_RETRY_MAX) {
                Log.w(TAG, "有悬浮窗权限但仍加不上浮层（" + ADD_RETRY_MAX + " 次），退出");
                stopSelf();
                return;
            }
            addRetry++;
            tryAddView();
        }
    };

    @Override
    public IBinder onBind(Intent i) { return null; }

    /**
     * 位置/关闭走显式命令，不再依赖"每 500ms 读 pos.txt"这一条路：
     * 真机上发现文件轮询在个别 ROM 上会停摆（进程没冻结、handler 却不再回调），
     * 关浮层就成了"点了没反应"。
     */
    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        String pos = intent == null ? null : intent.getStringExtra("pos");
        if (pos != null) {
            Log.i(TAG, "收到位置命令 " + pos);
            // 每一路命令都先把位置落盘：通知栏关浮层、广播命令、设置页都汇到这里。
            // pos.txt 写对了，服务被系统杀掉重拉时才不会把浮层又摆回原位。
            // （1.7.11 起 MainActivity 不再接受 pos，落盘从入口挪到了这里与 WakeReceiver）
            PosFile.Result r = PosFile.save(dataDir(this), pos);
            if (r != PosFile.Result.OK) Log.w(TAG, "pos.txt 没写成功：" + pos + "（" + r + "）");
            // 先打时间戳：这之后读线程读到的 pos.txt 一定是新值
            cmdAt = SystemClock.elapsedRealtime();
            if ("off".equals(pos)) { shutdown(); return START_NOT_STICKY; }
            curPos = pos;
            // 没挂载时也要把 lp 更新掉：授权是异步的（addRetry 每 3s 重试一次），
            // 那时 addView 用的就是 lp。只改 curPos 会让浮层停在默认位置，而 pos.txt 里
            // 写的是同一个值，usePos 的相等判断恒成立，之后也不会自己纠正。
            layout.wantPos(pos);
            syncWindowLayout();
            return START_STICKY;
        }
        return START_STICKY;
    }

    /** 关浮层：撤视图、停服务；pos.txt 由调用方写好，看护脚本据此不再拉起 */
    private void shutdown() {
        userStopped = true;
        stopping = true;
        h.removeCallbacksAndMessages(null);
        try {
            if (attached && root != null && wm != null) wm.removeView(root);
        } catch (Throwable t) {
            Log.w(TAG, "removeView 失败", t);
        }
        attached = false;
        stopSelf();
    }

    @Override
    public void onCreate() {
        super.onCreate();
        Log.i(TAG, "service create");
        // target 34：Android 14 起 startForeground 必须带类型，且要与 Manifest 的
        // foregroundServiceType 一致，否则抛 MissingForegroundServiceTypeException。
        // 34 以下用两参版本：Manifest 里声明的类型会被系统采纳，而 specialUse 这个常量
        // 在低版本系统上还不存在，没必要提前传。
        Notification n = buildNotification();
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(1, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
        } else {
            startForeground(1, n);
        }
        buildOverlay();
        bornAt = SystemClock.elapsedRealtime();
        startReader();
        h.post(tick);
    }

    /**
     * 起读线程：pos.txt 与 fps.txt 的轮询全部在这里做，主线程只消费产出的样本。
     * 之前这些读都在 tick 里，FUSE 一旦卡住就会把主线程一起拖死（浮层定住、日志停摆）。
     */
    private void startReader() {
        if (reader != null) return;
        reader = new Thread(new Runnable() {
            @Override
            public void run() {
                while (!stopping) {
                    // 节流用单调钟：墙钟被回拨时 lastStateAt 会停在"未来"，状态文件几十秒不更新，guard 就判"失联"反复唤醒。落盘的时间戳仍用墙钟——人按真实时间读它。
                    long mono = SystemClock.elapsedRealtime();
                    if (mono - lastStateAt >= STATE_EVERY_MS) {
                        lastStateAt = mono;
                        writeState(System.currentTimeMillis());
                    }
                    long interval = Reading.READ_IDLE_MS;
                    try {
                        sample = makeSample();
                        // 1.8.2 性能项：空闲（不在游戏 / 读数过期）时退避到 2 秒一轮，与脚本的
                        // "-- 0" 节拍一致；活跃时仍 500ms。从桌面切回游戏最多多等 2 秒出数。
                        interval = Reading.readIntervalMs(sample != null ? sample.fps : -1);
                    } catch (Throwable t2) {
                        Log.w(TAG, "读线程异常", t2);
                    }
                    if (stopping) break;
                    try {
                        Thread.sleep(interval);
                    } catch (InterruptedException e) {
                        break;
                    }
                }
                // 退出前落一份最终状态：命令关闭时是 stopping=1（看护脚本据此不再拉起），
                // 服务被回收时留的是最后一次正常心跳，超时后由看护脚本判"失联"并恢复。
                writeState(System.currentTimeMillis());
            }
        }, "fps-reader");
        reader.setDaemon(true);
        reader.start();
    }

    /**
     * 常驻通知：一条"这东西在跑"的线索，外加一个「关闭浮层」按钮。
     *
     * 按钮不直接 stopSelf：那样 pos.txt 还停在旧位置，看护脚本下一轮（20 秒内）就把浮层
     * 又拉起来了。这里直接把 pos=off 送给服务（PendingIntent.getForegroundService），
     * 由 onStartCommand 先落盘 pos.txt 再 shutdown——与用户点菜单里那个「关闭浮层」
     * 同一条路径，但不经过 Activity：1.7.11 起 MainActivity 不再接受外部 pos 命令。
     */
    private Notification buildNotification() {
        String ch = "fps";
        NotificationChannel c = new NotificationChannel(ch, "帧率浮层", NotificationManager.IMPORTANCE_MIN);
        c.setShowBadge(false);
        NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        if (nm != null) nm.createNotificationChannel(c);
        Notification.Builder b = new Notification.Builder(this, ch);
        b.setContentTitle("帧率浮层").setContentText("正在显示").setSmallIcon(android.R.drawable.ic_menu_info_details);
        // 点通知本体打开历史页（1.8.2 起）。以前本体与按钮共用下面这个 pos=off 的 PendingIntent：
        // 游戏里下拉通知栏误触到通知条就把浮层关了，看护脚本看到 pos=off 也不再拉起，只能手动恢复。
        Intent open = new Intent(this, HistoryActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        b.setContentIntent(PendingIntent.getActivity(this, 1, open,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE));
        // 只有「关闭浮层」按钮走 pos=off：直接送给服务（PendingIntent.getForegroundService），
        // 由 onStartCommand 先落盘 pos.txt 再 shutdown——与菜单里那个「关闭浮层」同一条路径
        Intent off = new Intent(this, OverlayService.class).putExtra("pos", "off");
        PendingIntent pi = PendingIntent.getForegroundService(this, 0, off,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        b.addAction(new Notification.Action.Builder(
                android.graphics.drawable.Icon.createWithResource(
                        this, android.R.drawable.ic_menu_close_clear_cancel),
                "关闭浮层", pi).build());
        return b.build();
    }

    private int dp(float v) {
        return (int) TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics());
    }

    private void buildOverlay() {
        wm = (WindowManager) getSystemService(WINDOW_SERVICE);

        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setGravity(Gravity.CENTER);
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(0x4D000000);          // 约 30% 黑，压在亮背景上也看得清
        bg.setCornerRadius(dp(4));
        boxBg = bg;
        box.setBackground(bg);
        box.setPadding(dp(5), dp(1), dp(5), dp(2));

        tvFps = new TextView(this);
        tvFps.setText("--");
        tvFps.setTextSize(11);
        tvFps.setTextColor(Color.parseColor("#8CFFA8"));
        tvFps.setTypeface(android.graphics.Typeface.DEFAULT_BOLD);
        tvFps.setIncludeFontPadding(false);
        tvFps.setShadowLayer(dp(2), 0, 0, Color.BLACK);
        tvFps.setGravity(Gravity.CENTER);
        box.addView(tvFps);

        tvMeta = new TextView(this);
        tvMeta.setTextSize(9);
        tvMeta.setTextColor(Color.parseColor("#C8C8C8"));
        tvMeta.setIncludeFontPadding(false);
        tvMeta.setShadowLayer(dp(2), 0, 0, Color.BLACK);
        tvMeta.setGravity(Gravity.CENTER);
        tvMeta.setVisibility(View.GONE);
        box.addView(tvMeta);

        // 折线默认不挂出来：图表模式由设置页写 mode.txt 打开，读线程读到再切可见性。
        // 宽度固定 140dp：点数固定 40，宽度跟着文字长度走会让折线每秒抖一下。
        spark = new FrameSparklineView(this);
        LinearLayout.LayoutParams slp = new LinearLayout.LayoutParams(dp(140), dp(36));
        slp.topMargin = dp(1);
        spark.setVisibility(View.GONE);
        box.addView(spark, slp);

        lp = new WindowManager.LayoutParams(
                WindowManager.LayoutParams.WRAP_CONTENT,
                WindowManager.LayoutParams.WRAP_CONTENT,
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                        | WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
                        | WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
                        | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                PixelFormat.TRANSLUCENT);
        // 不能调高：Android 12 起，穿透到其它应用的触摸只有在上方窗口不透明度 <= 0.8
        // （InputManager 的 maximum obscuring opacity）时才放行，超过会被系统直接丢弃，
        // FLAG_NOT_TOUCHABLE 也救不了——游戏在这块区域会"点不动"。
        lp.alpha = 0.8f;
        if (Build.VERSION.SDK_INT >= 28) {
            // 刘海/挖孔屏：允许浮层延伸到短边 cutout 区域。不设时部分 ROM 横屏会把浮层从刘海一侧
            // 整体挤开，top_left 贴不到真实左上角；目标机是居中打孔，横屏时挖孔在短边中间，不挡角落读数。
            lp.layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES;
        }

        root = box;
        // 1.8.4：无读数时不再 setVisibility(GONE)。View.GONE 的窗口对系统等于"没有可见窗口"，
        // ColorOS / HyperOS 会把 App 进程冻进 freezer；进入对局后 fpsd 刚写出第一份读数时
        // 进程已经冻住，tick 无法回调，浮层永远出不来，只能靠抢焦点把游戏切走才能解冻。
        // 现在始终保留一个 1×1 透明、不可聚焦不可触摸的可见窗口占位（pos=off 时整个服务退出）。
        // 位置与紧凑/展开由 OverlayLayout 统一管理：addView 前先把期望几何写进 lp。
        curPos = read("pos.txt", "top_left");
        layout.wantPos(curPos);
        layout.wantCompact(true);
        tryAddView();
    }

    /**
     * 位置与紧凑/展开走同一个入口：先把期望几何写进 LayoutParams 与 root 外观，再 updateViewLayout。
     * 失败不丢期望态（layout.desired 保留新值），由 markFailed 排退避重试，tick 每拍 ensureWindowSynced；
     * 未挂载时只更新 lp，等 tryAddView 用最新参数挂载。
     */
    private void syncWindowLayout() {
        if (root == null || lp == null) return;
        applyGeometry();
        if (!attached || wm == null) return;
        try {
            wm.updateViewLayout(root, lp);
            layout.markSynced();
        } catch (Throwable t) {
            layout.markFailed(SystemClock.elapsedRealtime());
            OverlayLayout.Geometry g = layout.desired();
            Log.w(TAG, "updateViewLayout 失败（pos=" + g.pos + " compact=" + g.compact + "），稍后重试", t);
        }
    }

    /** tick 里每拍调用：上次 updateViewLayout 失败且退避到点就重试，直到生效 */
    private void ensureWindowSynced(long now) {
        if (!attached || wm == null || root == null || lp == null) return;
        if (layout.due(now)) syncWindowLayout();
    }

    /** 把期望几何写进 lp 与 root 外观（只改内存参数，不触发 WindowManager 调用） */
    private void applyGeometry() {
        OverlayLayout.Geometry g = layout.desired();
        int gravity;
        if (g.gravity == OverlayLayout.GRAVITY_TOP_RIGHT) gravity = Gravity.TOP | Gravity.RIGHT;
        else if (g.gravity == OverlayLayout.GRAVITY_BOTTOM_LEFT) gravity = Gravity.BOTTOM | Gravity.LEFT;
        else if (g.gravity == OverlayLayout.GRAVITY_BOTTOM_RIGHT) gravity = Gravity.BOTTOM | Gravity.RIGHT;
        else if (g.gravity == OverlayLayout.GRAVITY_TOP_CENTER) gravity = Gravity.TOP | Gravity.CENTER_HORIZONTAL;
        else if (g.gravity == OverlayLayout.GRAVITY_MID_RIGHT) gravity = Gravity.CENTER_VERTICAL | Gravity.RIGHT;
        else gravity = Gravity.TOP | Gravity.LEFT;
        lp.gravity = gravity;
        lp.x = dp(g.xDp);
        lp.y = dp(g.yDp);
        if (g.compact) {
            lp.width = 1;
            lp.height = 1;
            root.setBackground(null);
            root.setPadding(0, 0, 0, 0);
        } else {
            lp.width = WindowManager.LayoutParams.WRAP_CONTENT;
            lp.height = WindowManager.LayoutParams.WRAP_CONTENT;
            root.setBackground(boxBg);
            root.setPadding(dp(5), dp(1), dp(5), dp(2));
        }
        root.setVisibility(View.VISIBLE);
    }

    /**
     * 无读数时把悬浮窗收成 1×1 透明可见窗口，有读数时恢复气泡。
     * 关键不是尺寸而是 {@code View.VISIBLE}：窗口只要可见，前台服务进程就有可见窗口，
     * ROM 不再按"后台无窗口缓存进程"冻结它；1×1 且无背景，肉眼不可见、也不拦截触摸。
     * 与位置共用 syncWindowLayout：同状态不重复调用；上次失败则交给 ensureWindowSynced 按退避重试。
     */
    private void setCompactWindow(boolean wantCompact) {
        if (root == null || lp == null) return;
        layout.wantCompact(wantCompact);
        if (layout.due(SystemClock.elapsedRealtime())) syncWindowLayout();
    }

    /** 加不上就重试：没授权时 addView 一定失败，用户去打开开关后不该还得手动重启服务 */
    private void tryAddView() {
        if (attached || stopping) return;
        applyGeometry();     // 未挂载期间位置/紧凑可能已变，addView 必须用最新 lp
        try {
            wm.addView(root, lp);
            attached = true;
            layout.markSynced();
            addRetry = 0;
            Log.i(TAG, "浮层已挂载，pos=" + curPos);
        } catch (Throwable t) {
            attached = false;
            Log.w(TAG, "addView 失败（第 " + (addRetry + 1) + " 次），多半是没给悬浮窗权限", t);
            h.removeCallbacks(addRetryTask);
            h.postDelayed(addRetryTask, ADD_RETRY_MS);
        }
    }

    /** 返回 true 表示本服务该停了 */
    private boolean usePos(String pos) {
        if (pos == null) pos = "top_left";
        // 先判 off：位置没变时会被相等判断挡掉，关闭就永远不生效
        if ("off".equals(pos)) {
            Log.i(TAG, "读到 off，隐藏并停止");
            shutdown();
            return true;
        }
        if (pos.equals(curPos)) return false;
        Log.i(TAG, "位置切换 " + curPos + " -> " + pos);
        curPos = pos;
        layout.wantPos(pos);
        syncWindowLayout();
        return false;
    }

    /** 读数/位置文件所在目录；算一次就存着——读线程每 500ms 要用好几回，别每次都走 binder */
    private volatile File filesDir;

    /**
     * 共享文件目录：external files；个别 ROM 上 getExternalFilesDir 返回 null，
     * 退回同路径的绝对路径。MainActivity 写 pos.txt 也走这里——两边目录不一致时，
     * 用户点了位置/关闭、服务却读到另一份旧文件。
     */
    static File dataDir(android.content.Context c) {
        return Reading.dirOr(c.getExternalFilesDir(null),
                new File("/sdcard/Android/data/com.libai4hao.fpsoverlay/files"));
    }

    private File dir() {
        File d = filesDir;
        if (d != null) return d;
        d = dataDir(this);
        filesDir = d;
        return d;
    }

    /**
     * 写服务健康状态（读线程里跑，不占主线程）：一行 key=value。
     * 看护脚本据此判断 Service 是否真的在跑，而不是拿 pidof 当替代品——
     * addView 重试到上限后服务会 stopSelf()，进程却还留着。
     *
     * 写临时文件本身不 fsync（每 2 秒重写一次，丢一拍无所谓）、失败即丢；
     * 但替换复用 PosFile.replace（1.8.2 外审复核）：不能像旧实现那样"改名失败就先把旧文件删掉"，
     * 否则第二步再失败会把上一拍的健康状态也弄丢，看护脚本当成就地失联。
     */
    private void writeState(long now) {
        File d = dir();
        File tmp = new File(d, STATE_NAME + ".tmp");
        File dst = new File(d, STATE_NAME);
        OutputStreamWriter w = null;
        try {
            w = new OutputStreamWriter(new FileOutputStream(tmp), "UTF-8");
            w.write("beat=" + (now / 1000)
                    + " attached=" + (attached ? 1 : 0)
                    + " retry=" + addRetry
                    + " stopping=" + (userStopped ? 1 : 0)
                    + " pos=" + curPos + "\n");
            w.close();
            w = null;
            // 临时文件 + 可恢复替换：guard 不会读到写了一半的状态，覆盖失败也不丢旧状态
            PosFile.Result rr = PosFile.replace(tmp, dst, PosFile.REAL_OPS);
            if (rr != PosFile.Result.OK) {
                Log.w(TAG, "写 " + STATE_NAME + " 失败: " + rr);
            }
        } catch (Throwable t) {
            Log.w(TAG, "写 " + STATE_NAME + " 失败", t);
            tmp.delete();
        } finally {
            try { if (w != null) w.close(); } catch (Throwable ignored) { }
        }
    }

    /** 读文件首行；读不到返回 null。 */
    private String readFirstLine(File f) {
        if (!f.exists()) return null;
        BufferedReader r = null;
        try {
            r = new BufferedReader(new FileReader(f));
            String s = r.readLine();
            if (s != null && s.trim().length() > 0) return s.trim();
        } catch (Throwable ignored) {
        } finally {
            try { if (r != null) r.close(); } catch (Throwable ignored) { }
        }
        return null;
    }

    private String read(String name, String def) {
        String s = readFirstLine(new File(dir(), name));
        return s != null ? s : def;
    }

    /**
     * 两个候选读数文件：/data/local/tmp 那份权限 0644，绕开部分 ROM 对 external files 的 FUSE 限制；
     * external files 是历史路径，采集脚本先写它再镜像过去。
     */
    private File[] fpsCandidates() {
        return new File[] { new File("/data/local/tmp/fps.txt"), new File(dir(), "fps.txt") };
    }

    /** 读线程里跑：读两份 fps.txt + pos.txt + mode.txt，判新鲜度，产出样本。除了日志不碰任何 UI */
    private Sample makeSample() {
        // 两个钟各司其职：mono 记样本时刻（与 cmdAt 同口径，校时回拨也不影响先后判断）；
        // wall 只用来和 mtime 比"多久没更新"——mtime 自己就是墙钟。
        long mono = SystemClock.elapsedRealtime();
        long wall = System.currentTimeMillis();
        String pos = readFirstLine(new File(dir(), "pos.txt"));
        // 显示形态也走文件：设置页写 minimal / standard / chart，读线程与 pos.txt
        // 同一条通路取，不新增 binder 与广播。读不到（老版本没有这个文件）按极简，
        // 这是默认档——用户要的是"角落一个帧率数字"，详细信息得自己去开。
        String mode = Reading.displayMode(readFirstLine(new File(dir(), "mode.txt")));
        File[] cands = fpsCandidates();
        // 按更新时间从新到旧试。镜像写 /data/local/tmp 失败时，那份会停在旧内容上，
        // 只判"存在且可读"会一直读到过期读数、把浮层藏掉，而更新鲜的那份就在旁边。
        Arrays.sort(cands, new Comparator<File>() {
            @Override
            public int compare(File a, File b) {
                return Long.compare(b.lastModified(), a.lastModified());
            }
        });

        long newestAge = wall - cands[0].lastModified();
        if (newestAge > STALE_MS) {
            return new Sample(mono, pos, -1, 0, null, null, null, null, mode, null, newestAge, 0,
                    "读数过期（最新 " + cands[0].getPath() + " 已 " + newestAge + "ms 未更新）");
        }

        for (File f : cands) {
            long mod = f.lastModified();
            long age = wall - mod;
            if (age > STALE_MS) break;              // 后面的只会更旧，不用再看
            String line = readFirstLine(f);
            if (line == null) continue;             // 读不到（权限 / 空文件），试下一份
            String[] p = line.trim().split("\\s+");
            // "--" 表示游戏不在前台：这份是新鲜的，按它隐藏，不要拿另一份的旧数字顶上
            if (p.length >= 1 && "--".equals(p[0])) {
                return new Sample(mono, pos, -1, 0, null, null, null, null, mode, f.getPath(), age, 0,
                        "读数为 --（" + f.getPath() + "）");
            }
            int fps;
            try { fps = (int) Float.parseFloat(p[0]); } catch (Throwable t) { continue; }
            int hz = 0;
            if (p.length >= 2) {
                try { hz = (int) Float.parseFloat(p[1]); } catch (Throwable ignored) { }
            }
            return new Sample(mono, pos, fps, hz, Reading.frameTime(p),
                    Reading.jankPercent(p), Reading.tempC(p), Reading.tempSource(p), mode, f.getPath(), age, mod, null);
        }
        return new Sample(mono, pos, -1, 0, null, null, null, null, mode, null, 0, 0, "两份读数都不可用");
    }

    /** 帧间隔列的解析见 {@link Reading#frameTime(String[])}：纯函数，单测在 tests/java */

    /** 主线程里跑：把一份样本落到 UI 上；内容没变就什么都不做 */
    private void apply(Sample s) {
        // 命令之前产出的样本里 pos 是旧值：拿它走 usePos 会把刚设好的位置切回去。
        // 只丢这一份，下一份（命令之后读的）就是新值。
        if (s.at < cmdAt) return;
        // 显示形态先切（幂等、便宜）：图表档要当拍就开始积累折线点，
        // 不能等 sameAs 放行——第一次切到图表档时读数往往没变。
        if (!s.mode.equals(appliedMode)) {
            appliedMode = s.mode;
            applyModeUi(s.mode);
        }
        // 折线按"拍"推进，必须放在 sameAs 早退之前：数值稳定时（满帧、jank 恒 0、
        // 温度 5 拍才变）sameAs 会一直相等，推点若只在数值变化时做，时间轴就是冻的。
        // 一份 fps.txt = 一拍，用 mtime 去重，500ms 的读线程不会把同一点推两次。
        if (s.fps >= 0 && Reading.MODE_CHART.equals(appliedMode) && spark != null
                && s.stamp != 0 && s.stamp != lastPushStamp) {
            // 中间空过 3 拍以上（退出游戏、切去别的前台）就当成新的一段：上一局的尾巴
            // 不能和这一局的头连成一条线。只清点，不清 targetHz（下一拍自己会填）。
            if (lastPushAt > 0 && s.at - lastPushAt > CHART_GAP_MS) spark.reset();
            lastPushStamp = s.stamp;
            lastPushAt = s.at;
            spark.pushSample(s.fps, s.hz);
        }
        // 注意：下面的 sameAs 早退是"内容没变就不刷 UI"，而 mode 在 Sample.sameAs 里参与比较。
        // 这条隐式契约是切档能立刻生效的原因——applyModeUi 只负责"藏"（极简档把第二行
        // GONE），"露"靠 showReading；若哪天把 mode 从 sameAs 里去掉，满帧 + 卡顿恒 0 时
        // 从极简切到标准，第二行会一直不出现。改 sameAs 前先看这条注释。
        if (s.sameAs(applied)) return;
        applied = s;
        // 先处理 pos：读到 off 会 shutdown，后面就不用刷了
        if (s.pos != null && usePos(s.pos)) return;
        if (s.fps >= 0) showReading(s);
        else showIdle(s.why);
    }

    /** 三档只差两处可见性：第二行只在中两档、折线只在图表档 */
    private void applyModeUi(String mode) {
        boolean chart = Reading.MODE_CHART.equals(mode);
        boolean meta = chart || Reading.MODE_STANDARD.equals(mode);
        if (spark != null) spark.setVisibility(chart ? View.VISIBLE : View.GONE);
        if (!meta && tvMeta != null) tvMeta.setVisibility(View.GONE);
        Log.i(TAG, "显示形态切到 " + mode);
    }

    private void showReading(Sample s) {
        if (!s.path.equals(lastPath)) {
            Log.i(TAG, "读数来源切到 " + s.path + "（" + s.age + "ms 前更新）");
            lastPath = s.path;
        }
        if (shown == null || !shown) Log.i(TAG, "开始显示读数 " + s.fps + " from " + s.path);
        shown = true;
        setCompactWindow(false);
        tvFps.setText(String.valueOf(s.fps));
        // 颜色按 fps/hz 比例分档（与折线 FrameSparklineView 同一套 0.90 / 0.70 阈值）：
        // 绝对阈值 110/80 会让 60Hz 或锁 60 帧的游戏在满帧时也显示黄/红。
        tvFps.setTextColor(Color.parseColor(Reading.fpsColor(s.fps, s.hz)));
        // 极简档只留一个数字：第二行整行收起，连"取不到"都不显示
        if (Reading.MODE_MINIMAL.equals(appliedMode)) {
            if (tvMeta != null) tvMeta.setVisibility(View.GONE);
            return;
        }
        // 第二行按"能算出哪项显示哪项"拼。三项都加前缀，因为浮层离游戏 HUD 很近：
        // 单写 "16.7ms" 会被当成游戏里的网络延时（两者量级接近、都在两位数），
        // 前缀是"帧"——帧间隔 P95，和网络无关。卡顿同理，标"卡"。
        StringBuilder meta = new StringBuilder();
        if (s.ft != null) meta.append('帧').append(s.ft).append("ms");
        if (s.jank != null) {
            if (meta.length() > 0) meta.append(" · ");
            meta.append('卡').append(s.jank).append('%');
        }
        if (s.temp != null) {
            if (meta.length() > 0) meta.append(" · ");
            // 来源只在"不是电池"时标出来：电池温度是这一栏的默认含义（1.6 起一直是电池），
            // 每拍都写"电池"只是白占宽度；而没有电池节点的 ROM 上退到 SoC / CPU 时，
            // 不标来源就是把 45℃ 的 SoC 冒充成电池温度——前两行是"帧""卡"前缀，这里同样加前缀。
            if ("SOC".equals(s.tempSrc)) meta.append("SoC");
            else if ("CPU".equals(s.tempSrc)) meta.append("CPU");
            else meta.append("电池");
            meta.append(s.temp).append('℃');
        }
        if (meta.length() > 0) {
            tvMeta.setText(meta.toString());
            tvMeta.setVisibility(View.VISIBLE);
        } else {
            tvMeta.setVisibility(View.GONE);
        }
        // 折线的推点统一在 apply() 里按 mtime 做（每拍一次），这里只负责文字
    }

    private void showIdle(String why) {
        if (shown == null || shown) Log.i(TAG, "隐藏浮层：" + why);
        shown = false;
        setCompactWindow(true);
    }

    @Override
    public void onDestroy() {
        Log.i(TAG, "service destroy");
        stopping = true;
        h.removeCallbacksAndMessages(null);
        if (reader != null) reader.interrupt();
        try { if (attached && root != null && wm != null) wm.removeView(root); } catch (Throwable ignored) { }
        attached = false;
        super.onDestroy();
    }
}
