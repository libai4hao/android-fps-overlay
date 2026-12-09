package com.doubao.fpsoverlay;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.graphics.Color;
import android.graphics.PixelFormat;
import android.graphics.drawable.GradientDrawable;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.util.Log;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileReader;
import java.util.Arrays;
import java.util.Comparator;

/**
 * 极简帧率浮层：屏幕上只有一个很小的数字，不拦截触摸、不抢焦点、不遮挡视野。
 * 数据来自 shell 侧 fpsd.sh 写入的 fps.txt，内容 "<fps> <hz>"，游戏不在前台时为 "-- 0"。
 *
 * 日志：adb logcat -s FpsOverlay 可以看到授权失败、位置切换、生命周期等关键状态。
 */
public class OverlayService extends Service {

    private static final String TAG = "FpsOverlay";

    /** 超过这个时长没更新，视为采集侧断了，隐藏浮层 */
    private static final long STALE_MS = 6000;
    /** 没拿到悬浮窗权限时 addView 必然失败，按这个间隔重试，授权后自动出现 */
    private static final long ADD_RETRY_MS = 3000;
    private static final int ADD_RETRY_MAX = 40;

    private WindowManager wm;
    private View root;
    private WindowManager.LayoutParams lp;
    private TextView tvFps;
    private final Handler h = new Handler();
    private String curPos = "";
    private boolean attached = false;
    private int addRetry = 0;
    /** pos.txt 写了 off（或读到 off）后置位，tick 不再排队 */
    private boolean stopping = false;
    /** 上一次是否显示数字，只在翻转时打日志，避免刷屏 */
    private Boolean shown = null;
    /** 上一次读的读数文件，切换时打一条日志 */
    private String lastPath = "";
    /** tick 计数，用来出心跳日志 */
    private int beats = 0;

    private final Runnable tick = new Runnable() {
        @Override
        public void run() {
            try {
                if (usePos(read("pos.txt", "top_left"))) return;
                if (attached) refresh();
                // 每 30 秒留一条心跳：真机排查时能立刻判断 handler 是否还活着
                if (++beats % 60 == 0) Log.d(TAG, "心跳 " + beats + " attached=" + attached);
            } catch (Throwable t) {
                Log.w(TAG, "tick 失败", t);
            } finally {
                if (!stopping) h.postDelayed(this, 500);
            }
        }
    };

