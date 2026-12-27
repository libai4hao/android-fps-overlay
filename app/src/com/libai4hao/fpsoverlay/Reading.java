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
    /** 显示形态：帧率 + 刷新率 + 第二行（帧P95 / 卡顿 / 温度） */
    static final String MODE_STANDARD = "standard";
    /** 显示形态：标准 + 最近 40 拍折线 */
    static final String MODE_CHART = "chart";

    /** 读数首列协议（docs/contracts/runtime-protocol.md）：1=有效数字，0=明确空闲 "--"，-1=非法行 */
    static final int TOKEN_ACTIVE = 1;
    static final int TOKEN_IDLE = 0;
    static final int TOKEN_INVALID = -1;

    /** 满帧比例阈值：帧率数字（fpsColor）与折线（FrameSparklineView）共用同一套，
     *  ≥0.90 绿 / ≥0.70 黄 / 其余红。抽出来免得两处各写一份、改一处漏一处。 */
    static final float FULL_FRAME_GOOD = 0.90f;
    static final float FULL_FRAME_WARN = 0.70f;

    /**
     * 解析 fps.txt 首行的第一个空白分隔字段。App 与 fpsd_guard.sh 的 reading_active()
     * 必须按同一套规则判定，跨端契约用例在 tests/contracts/reading_selection.tsv：
     *   - 恰好 "--"：游戏不在前台（空闲，终止回退，不再看另一份）
     *   - 纯十进制数字（可带小数）：有效读数
     *   - 其它（空行、--foo、abc、NaN、负数…）：非法行，跳过并试下一份
     * 1.8.5 外审治理：旧实现 guard 用 `--*` 前缀且把任意非空首行都当有效，
     * 与 Java 的 Float.parseFloat 语义在边界行上不一致。
     */
    static int readingTokenState(String line) {
        String tok = firstToken(line);
        if (tok == null) return TOKEN_INVALID;
        if ("--".equals(tok)) return TOKEN_IDLE;
        return parseFpsToken(tok) >= 0 ? TOKEN_ACTIVE : TOKEN_INVALID;
    }

    /** 取首行第一个字段；null/空白返回 null */
    static String firstToken(String line) {
        if (line == null) return null;
        String s = line.trim();
        if (s.length() == 0) return null;
        int i = 0;
        while (i < s.length() && !Character.isWhitespace(s.charAt(i))) i++;
        return s.substring(0, i);
    }

    /** 严格十进制非负数字（整数或小数），成功返回截断后的 int，否则 -1 */
    static int parseFpsToken(String tok) {
        if (tok == null || tok.length() == 0) return -1;
        // 与 guard case 模式一致：不接受 ".5" / "5." / "1.2.3" / 负数等写法
        if (tok.charAt(0) == '.' || tok.charAt(tok.length() - 1) == '.') return -1;
        boolean dot = false;
        boolean digit = false;
        for (int i = 0; i < tok.length(); i++) {
            char c = tok.charAt(i);
            if (c >= '0' && c <= '9') {
                digit = true;
            } else if (c == '.' && !dot) {
                dot = true;
            } else {
                return -1;
            }
        }
        if (!digit) return -1;
        try {
            float v = Float.parseFloat(tok);
            if (Float.isNaN(v) || Float.isInfinite(v) || v < 0) return -1;
            return (int) v;
        } catch (Throwable t) {
            return -1;
        }
    }

    /**
     * 读线程轮询间隔：有读数（fps >= 0）时 1000ms 一读，与采集脚本 1 秒一拍对齐（1.8.7 性能项：
     * 原来 500ms 一拍，每拍要读 pos/mode/两份候选 mtime/fps，2 倍于数据实际更新频率；
     * 新读数到达时读线程会主动唤醒主线程即时刷新，不再靠更密的轮询改善延迟）；
     * 空闲（"--" / 读数过期 / 两份都不可用）时退避到 2000ms——采集脚本自己这一支也是 2 秒
     * 一拍。纯函数方便单测（tests/java）。
     */
    static final long READ_ACTIVE_MS = 1000;
    static final long READ_IDLE_MS = 2000;

    /** 对齐读取提前量（ms）：下一份读数写出后约 150ms 再读，留出写入与文件系统可见性的余量。 */
    static final long READ_ALIGN_LEAD_MS = 150;

    /**
     * 1.8.21 活跃时把下一次读取对齐到"下一份读数写出后约 150ms"。age 是本次读到的文件年龄，
     * 采集端 1 秒一拍写出，下一次写出在 (1000 - age % 1000) ms 后，所以睡到那之后 READ_ALIGN_LEAD_MS：
     * 1150 - (age % 1000)，取值范围 [151, 1150]，平均仍是 1 秒一读、次数不比固定 1000ms 多。
     * 固定睡 1000ms 时读写两边相位互相漂移，显示延迟在 0–1 秒间摆动，脚本周期略大于 1000ms 时
     * 还会连续两次读到同一份文件（整拍漏读）。2 秒档同样适用：两次读出相位锁到各自写出后 150ms
     * （每份文件读两次，与原来一致）。空闲（fps < 0）退避 2000ms 不变；age < 0（时钟回拨 /
     * mtime 在未来）不参与对齐，退回固定间隔。
     */
    static long alignedIntervalMs(int fps, long age) {
        long base = readIntervalMs(fps);
        if (fps < 0 || age < 0) return base;
        return READ_ACTIVE_MS + READ_ALIGN_LEAD_MS - (age % READ_ACTIVE_MS);
    }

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
     * 浮层主行文字（1.8.8）：极简档保持只有帧率数字；标准/图表档在帧率后标当拍刷新率
     * （如 "118 120Hz"），不用翻日志就能区分满帧与屏幕档位。hz 无效（<=0）时只显示数字，
     * 不拼出 "0Hz"。
     */
    static String mainText(int fps, int hz, String mode) {
        boolean withHz = (MODE_STANDARD.equals(mode) || MODE_CHART.equals(mode)) && hz > 0;
        return withHz ? fps + " " + hz + "Hz" : String.valueOf(fps);
    }

    /**
     * 浮层第二行（1.8.8 起把"帧"前缀改成"帧P95 "）：能算出哪项显示哪项，用 " · " 连接。
     * "帧P95" 明确是帧间隔 P95 而不是网络延时；"卡" 是这一秒卡顿帧占比；温度非电池来源时
     * 带 SoC / CPU 前缀。纯函数，Service 只负责 setText，文案可直接在 JVM 单测里断言。
     */
    static String metaText(String ft, String jank, String temp, String tempSrc) {
        StringBuilder meta = new StringBuilder();
        if (ft != null) meta.append("帧P95 ").append(ft).append("ms");
        if (jank != null) {
            if (meta.length() > 0) meta.append(" · ");
            meta.append('卡').append(jank).append('%');
        }
        if (temp != null) {
            if (meta.length() > 0) meta.append(" · ");
            if ("SOC".equals(tempSrc)) meta.append("SoC");
            else if ("CPU".equals(tempSrc)) meta.append("CPU");
            else meta.append("电池");
            meta.append(temp).append('℃');
        }
        return meta.toString();
    }

    /**
     * 浮层两行文字的最小宽度（dp，不含 box 左右 padding）——1.8.11 性能项。
     * 窗口仍是 WRAP_CONTENT，但 TextView 短于上界时测量宽度不再逐字变化
     * （"120"↔"60"、"卡0.0%"↔"卡10.0%"、"帧P95 8.0ms"↔"帧P95 16.7ms"），
     * 窗口 surface 尺寸与 relayout 随之稳定。上界按最长常见文案估：
     *   - 主行：极简档只显示 3 位数字（如 "120"）；标准/图表档显示 "120 120Hz"。
     *   - 第二行：标准/图表档 140dp，与折线固定 140dp 一致，覆盖
     *     "帧P95 120.0ms · 卡9.9% · 电池39℃"；更长（卡顿/温度出现 3 位数）时仍会撑宽，作为兜底。
     * 极简档不显示第二行，返回 0（不占位）。
     */
    static final int FPS_MIN_WIDTH_MINIMAL_DP = 24;
    static final int FPS_MIN_WIDTH_WITH_HZ_DP = 64;
    static final int META_MIN_WIDTH_DP = 140;

    static int fpsMinWidthDp(String mode) {
        return MODE_MINIMAL.equals(displayMode(mode)) ? FPS_MIN_WIDTH_MINIMAL_DP : FPS_MIN_WIDTH_WITH_HZ_DP;
    }

    static int metaMinWidthDp(String mode) {
        String m = displayMode(mode);
        return (MODE_STANDARD.equals(m) || MODE_CHART.equals(m)) ? META_MIN_WIDTH_DP : 0;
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
            if (ratio >= FULL_FRAME_GOOD) return "#8CFFA8";
            if (ratio >= FULL_FRAME_WARN) return "#FFD166";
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
     * 读数第三列是帧间隔 P95（ms），由 timestats_select.awk（1.8.16 起含直方图统计）用 10 秒窗口差分算出；
     * 窗口不足、换层、计数器重置时是 "-"，此时不显示帧时间行——用 1000/fps 冒充真实帧时间
     * 会把"平均帧率"当成"帧间隔分布"，卡顿被抹平。
     */
    static String frameTime(String[] p) {
        if (p.length < 3) return null;
        String s = p[2];
        if (s == null || s.length() == 0 || "-".equals(s)) return null;
        try {
            float v = Float.parseFloat(s);
            if (Float.isNaN(v) || Float.isInfinite(v) || v <= 0 || v > 1000) return null;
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
            if (Float.isNaN(v) || Float.isInfinite(v) || v < 0 || v > 100) return null;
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
