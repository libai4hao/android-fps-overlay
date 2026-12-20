package com.libai4hao.fpsoverlay;

import java.io.File;
import java.util.Locale;

/**
 * 读数解析与目录回退的纯函数：不 import 任何 android.*，可以在普通 JVM 上直接跑单测
 * （见 tests/java）。Service 只负责读文件、调用这里、刷 UI。
 */
final class Reading {

    private Reading() { }

    /** 显示形态：只给帧率数字 */
    static final String MODE_MINIMAL = "minimal";
    /** 显示形态：帧率 + 第二行（帧间隔 / 卡顿 / 温度） */
    static final String MODE_STANDARD = "standard";
    /** 显示形态：标准 + 最近 40 拍折线 */
    static final String MODE_CHART = "chart";

    /**
     * 读线程轮询间隔（1.8.2 性能项）：有读数（fps >= 0）时 500ms 一读，保持现有实时性；
     * 空闲（"--" / 读数过期 / 两份都不可用）时退避到 2000ms——采集脚本自己这一支也是 2 秒
     * 一拍，500ms 轮询只是每秒多 8 次 FUSE stat/open。纯函数方便单测（tests/java）。
     */
    static final long READ_ACTIVE_MS = 500;
    static final long READ_IDLE_MS = 2000;

    static long readIntervalMs(int fps) {
        return fps >= 0 ? READ_ACTIVE_MS : READ_IDLE_MS;
    }

    /**
     * mode.txt 的规范化。认不出来的值（空文件、手写错、老版本遗留）一律按极简：
     * 1.6.x 的 `compact` 与现在的 `standard` 是同一档，必须映射到同一个值，
     * 否则 Sample.sameAs 会因为写法不同反复判"变了"，每拍重切一次可见性。
     */
    static String displayMode(String raw) {
        if (raw == null) return MODE_MINIMAL;
        String m = raw.trim().toLowerCase(Locale.US);
        if (MODE_CHART.equals(m)) return MODE_CHART;
        if (MODE_STANDARD.equals(m) || "compact".equals(m)) return MODE_STANDARD;
        return MODE_MINIMAL;
    }

    /**
     * 帧率数字的颜色：按 fps / hz 的"满帧比例"分三档（≥0.90 绿 / ≥0.70 黄 / 其余红），
     * 与图表档折线（FrameSparklineView）同一套阈值——同一块浮层上不该出现
     * "数字是红的、下面折线是绿的"。1.8.2 前这里是绝对阈值 110/80：60Hz 或锁 60 帧的
     * 游戏满帧也只能显示黄或红，120Hz 屏上的 90fps 反倒被判成黄。
     * hz 无效（<=0，老脚本的 "-- 0" 或读不到刷新率）时退回原来的绝对阈值，保持可读。
     */
    static String fpsColor(int fps, int hz) {
        if (hz > 0) {
            float ratio = fps / (float) hz;
            if (ratio >= 0.90f) return "#8CFFA8";
            if (ratio >= 0.70f) return "#FFD166";
            return "#FF8A80";
        }
        if (fps >= 110) return "#8CFFA8";
        if (fps >= 80) return "#FFD166";
        return "#FF8A80";
    }

    /**
     * 从 overlay.state 的一行里取 beat（epoch 秒）；找不到或不是整数返回 -1。
     * 字段实际写法是**单行空格分隔**（"beat=1797760696 attached=1 retry=0 stopping=0 pos=top_left"），
     * 但仍按"beat= 后面紧跟的数字"去取，兼容分行写法的老文件。
     * 1.8.2 真机验证发现：SettingsActivity.overlayBeat 原来对整行 startsWith("beat=") 后
     * 直接 Long.parseLong(line.substring(5))，遇到单行格式把后面一串 " attached=1…" 一起
     * parse，NumberFormatException 被吞 → 设置页「浮层服务」永远显示"未运行"、点一下才会拉起。
     */
    static long overlayBeat(String line) {
        if (line == null) return -1;
        int i = line.indexOf("beat=");
        if (i < 0) return -1;
        if (i > 0 && !Character.isWhitespace(line.charAt(i - 1))) return -1;
        int j = i + 5;
        while (j < line.length() && line.charAt(j) >= '0' && line.charAt(j) <= '9') j++;
        if (j == i + 5) return -1;
        try {
            return Long.parseLong(line.substring(i + 5, j));
        } catch (NumberFormatException e) {
            return -1;
        }
    }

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
     * 第 6 列：温度来源（BAT / SOC / CPU）。老脚本只有五列，缺列时返回 null——那时采集侧
     * 只认电池节点，第 5 列必然是电池温度，所以 null 按 BAT 显示。认不出来的写法同样按 null。
     */
    static String tempSource(String[] p) {
        if (p.length < 6) return null;
        String s = p[5] == null ? "" : p[5].trim();
        if ("SOC".equalsIgnoreCase(s)) return "SOC";
        if ("CPU".equalsIgnoreCase(s)) return "CPU";
        if ("BAT".equalsIgnoreCase(s)) return "BAT";
        return null;
    }

    /**
     * 第 5 列：温度（℃）。采集侧已经滤过一遍（1–120℃），这里再判一次，
     * 因为老脚本没有这一列、手工改过的文件也可能塞进 0 / -273。
     */
    static String tempC(String[] p) {
        if (p.length < 5) return null;
        String s = p[4];
        if (s == null || s.length() == 0 || "-".equals(s)) return null;
        try {
            // 脚本侧 printf "%d" 给的是整数，但别的采集端（改过的 fpsd.sh、手工写入的
            // /data/local/tmp/fps.txt）可能写成 "27.5"。这里按浮点收下再向下取整，
            // 与脚本的截断口径一致，不因为一个小数点就把整行温度显示成没有。
            float f = Float.parseFloat(s.trim());
            if (Float.isNaN(f) || Float.isInfinite(f)) return null;
            int v = (int) Math.floor(f);
            if (v < 1 || v > 120) return null;
            return String.valueOf(v);
        } catch (Throwable t) {
            return null;
        }
    }
}
