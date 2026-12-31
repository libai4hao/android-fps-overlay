package com.libai4hao.fpsoverlay;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.graphics.Color;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.Log;
import android.view.View;
import android.widget.Toast;

import java.io.File;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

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
    // 读线程轮询间隔见 Reading.readIntervalMs：活跃 1000ms，空闲退避 2000ms
    /**
     * 健康检查 tick 间隔（1.8.7 性能项：原 500ms）。只做过期检查、窗口几何退避重试与心跳日志；
     * 新样本到达时读线程会 post {@link #applyNow} 即时刷新，不再靠更密的 tick 拉数据。
     */
    private static final long TICK_MS = 1000;
    /** 没拿到悬浮窗权限时 addView 必然失败，按这个间隔重试，授权后自动出现 */
    private static final long ADD_RETRY_MS = 3000;
    private static final int ADD_RETRY_MAX = 40;
    /** 没有悬浮窗权限时多久重看一次（这个状态下不停服务，见 addRetryTask） */
    private static final long PERM_RECHECK_MS = 30000;
    /**
     * 服务健康状态文件（与 pos.txt 同目录）：看护脚本靠它区分"App 进程在"和"Service 真的在跑"。
     * 只按 pidof 判活的话，addView 重试到上限后 stopSelf() 的服务会被当成"已恢复"。
     */
    /**
     * 状态心跳间隔。guard 侧失联阈值 SERVICE_STALE 是 30 秒，10 秒一跳仍有 3 个周期余量，
     * 却把 tmp + rename 的写入次数降到原来的 1/5；attached / pos / retry 变化时由
     * markStateDirty() 立刻写一份，不等下一个心跳。
     */
    private static final long STATE_EVERY_MS = 10000;

    /** 窗口 View / LayoutParams / 几何同步（1.8.5 拆到 OverlayWindowController） */
    private OverlayWindowController win;
    /** 读数来源（1.8.5 拆到 OverlayReader） */
    private OverlayReader src;
    /** 已应用的显示形态（Reading.MODE_*），只在翻转时改一次子 View 的可见性 */
    private String appliedMode = null;
    /** 上一次推进折线用的读数文件 mtime：一份文件 = 一拍，同一点不重复推 */
    private long lastPushStamp = 0;
    /** 上一拍推点的时刻（样本产出时间）：用来判"中间空了一大段"，见 CHART_GAP_MS */
    private long lastPushAt = 0;
    /**
     * 相邻两个折线点隔了多久就算"断了"：退出游戏后脚本写 "--" 不再推点，
     * 回来时如果还接着画，上一局最后几拍会和这一局的头几拍连成一条线，看着像"这局一直在跑"。
     * 1.8.20 起放宽到 5 秒：2 秒省电档正常拍距 2 秒、容忍偶发丢一拍（4 秒）不断线，
     * 1 秒档缺 4 拍以上才断。
     */
    private static final long CHART_GAP_MS = 5000;
    private final Handler h = new Handler(Looper.getMainLooper());
    /**
     * pos.txt 落盘用的单线程后台队列（1.8.21 复审）：fsync 在 FUSE 上可能几十毫秒，不能占服务主线程；
     * 位置命令只经这一条路径写盘——设置页只发命令、不再并发写同一个 pos.txt.tmp。
     */
    private final ExecutorService io = Executors.newSingleThreadExecutor();
    /** 读线程要把它写进 overlay.state，故跨线程可见 */
    private volatile String curPos = "";
    /** 挂载状态以 OverlayWindowController 为准（读线程写状态时读取） */
    private boolean isAttached() { return win != null && win.isAttached(); }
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
    /**
     * 状态文件里看得见的字段（attached / pos / retry）变了就置位，读线程下一轮立刻重写一份，
     * 不等 10 秒心跳；初值为 true 保证服务刚起（哪怕刚开机不到 10 秒）第一轮就先写一次。
     */
    private volatile boolean stateDirty = true;
    /** 主线程改了状态字段后调用；读线程下一轮轮询（≤2 秒）落盘 */
    private void markStateDirty() { stateDirty = true; }

    /** 上一次是否显示数字，只在翻转时打日志，避免刷屏 */
    private Boolean shown = null;
    /** 上一次读的读数文件，切换时打一条日志 */
    private String lastPath = "";
    /** tick 计数，用来出心跳日志 */
    private int beats = 0;
    /** 读线程产出的最新样本；主线程只读它（模型见 OverlaySample） */
    private volatile OverlaySample sample;
    /** 读线程最近一次已通知主线程刷新的样本，只在读线程读写（1.8.7 样本驱动刷新） */
    private OverlaySample notified;
    /** 上一次已经刷到 UI 上的样本（内容相同就不重复 setText） */
    private OverlaySample applied;
    /**
     * 最近一次收到位置/关闭命令的时刻。读线程按 {@link Reading#readIntervalMs} 轮询 pos.txt，主线程可能在命令生效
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
     * 主线程消费最新样本：过期（读线程停摆超过 STALE_MS）就隐藏，否则交给 apply()。
     * 由健康 tick 与读线程的即时刷新 {@link #applyNow} 共用，都在主线程执行。
     */
    private void applyLatest(long now) {
        // 主线程只读内存里的样本：不做任何文件 IO，FUSE 再慢也卡不住 UI
        OverlaySample s = sample;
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
    }

    /** 读线程拿到新样本时 post 到主线程的即时刷新；不进定时链，tick 仍是唯一心跳与过期检查 */
    private final Runnable applyNow = new Runnable() {
        @Override
        public void run() {
            if (stopping) return;
            try {
                applyLatest(SystemClock.elapsedRealtime());   // 与 sample.at / bornAt 同口径，见 cmdAt
            } catch (Throwable t) {
                Log.w(TAG, "即时刷新失败", t);
            }
        }
    };

    private final Runnable tick = new Runnable() {
        @Override
        public void run() {
            try {
                long now = SystemClock.elapsedRealtime();   // 与 sample.at / bornAt 同口径，见 cmdAt
                applyLatest(now);
                // 位置/尺寸统一同步：上次 updateViewLayout 失败的话，按退避到点后在这里重试。
                // 必须放在 apply(s) 之外：内容没变时 apply 会因 sameAs 早退，失败的重试不能被它挡掉。
                ensureWindowSynced(now);
                // 每 60 秒留一条心跳：真机排查时能立刻判断 handler 是否还活着
                if (++beats % 60 == 0) Log.d(TAG, "心跳 " + beats + " attached=" + isAttached());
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
            if (stopping || isAttached()) return;
            // 策略在 OverlayLifecycle（纯逻辑，tests/java 覆盖）：
            // 无权限 → 原地每 30 秒重看；有权限但重试到上限 → stopSelf；否则继续重试。
            OverlayLifecycle.AddAction act = OverlayLifecycle.addAction(
                    Settings.canDrawOverlays(OverlayService.this), addRetry, ADD_RETRY_MAX);
            if (act == OverlayLifecycle.AddAction.WAIT_PERMISSION) {
                // 没有悬浮窗权限就别按 3 秒一次空转：guard 见心跳没了就唤醒，起来又重试 40 次再停，
                // 表现是"每两分钟自停自起"、通知反复闪、日志每轮刷一遍。这里留在原地、半分钟看一次，
                // 用户去设置页点开之后下一次检查就挂上了。
                if (addRetry < ADD_RETRY_MAX) Log.w(TAG, "缺少悬浮窗权限：等用户授权（每 30 秒重看）");
                addRetry = 0;
                markStateDirty();
                showIdle("缺少悬浮窗权限：设置 → 特殊应用权限 → 悬浮窗");
                h.removeCallbacks(this);
                h.postDelayed(this, PERM_RECHECK_MS);
                return;
            }
            if (act == OverlayLifecycle.AddAction.STOP_SELF) {
                Log.w(TAG, "有悬浮窗权限但仍加不上浮层（" + ADD_RETRY_MAX + " 次），退出");
                stopSelf();
                return;
            }
            addRetry++;
            markStateDirty();
            tryAddView();
        }
    };

    @Override
    public IBinder onBind(Intent i) { return null; }

    /**
     * 位置/关闭走显式命令，不再依赖"轮询 pos.txt"这一条路：
     * 真机上发现文件轮询在个别 ROM 上会停摆（进程没冻结、handler 却不再回调），
     * 关浮层就成了"点了没反应"。
     */
    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        String pos = intent == null ? null : intent.getStringExtra("pos");
        if (pos != null) {
            Log.i(TAG, "收到位置命令 " + pos);
            if (!PosFile.isValidPos(pos)) {
                // 只接受白名单位置（含 off）：非法值落盘会污染 pos.txt，重启后浮层位置就坏了
                Log.w(TAG, "忽略非法位置命令：" + pos);
                return START_STICKY;
            }
            // 每一路命令都先把位置落盘：通知栏关浮层、广播命令、设置页都汇到这里。
            // pos.txt 写对了，服务被系统杀掉重拉时才不会把浮层又摆回原位。
            // （1.7.11 起 MainActivity 不再接受 pos，落盘从入口挪到了这里与 WakeReceiver；
            // 1.8.21 复审：设置页不再自己重复写一份，落盘统一走 savePosAsync 单线程后台队列）
            savePosAsync(pos);
            // 先打时间戳：这之后读线程读到的 pos.txt 一定是新值
            cmdAt = SystemClock.elapsedRealtime();
            if ("off".equals(pos)) { shutdown(); return START_NOT_STICKY; }
            curPos = pos;
            markStateDirty();
            // 没挂载时也要把 lp 更新掉：授权是异步的（addRetry 每 3s 重试一次），
            // 那时 addView 用的就是 lp。只改 curPos 会让浮层停在默认位置，而 pos.txt 里
            // 写的是同一个值，usePos 的相等判断恒成立，之后也不会自己纠正。
            if (win != null) win.wantPos(pos);
            syncWindowLayout();
            return START_STICKY;
        }
        return START_STICKY;
    }

    /**
     * pos.txt 落盘：单线程后台队列执行，不占主线程（FUSE 上 fsync 可能几十毫秒）。
     * 失败时记日志并在主线程提示一次——通知栏、广播、设置页的命令都汇到这一条路径。
     */
    private void savePosAsync(final String pos) {
        final File d = dir();
        io.execute(new Runnable() {
            @Override public void run() {
                final PosFile.Result r = PosFile.save(d, pos);
                if (r != PosFile.Result.OK) {
                    Log.w(TAG, "pos.txt 没写成功：" + pos + "（" + r + "）");
                    h.post(new Runnable() {
                        @Override public void run() {
                            Toast.makeText(getApplicationContext(),
                                    "pos.txt 没写成功（重启后可能失效）：" + pos, Toast.LENGTH_LONG).show();
                        }
                    });
                }
            }
        });
    }

    /** 关浮层：撤视图、停服务；pos.txt 已由 savePosAsync 落盘，看护脚本据此不再拉起 */
    private void shutdown() {
        userStopped = true;
        stopping = true;
        h.removeCallbacksAndMessages(null);
        if (win != null) win.remove();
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
                    if (stateDirty || mono - lastStateAt >= STATE_EVERY_MS) {
                        stateDirty = false;
                        lastStateAt = mono;
                        writeState(System.currentTimeMillis());
                    }
                    long interval = Reading.READ_IDLE_MS;
                    try {
                        OverlaySample s = src.sample(SystemClock.elapsedRealtime(), System.currentTimeMillis());
                        sample = s;
                        // 1.8.7 样本驱动刷新：新的一拍（mtime 变了）或展示内容变化时立刻唤醒主线程，
                        // 主线程的 1s tick 只做过期检查/重试兜底。空闲样本文案每拍带 age，不算新事件。
                        if (s != null && s.isNewerThan(notified)) {
                            notified = s;
                            if (!stopping) h.post(applyNow);
                        }
                        // 1.8.2 性能项：空闲（不在游戏 / 读数过期）时退避到 2 秒一轮，与脚本的
                        // "-- 0" 节拍一致；活跃时 1 秒一拍（1.8.7 起，与脚本 1 秒一拍对齐）。
                        // 1.8.21 活跃时按本次读到的文件年龄对齐到下一份写出后约 150ms 再读
                        // （Reading.alignedIntervalMs），不再固定睡 1000ms 让相位漂移。
                        // 从桌面切回游戏最多多等 2 秒出数。
                        interval = Reading.alignedIntervalMs(s != null ? s.fps : -1,
                                s != null ? s.age : -1);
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

    private void buildOverlay() {
        win = new OverlayWindowController(this);
        src = new OverlayReader(dir(), new File("/data/local/tmp/fps.txt"), STALE_MS);
        // 1.8.4：无读数时不再 setVisibility(GONE)。View.GONE 的窗口对系统等于"没有可见窗口"，
        // ColorOS / HyperOS 会把 App 进程冻进 freezer；进入对局后 fpsd 刚写出第一份读数时
        // 进程已经冻住，tick 无法回调，浮层永远出不来，只能靠抢焦点把游戏切走才能解冻。
        // 现在始终保留一个 1×1 透明、不可聚焦不可触摸的可见窗口占位（pos=off 时整个服务退出）。
        // 位置与紧凑/展开由 OverlayLayout 统一管理：addView 前先把期望几何写进 lp。
        curPos = read("pos.txt", "top_left");
        win.wantPos(curPos);
        win.setCompact(true);
        tryAddView();
    }

    /**
     * 位置与紧凑/展开走同一个入口：先把期望几何写进 LayoutParams 与视图外观，再 updateViewLayout。
     * 失败不丢期望态（layout.desired 保留新值），由 markFailed 排退避重试，tick 每拍 ensureWindowSynced；
     * 未挂载时只更新 lp，等 tryAddView 用最新参数挂载。
     */
    private void syncWindowLayout() {
        if (win != null) win.syncLayout();
    }

    /** tick 里每拍调用：上次 updateViewLayout 失败且退避到点就重试，直到生效 */
    private void ensureWindowSynced(long now) {
        if (win != null) win.ensureSynced(now);
    }

    /**
     * 无读数时把悬浮窗收成 1×1 透明可见窗口，有读数时恢复气泡。
     * 关键不是尺寸而是 {@code View.VISIBLE}：窗口只要可见，前台服务进程就有可见窗口，
     * ROM 不再按"后台无窗口缓存进程"冻结它；1×1 且无背景，肉眼不可见、也不拦截触摸。
     * 与位置共用 syncWindowLayout：同状态不重复调用；上次失败则交给 ensureWindowSynced 按退避重试。
     */
    private void setCompactWindow(boolean wantCompact) {
        if (win != null) win.setCompact(wantCompact);
    }

    /** 加不上就重试：没授权时 addView 一定失败，用户去打开开关后不该还得手动重启服务 */
    private void tryAddView() {
        if (win == null || win.isAttached() || stopping) return;
        if (win.tryAdd()) {
            addRetry = 0;
            markStateDirty();
            Log.i(TAG, "浮层已挂载，pos=" + curPos);
        } else {
            Log.w(TAG, "addView 失败（第 " + (addRetry + 1) + " 次），多半是没给悬浮窗权限");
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
        markStateDirty();
        if (win != null) win.wantPos(pos);
        syncWindowLayout();
        return false;
    }
    /** 读数/位置文件所在目录；算一次就存着——读线程每拍要用好几回，别每次都走 binder */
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
     * 写临时文件本身不 fsync（每 10 秒重写一次，丢一拍无所谓）、失败即丢；
     * 但替换复用 PosFile.replace（1.8.2 外审复核）：不能像旧实现那样"改名失败就先把旧文件删掉"，
     * 否则第二步再失败会把上一拍的健康状态也弄丢，看护脚本当成就地失联。
     */
    private void writeState(long now) {
        PosFile.Result rr = OverlayStateStore.write(dir(), now, isAttached(), addRetry, userStopped, curPos);
        if (rr != PosFile.Result.OK) {
            Log.w(TAG, "写 overlay.state 失败: " + rr);
        }
    }

    private String read(String name, String def) {
        String s = OverlayReader.readFirstLine(new File(dir(), name));
        return s != null ? s : def;
    }
    /** 主线程里跑：把一份样本落到 UI 上；内容没变就什么都不做 */
    private void apply(OverlaySample s) {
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
        // 一份 fps.txt = 一拍，用 mtime 去重，1 秒一拍的读线程不会把同一点推两次。
        if (s.fps >= 0 && Reading.MODE_CHART.equals(appliedMode) && win != null && win.spark() != null
                && s.stamp != 0 && s.stamp != lastPushStamp) {
            // 中间空过 CHART_GAP_MS（5 秒：1 秒档容忍漏 4 拍，2 秒档容忍漏 1 拍；退出游戏、切去别的前台）
            // 就当成新的一段：上一局的尾巴不能和这一局的头连成一条线。只清点，不清 targetHz（下一拍自己会填）。
            if (lastPushAt > 0 && s.at - lastPushAt > CHART_GAP_MS) win.spark().reset();
            lastPushStamp = s.stamp;
            lastPushAt = s.at;
            win.spark().pushSample(s.fps, s.hz);
        }
        // 注意：下面的 sameAs 早退是"内容没变就不刷 UI"，而 mode 在 OverlaySample.sameAs 里参与比较。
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

    /** 三档只差两处可见性：第二行只在中两档、折线只在图表档；1.8.11 起同处按档位设两行最小宽度 */
    private void applyModeUi(String mode) {
        boolean chart = Reading.MODE_CHART.equals(mode);
        boolean meta = chart || Reading.MODE_STANDARD.equals(mode);
        if (win != null && win.spark() != null) win.spark().setVisibility(chart ? View.VISIBLE : View.GONE);
        if (!meta && win != null && win.tvMeta() != null) win.tvMeta().setVisibility(View.GONE);
        if (win != null) win.applyMode(mode);
        Log.i(TAG, "显示形态切到 " + mode);
    }

    private void showReading(OverlaySample s) {
        if (!s.path.equals(lastPath)) {
            Log.i(TAG, "读数来源切到 " + s.path + "（" + s.age + "ms 前更新）");
            lastPath = s.path;
        }
        if (shown == null || !shown) Log.i(TAG, "开始显示读数 " + s.fps + " from " + s.path);
        shown = true;
        setCompactWindow(false);
        // 1.8.8：标准/图表档主行带当拍刷新率（如 "118 120Hz"），极简档仍只有一个数字；
        // 文案拼装放在纯函数 Reading.mainText / metaText 里，可在 JVM 单测直接断言。
        // setText 即使内容相同也会重绘浮层；游戏中每次重绘都会让 SurfaceFlinger 重新合成
        setTextIfChanged(win.tvFps(), Reading.mainText(s.fps, s.hz, appliedMode));
        // 颜色按 fps/hz 比例分档（与折线 FrameSparklineView 同一套 0.90 / 0.70 阈值）：
        // 绝对阈值 110/80 会让 60Hz 或锁 60 帧的游戏在满帧时也显示黄/红。
        win.tvFps().setTextColor(Color.parseColor(Reading.fpsColor(s.fps, s.hz)));
        // 极简档只留一个数字：第二行整行收起，连"取不到"都不显示
        if (Reading.MODE_MINIMAL.equals(appliedMode)) {
            if (win.tvMeta() != null) win.tvMeta().setVisibility(View.GONE);
            return;
        }
        // 第二行按"能算出哪项显示哪项"拼（1.8.8 起前缀为 "帧P95 "）。三项都加前缀，
        // 因为浮层离游戏 HUD 很近：单写 "16.7ms" 会被当成游戏里的网络延时，前缀标明
        // 这是帧间隔 P95，和网络无关；卡顿标"卡"；温度非电池来源时标 SoC / CPU。
        String meta = Reading.metaText(s.ft, s.jank, s.temp, s.tempSrc);
        if (meta.length() > 0) {
            setTextIfChanged(win.tvMeta(), meta);
            win.tvMeta().setVisibility(View.VISIBLE);
        } else {
            // 1.8.11：标准/图表档第二行暂无内容时用 INVISIBLE 保留占位高度（minWidth 140dp 也照算），
            // 避免 P95 / 温度首次出现或全部缺失时窗口高度跳一次；极简档仍在上面提前 return 时 GONE。
            win.tvMeta().setVisibility(View.INVISIBLE);
        }
        // 折线的推点统一在 apply() 里按 mtime 做（每拍一次），这里只负责文字
    }

    private static void setTextIfChanged(android.widget.TextView v, String text) {
        if (!android.text.TextUtils.equals(v.getText(), text)) v.setText(text);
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
        if (win != null) win.remove();
        // 不中断已排队的落盘任务（关浮层的 pos=off 要写完），只是不再接新任务
        io.shutdown();
        super.onDestroy();
    }
}
