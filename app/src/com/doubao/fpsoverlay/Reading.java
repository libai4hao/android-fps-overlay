package com.doubao.fpsoverlay;

import java.io.File;
import java.util.Locale;

/**
 * 读数解析与目录回退的纯函数：不 import 任何 android.*，可以在普通 JVM 上直接跑单测
 * （见 tests/java）。Service 只负责读文件、调用这里、刷 UI。
 */
final class Reading {

    private Reading() { }

    /**
     * 共享文件目录：external files 拿不到时退回同路径的绝对路径。
     * 个别 ROM 上 getExternalFilesDir() 会返回 null，App 与服务必须落到同一个目录，
     * 否则用户点了位置/关闭、服务却读到另一份旧文件。
     */
    static File dirOr(File external, File fallback) {
        return external != null ? external : fallback;
    }

    /**
     * 读数第三列是帧间隔 P95（ms），由 frame_pct.awk 用 10 秒窗口差分算出；
     * 窗口不足、换层、计数器重置时是 "-"，此时不显示帧时间行——用 1000/fps 冒充真实帧时间
     * 会把"平均帧率"当成"帧间隔分布"，卡顿被抹平。
     */
    static String frameTime(String[] p) {
        if (p.length < 3) return null;
        String s = p[2];
        if (s == null || s.length() == 0 || "-".equals(s)) return null;
        try {
            float v = Float.parseFloat(s);
            if (v <= 0 || v > 1000) return null;
            return String.format(Locale.US, "%.1f", v);
        } catch (Throwable t) {
            return null;
        }
    }

    /**
     * 第 4 列：这一秒的卡顿帧占比（%），由 fpsd.sh 用 jankyFrames 增量 / 总帧增量算出。
     * "-"、缺列、越界都返回 null（浮层不显示这一项）；0.0 是有效值——那是"这一秒确实没卡"，
     * 和"取不到数据"必须分开，否则浮层会把"不知道"显示成"很流畅"。
     */
    static String jankPercent(String[] p) {
        if (p.length < 4) return null;
        String s = p[3];
        if (s == null || s.length() == 0 || "-".equals(s)) return null;
        try {
            float v = Float.parseFloat(s);
            if (v < 0 || v > 100) return null;
            return String.format(Locale.US, "%.1f", v);
        } catch (Throwable t) {
            return null;
        }
    }

    /**
     * 第 5 列：电池温度（℃）。采集侧已经滤过一遍（1–120℃），这里再判一次，
     * 因为老脚本没有这一列、手工改过的文件也可能塞进 0 / -273。
     */
    static String tempC(String[] p) {
        if (p.length < 5) return null;
        String s = p[4];
        if (s == null || s.length() == 0 || "-".equals(s)) return null;
        try {
            int v = Integer.parseInt(s.trim());
            if (v < 1 || v > 120) return null;
            return String.valueOf(v);
        } catch (Throwable t) {
            return null;
        }
    }
}
