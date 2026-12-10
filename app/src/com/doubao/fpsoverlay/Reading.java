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
}