    private final Runnable addRetryTask = new Runnable() {
        @Override
        public void run() {
            if (stopping || attached) return;
            if (addRetry >= ADD_RETRY_MAX) {
                Log.w(TAG, "重试 " + ADD_RETRY_MAX + " 次仍无法添加浮层，退出；请检查悬浮窗权限");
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
            if ("off".equals(pos)) { shutdown(); return START_NOT_STICKY; }
            curPos = pos;
            if (attached) applyPos(pos, true);
            return START_STICKY;
        }
        return START_STICKY;
    }

    /** 关浮层：撤视图、停服务；pos.txt 由调用方写好，看护脚本据此不再拉起 */
    private void shutdown() {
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
        h.post(tick);
    }

    private Notification buildNotification() {
        String ch = "fps";
        NotificationChannel c = new NotificationChannel(ch, "帧率浮层", NotificationManager.IMPORTANCE_MIN);
        c.setShowBadge(false);
        NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        if (nm != null) nm.createNotificationChannel(c);
        Notification.Builder b = new Notification.Builder(this, ch);
        b.setContentTitle("帧率浮层").setContentText("正在显示").setSmallIcon(android.R.drawable.ic_menu_info_details);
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

        lp = new WindowManager.LayoutParams(
                WindowManager.LayoutParams.WRAP_CONTENT,
                WindowManager.LayoutParams.WRAP_CONTENT,
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                        | WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
                        | WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
                        | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                PixelFormat.TRANSLUCENT);
        lp.alpha = 0.8f;

        root = box;
        root.setVisibility(View.GONE);   // 有读数才显示
        curPos = read("pos.txt", "top_left");
        applyPos(curPos, false);
        tryAddView();
    }

    /** 加不上就重试：没授权时 addView 一定失败，用户去打开开关后不该还得手动重启服务 */
    private void tryAddView() {
        if (attached || stopping) return;
        try {
            wm.addView(root, lp);
            attached = true;
            addRetry = 0;
            Log.i(TAG, "浮层已挂载，pos=" + curPos);
        } catch (Throwable t) {
            attached = false;
            Log.w(TAG, "addView 失败（第 " + (addRetry + 1) + " 次），多半是没给悬浮窗权限", t);
            h.removeCallbacks(addRetryTask);
            h.postDelayed(addRetryTask, ADD_RETRY_MS);
        }
    }

    private void applyPos(String pos, boolean update) {
        int g;
        int x = 0, y = 0;
        if ("top_right".equals(pos)) { g = Gravity.TOP | Gravity.RIGHT; x = dp(6); y = dp(3); }
        else if ("bottom_left".equals(pos)) { g = Gravity.BOTTOM | Gravity.LEFT; x = dp(6); y = dp(16); }
        else if ("bottom_right".equals(pos)) { g = Gravity.BOTTOM | Gravity.RIGHT; x = dp(6); y = dp(16); }
        else if ("top_center".equals(pos)) { g = Gravity.TOP | Gravity.CENTER_HORIZONTAL; y = dp(3); }
        else if ("mid_right".equals(pos)) { g = Gravity.CENTER_VERTICAL | Gravity.RIGHT; x = dp(6); }
        else { g = Gravity.TOP | Gravity.LEFT; x = dp(6); y = dp(3); }
        lp.gravity = g;
        lp.x = x;
        lp.y = y;
        if (update && attached) {
            try { wm.updateViewLayout(root, lp); } catch (Throwable t) { Log.w(TAG, "updateViewLayout 失败", t); }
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
        applyPos(pos, true);
        return false;
    }

    private File dir() {
        File d = getExternalFilesDir(null);
        if (d == null) d = new File("/sdcard/Android/data/com.doubao.fpsoverlay/files");
        return d;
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

    private void refresh() {
        long now = System.currentTimeMillis();
        File[] cands = fpsCandidates();
        // 按更新时间从新到旧试。镜像写 /data/local/tmp 失败时，那份会停在旧内容上，
        // 只判"存在且可读"会一直读到过期读数、把浮层藏掉，而更新鲜的那份就在旁边。
        Arrays.sort(cands, new Comparator<File>() {
            @Override
            public int compare(File a, File b) {
                return Long.compare(b.lastModified(), a.lastModified());
            }
        });

        long newestAge = now - cands[0].lastModified();
        if (newestAge > STALE_MS) {
            showIdle("读数过期（最新 " + cands[0].getPath() + " 已 " + newestAge + "ms 未更新）");
            return;
        }

        for (File f : cands) {
            long age = now - f.lastModified();
            if (age > STALE_MS) break;              // 后面的只会更旧，不用再看
            String line = readFirstLine(f);
            if (line == null) continue;             // 读不到（权限 / 空文件），试下一份
            String[] p = line.trim().split("\\s+");
            // "--" 表示游戏不在前台：这份是新鲜的，按它隐藏，不要拿另一份的旧数字顶上
            if (p.length >= 1 && "--".equals(p[0])) {
                showIdle("读数为 --（" + f.getPath() + "）");
                return;
            }
            int fps;
            try { fps = (int) Float.parseFloat(p[0]); } catch (Throwable t) { continue; }
            showReading(f, fps, age);
            return;
        }
        showIdle("两份读数都不可用");
    }

    private void showReading(File f, int fps, long age) {
        String path = f.getPath();
        if (!path.equals(lastPath)) {
            Log.i(TAG, "读数来源切到 " + path + "（" + age + "ms 前更新）");
            lastPath = path;
        }
        if (shown == null || !shown) Log.i(TAG, "开始显示读数 " + fps + " from " + path);
        shown = true;
        root.setVisibility(View.VISIBLE);
        tvFps.setText(String.valueOf(fps));
        tvFps.setTextColor(Color.parseColor(fps >= 110 ? "#8CFFA8" : (fps >= 80 ? "#FFD166" : "#FF8A80")));
    }

    private void showIdle(String why) {
        if (shown == null || shown) Log.i(TAG, "隐藏浮层：" + why);
        shown = false;
        root.setVisibility(View.GONE);
    }

    @Override
    public void onDestroy() {
        Log.i(TAG, "service destroy");
        stopping = true;
        h.removeCallbacksAndMessages(null);
        try { if (attached && root != null && wm != null) wm.removeView(root); } catch (Throwable ignored) { }
        attached = false;
        super.onDestroy();
    }
}
