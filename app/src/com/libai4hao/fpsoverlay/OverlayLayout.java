package com.libai4hao.fpsoverlay;

/**
 * 浮层窗口几何（位置 + 紧凑/展开）的纯状态：不 import android.*，可以在普通 JVM 上单测。
 *
 * 1.8.4 外审复核：旧实现把位置（applyPos）和尺寸（setCompactWindow）各走一条
 * updateViewLayout；位置更新失败时 curPos 已经改成新值，后续同位置样本被相等判断挡掉，
 * 窗口就永远停在旧位置。现在两类几何合成一个 desired 状态统一同步：
 *   期望几何变化 → due(now) 为真 → OverlayService.syncWindowLayout() 调 updateViewLayout
 *   成功 markSynced()；失败 markFailed(now) 保留期望几何并按 500ms→4s 退避，由健康 tick 重试直到生效。
 * Android 侧只负责把 Geometry 填进 LayoutParams 与 View 外观并调 WindowManager。
 */
final class OverlayLayout {

    /** 失败重试退避：首次 500ms，每次翻倍，封顶 4000ms（由主线程 1s 健康 tick 触发重试） */
    static final long RETRY_BASE_MS = 500;
    static final long RETRY_MAX_MS = 4000;

    /** 位置对应的 gravity 符号：Android 侧映射到 android.view.Gravity，单测不依赖 android.jar */
    static final int GRAVITY_TOP_LEFT = 0;
    static final int GRAVITY_TOP_RIGHT = 1;
    static final int GRAVITY_BOTTOM_LEFT = 2;
    static final int GRAVITY_BOTTOM_RIGHT = 3;
    static final int GRAVITY_TOP_CENTER = 4;
    static final int GRAVITY_MID_RIGHT = 5;

    /** 一次同步要落到窗口上的不可变几何快照：位置（gravity + dp 偏移）+ 紧凑开关 */
    static final class Geometry {
        final String pos;
        final int gravity;
        final int xDp;
        final int yDp;
        final boolean compact;

        Geometry(String pos, int gravity, int xDp, int yDp, boolean compact) {
            this.pos = pos;
            this.gravity = gravity;
            this.xDp = xDp;
            this.yDp = yDp;
            this.compact = compact;
        }

        boolean sameAs(Geometry o) {
            return o != null && gravity == o.gravity && xDp == o.xDp && yDp == o.yDp
                    && compact == o.compact && pos.equals(o.pos);
        }
    }

    /** 位置名 → gravity / dp 偏移：与旧 OverlayService.applyPos 的取值逐项一致 */
    static Geometry geometry(String pos, boolean compact) {
        if ("top_right".equals(pos)) return new Geometry("top_right", GRAVITY_TOP_RIGHT, 6, 3, compact);
        if ("bottom_left".equals(pos)) return new Geometry("bottom_left", GRAVITY_BOTTOM_LEFT, 6, 16, compact);
        if ("bottom_right".equals(pos)) return new Geometry("bottom_right", GRAVITY_BOTTOM_RIGHT, 6, 16, compact);
        if ("top_center".equals(pos)) return new Geometry("top_center", GRAVITY_TOP_CENTER, 0, 3, compact);
        if ("mid_right".equals(pos)) return new Geometry("mid_right", GRAVITY_MID_RIGHT, 6, 0, compact);
        return new Geometry("top_left", GRAVITY_TOP_LEFT, 6, 3, compact);
    }

    private Geometry desired;
    private boolean synced;
    private int failures;
    private long nextRetryAt;

    OverlayLayout(String pos, boolean compact) {
        desired = geometry(pos, compact);
    }

    Geometry desired() {
        return desired;
    }

    /** 期望位置；与当前一致时不触发新的同步（省掉同位置样本反复 updateViewLayout） */
    void wantPos(String pos) {
        set(geometry(pos, desired.compact));
    }

    /** 紧凑（无读数 1×1 占位）或展开（气泡）；与当前一致时不触发新的同步 */
    void wantCompact(boolean compact) {
        set(geometry(desired.pos, compact));
    }

    private void set(Geometry g) {
        if (g.sameAs(desired)) return;
        desired = g;
        synced = false;
        failures = 0;
        nextRetryAt = 0;   // 新的期望几何立即尝试，不等上一次失败的退避
    }

    /** 当前这一拍是否应该调 updateViewLayout（未同步成功，且已到重试时刻） */
    boolean due(long nowMonoMs) {
        return !synced && nowMonoMs >= nextRetryAt;
    }

    boolean synced() {
        return synced;
    }

    /** addView / updateViewLayout 成功：窗口已与期望几何一致 */
    void markSynced() {
        synced = true;
        failures = 0;
        nextRetryAt = 0;
    }

    /** updateViewLayout 失败：保留期望几何，排下一次退避重试（500ms 起翻倍，封顶 4s） */
    void markFailed(long nowMonoMs) {
        synced = false;
        long delay = RETRY_BASE_MS;
        for (int i = 0; i < failures && delay < RETRY_MAX_MS; i++) {
            delay = delay * 2 >= RETRY_MAX_MS ? RETRY_MAX_MS : delay * 2;
        }
        if (failures < 10) failures++;
        nextRetryAt = nowMonoMs + delay;
    }
}