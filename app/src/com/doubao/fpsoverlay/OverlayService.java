package com.doubao.fpsoverlay;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.PixelFormat;
import android.graphics.drawable.GradientDrawable;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileReader;

/**
 * 极简帧率浮层：屏幕上只有一个很小的数字，不拦截触摸、不抢焦点、不遮挡视野。
 * 数据来自 shell 侧 fpsd.sh 写入的 fps.txt，内容 "<fps> <hz>"，游戏不在前台时为 "-- 0"。
 */
public class OverlayService extends Service {

    /** 超过这个时长没更新，视为采集侧断了，显示灰色旧值 */
    private static final long STALE_MS = 6000;

    private WindowManager wm;
    private View root;
    private WindowManager.LayoutParams lp;
    private TextView tvFps;
    private final Handler h = new Handler();
    private String curPos = "";
    private boolean attached = false;
    private int lastFps = 0;

    private final Runnable tick = new Runnable() {
        @Override
        public void run() {
            try {
                if (usePos(read("pos.txt", "top_left"))) return;
                refresh();
            } catch (Throwable ignored) { }
            h.postDelayed(this, 500);
        }
    };

    @Override
    public IBinder onBind(Intent i) { return null; }

    @Override
    public void onCreate() {
        super.onCreate();
        startForeground(1, buildNotification());
        buildOverlay();
        h.post(tick);
    }

    private Notification buildNotification() {
        String ch = "fps";
        if (Build.VERSION.SDK_INT >= 26) {
            NotificationChannel c = new NotificationChannel(ch, "帧率浮层", NotificationManager.IMPORTANCE_MIN);
            c.setShowBadge(false);
            NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
            if (nm != null) nm.createNotificationChannel(c);
        }
        Notification.Builder b = (Build.VERSION.SDK_INT >= 26)
                ? new Notification.Builder(this, ch)
                : new Notification.Builder(this);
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

        int type = Build.VERSION.SDK_INT >= 26
                ? WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
                : WindowManager.LayoutParams.TYPE_PHONE;
        lp = new WindowManager.LayoutParams(
                WindowManager.LayoutParams.WRAP_CONTENT,
                WindowManager.LayoutParams.WRAP_CONTENT,
                type,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                        | WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
                        | WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
                        | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                PixelFormat.TRANSLUCENT);
        lp.alpha = 0.8f;

        root = box;
        curPos = read("pos.txt", "top_left");
        applyPos(curPos, false);
        try {
            wm.addView(root, lp);
            attached = true;
        } catch (Throwable t) {
            // 没有悬浮窗权限时 addView 抛异常，直接结束，避免前台服务空转
            stopSelf();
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
            try { wm.updateViewLayout(root, lp); } catch (Throwable ignored) { }
        }
    }

    /** 返回 true 表示本服务该停了 */
    private boolean usePos(String pos) {
        if (pos == null) pos = "top_left";
        if (pos.equals(curPos)) return false;
        if ("off".equals(pos)) {
            try { if (root != null && wm != null) wm.removeView(root); } catch (Throwable ignored) { }
            attached = false;
            stopSelf();
            return true;
        }
        curPos = pos;
        applyPos(pos, true);
        return false;
    }

    private File dir() {
        File d = getExternalFilesDir(null);
        if (d == null) d = new File("/sdcard/Android/data/com.doubao.fpsoverlay/files");
        return d;
    }

    private String read(String name, String def) {
        File f = new File(dir(), name);
        if (!f.exists()) return def;
        BufferedReader r = null;
        try {
            r = new BufferedReader(new FileReader(f));
            String s = r.readLine();
            if (s != null && s.trim().length() > 0) return s.trim();
        } catch (Throwable ignored) {
        } finally {
            try { if (r != null) r.close(); } catch (Throwable ignored) { }
        }
        return def;
    }

    private void refresh() {
        File f = new File(dir(), "fps.txt");
        String line = null;
        if (f.exists()) {
            BufferedReader r = null;
            try {
                r = new BufferedReader(new FileReader(f));
                line = r.readLine();
            } catch (Throwable ignored) {
            } finally {
                try { if (r != null) r.close(); } catch (Throwable ignored) { }
            }
        }
        if (line == null) { showIdle(); return; }
        String[] p = line.trim().split("\\s+");
        if (p.length < 1 || p[0].equals("--")) { showIdle(); return; }
        int fps;
        try { fps = (int) Float.parseFloat(p[0]); } catch (Throwable t) { showIdle(); return; }

        long now = System.currentTimeMillis();
        if (Math.abs(now - f.lastModified()) > STALE_MS) { showStale(); return; }

        lastFps = fps;
        tvFps.setText(String.valueOf(fps));
        tvFps.setTextColor(Color.parseColor(fps >= 110 ? "#8CFFA8" : (fps >= 80 ? "#FFD166" : "#FF8A80")));
    }

    private void showStale() {
        if (lastFps > 0) {
            tvFps.setText(String.valueOf(lastFps));
            tvFps.setTextColor(Color.parseColor("#8A8A8A"));
            return;
        }
        showIdle();
    }

    private void showIdle() {
        tvFps.setText("--");
        tvFps.setTextColor(Color.parseColor("#9A9A9A"));
    }

    @Override
    public void onDestroy() {
        h.removeCallbacks(tick);
        try { if (root != null && wm != null) wm.removeView(root); } catch (Throwable ignored) { }
        super.onDestroy();
    }
}
