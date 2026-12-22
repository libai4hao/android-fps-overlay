package com.libai4hao.fpsoverlay;

import android.content.Context;
import android.graphics.Color;
import android.graphics.PixelFormat;
import android.graphics.drawable.GradientDrawable;
import android.os.Build;
import android.util.Log;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.widget.LinearLayout;
import android.widget.TextView;

/**
 * 浮层窗口控制器（1.8.5 从 OverlayService 拆出的 WindowController）：
 * 负责 View 构建、LayoutParams、OverlayLayout 几何同步与 addView/updateViewLayout/removeView。
 * 服务只保留生命周期、采样线程、通知与状态文件协调；主线程读写这里。
 */
final class OverlayWindowController {

    private static final String TAG = "FpsOverlay";

    private final Context ctx;
    private final WindowManager wm;
    private final OverlayLayout layout = new OverlayLayout("top_left", true);
    private final LinearLayout box;
    private final GradientDrawable boxBg;
    private final TextView tvFps;
    private final TextView tvMeta;
    private final FrameSparklineView spark;
    private final WindowManager.LayoutParams lp;
    /** 读线程写 overlay.state 时会读，保持 volatile */
    private volatile boolean attached = false;

    OverlayWindowController(Context ctx) {
        this.ctx = ctx;
        this.wm = (WindowManager) ctx.getSystemService(Context.WINDOW_SERVICE);

        box = new LinearLayout(ctx);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setGravity(Gravity.CENTER);
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(0x4D000000);          // 约 30% 黑，压在亮背景上也看得清
        bg.setCornerRadius(dp(4));
        boxBg = bg;
        box.setBackground(bg);
        box.setPadding(dp(5), dp(1), dp(5), dp(2));

        tvFps = new TextView(ctx);
        tvFps.setText("--");
        tvFps.setTextSize(11);
        tvFps.setTextColor(Color.parseColor("#8CFFA8"));
        tvFps.setTypeface(android.graphics.Typeface.DEFAULT_BOLD);
        tvFps.setIncludeFontPadding(false);
        tvFps.setShadowLayer(dp(2), 0, 0, Color.BLACK);
        tvFps.setGravity(Gravity.CENTER);
        box.addView(tvFps);

        tvMeta = new TextView(ctx);
        tvMeta.setTextSize(9);
        tvMeta.setTextColor(Color.parseColor("#C8C8C8"));
        tvMeta.setIncludeFontPadding(false);
        tvMeta.setShadowLayer(dp(2), 0, 0, Color.BLACK);
        tvMeta.setGravity(Gravity.CENTER);
        tvMeta.setVisibility(View.GONE);
        box.addView(tvMeta);

        // 折线默认不挂出来：图表模式由设置页写 mode.txt 打开，读线程读到再切可见性。
        // 宽度固定 140dp：点数固定 40，宽度跟着文字长度走会让折线每秒抖一下。
        spark = new FrameSparklineView(ctx);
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
    }

    private int dp(float v) {
        return (int) TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v,
                ctx.getResources().getDisplayMetrics());
    }

    OverlayLayout layout() { return layout; }
    TextView tvFps() { return tvFps; }
    TextView tvMeta() { return tvMeta; }
    FrameSparklineView spark() { return spark; }
    boolean isAttached() { return attached; }

    void wantPos(String pos) { layout.wantPos(pos); }

    /**
     * 1.8.11：按显示档位给两行文字设固定最小宽度（与折线固定 140dp 同理）。
     * 只在切档时调用；窗口 lp 仍是 WRAP_CONTENT，文字短于上界时不再带动窗口/surface 重排。
     */
    void applyMode(String mode) {
        tvFps.setMinWidth(dp(Reading.fpsMinWidthDp(mode)));
        tvMeta.setMinWidth(dp(Reading.metaMinWidthDp(mode)));
    }

    /**
     * 无读数时把悬浮窗收成 1×1 透明可见窗口，有读数时恢复气泡。
     * 关键不是尺寸而是 {@code View.VISIBLE}：窗口只要可见，前台服务进程就有可见窗口，
     * ROM 不再按"后台无窗口缓存进程"冻结它；1×1 且无背景，肉眼不可见、也不拦截触摸。
     * 与位置共用 syncLayout：同状态不重复调用；上次失败则交给 ensureSynced 按退避重试。
     */
    void setCompact(boolean wantCompact) {
        layout.wantCompact(wantCompact);
        if (layout.due(android.os.SystemClock.elapsedRealtime())) syncLayout();
    }

    /**
     * 位置与紧凑/展开走同一个入口：先把期望几何写进 LayoutParams 与 box 外观，再 updateViewLayout。
     * 失败不丢期望态（layout.desired 保留新值），由 markFailed 排退避重试，tick 每拍 ensureSynced；
     * 未挂载时只更新 lp，等 tryAdd 用最新参数挂载。
     */
    boolean syncLayout() {
        applyGeometry();
        if (!attached || wm == null) return false;
        try {
            wm.updateViewLayout(box, lp);
            layout.markSynced();
            return true;
        } catch (Throwable t) {
            layout.markFailed(android.os.SystemClock.elapsedRealtime());
            OverlayLayout.Geometry g = layout.desired();
            Log.w(TAG, "updateViewLayout 失败（pos=" + g.pos + " compact=" + g.compact + "），稍后重试", t);
            return false;
        }
    }

    /** tick 里每拍调用：上次 updateViewLayout 失败且退避到点就重试，直到生效 */
    void ensureSynced(long now) {
        if (!attached || wm == null) return;
        if (layout.due(now)) syncLayout();
    }

    /** 把期望几何写进 lp 与 box 外观（只改内存参数，不触发 WindowManager 调用） */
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
            box.setBackground(null);
            box.setPadding(0, 0, 0, 0);
        } else {
            lp.width = WindowManager.LayoutParams.WRAP_CONTENT;
            lp.height = WindowManager.LayoutParams.WRAP_CONTENT;
            box.setBackground(boxBg);
            box.setPadding(dp(5), dp(1), dp(5), dp(2));
        }
        box.setVisibility(View.VISIBLE);
    }

    /** addView 必须用最新 lp；失败返回 false，由服务安排重试与日志 */
    boolean tryAdd() {
        if (attached) return true;
        applyGeometry();
        try {
            wm.addView(box, lp);
            attached = true;
            layout.markSynced();
            return true;
        } catch (Throwable t) {
            attached = false;
            Log.w(TAG, "addView 失败", t);
            return false;
        }
    }

    void remove() {
        try {
            if (attached && box != null && wm != null) wm.removeView(box);
        } catch (Throwable t) {
            Log.w(TAG, "removeView 失败", t);
        } finally {
            attached = false;
        }
    }
}