package com.libai4hao.fpsoverlay;

import java.util.List;

/**
 * CSV 历史的纯函数层：解析、切局、低帧段、导出文本。
 *
 * 不 import 任何 android.*，可以直接在普通 JVM 上跑单测（tests/java），
 * 切局与低帧段的边界都在那里钉住，不依赖模拟器。
 *
 * 口径写死在 docs/data-format.md 的「切局」「低帧口径」「汇总口径」三节：
 * 真低 = 对局段里 fps &lt; 0.75×本局对局段 P90（下限 20，无上限；stall 天然落在里面，
 * 不重复计段）；大厅与结算统一算「大厅」：合并跨度 ≥30 秒的局间大厅在切局时拆走，
 * 紧贴局首/局尾且连续 ≥5 秒（刷新率同时降档）的大厅不算低帧；局中短掉档照常算低帧；
 * 没跑满只做判定、不切段（当前不进 UI 与摘要），连续 ≥3 秒的真低才成段，1–2 秒的算短时抖动只进摘要。
 *
 * 统计分两套口径（1.8.2 外审复核收口）：
 *   对局口径（avgFps / minFps）—— 排除局首/局尾大厅样本，评估实际游戏性能；低帧线、低帧段、告警色都用它；
 *   前台口径（fgAvgFps / fgMinFps）—— 包含整段前台的大厅样本，评估完整游戏会话。
 * 大厅时长 offSeconds 按时间跨度累计（末秒 − 首秒 + 1，缺拍的空秒也计入），不是样本行数。
 */
final class HistoryStore {

    private HistoryStore() { }

    /** 判定线兜底下限：低帧线不会低于它（极低帧率机型/锁 20 帧时仍能分辨抖动） */
    static final int LOW_MIN_FPS = 20;
    /** 低帧线 = 本局对局段基准的这么多倍（1.7.9 起去掉 45 的上限） */
    static final double LOW_RATIO = 0.75;
    /** 本局基准取 P90：代表"这一局跑得起来的时候能到多少"，不会被半局掉帧拉低 */
    static final int BASE_PCT = 90;
    /** 大厅候选段（大厅/结算）：帧率不高于基准的这个比例 */
    static final double OFF_FPS_RATIO = 0.5;
    /** 大厅候选段：刷新率也要降档（120Hz 局里系统把屏幕切回 60Hz 才命中） */
    static final double OFF_HZ_RATIO = 0.75;
    /** 连续这么多秒的"降档 + 低帧"才是大厅；紧贴局首/局尾才标 off，局中短掉档照常算低帧 */
    static final int OFF_MIN_SEC = 5;
    /** 相邻两条有效样本差超过它就断档切局 */
    static final int GAP_SEC = 30;
    /**
     * 局间大厅（大厅 / 结算统一算大厅）：相邻大厅块之间夹着的非大厅空档 ≤ 这个秒数时并入同一段，
     * 合并后的大厅段跨度 ≥ 这个秒数就切成两局（2026-12-21 真机：局间大厅 169–405 秒，
     * 对局内临时掉档只有 5–18 秒）。边界行不归属任何一局，原始 CSV 不删行。
     */
    static final int OFF_SPLIT_SEC = 30;
    /** 连续这么多秒的真低才算一个低帧段 */
    static final int SEG_MIN_SEC = 3;

    static final String HEADER =
            "time,fps,hz,sf_avg,note,dropped,jank,interval_p95,latency_p95,pkg,mono_ms,session";
    static final String SUMMARY_HEADER =
            "date,start,end,pkg,frames,game_frames,avg_fps,min_fps,fg_avg_fps,fg_min_fps,off_seconds,"
                    + "jank,dropped,low_segments,low_seconds,max_interval_p95";

    /** 一行样本；`exit_game` / `switch` 这类没有帧率的行 sample() 为 false */
    static final class Row {
        final String raw;
        /** 显示用 HH:MM:SS；大幅回拨被顺延后改成顺延后的时刻，避免出现「17:00–16:50」这种倒挂 */
        String time;
        final int tod;              // 当天内的秒（0..86399），原始墙上时钟
        final int fps;              // -1 = 这一行没有帧率
        final int hz;
        final String note;
        final int dropped;          // -1 = 没有数据（老 ROM 空列）
        final int jank;
        final int intervalP95;      // -1 = 没有数据
        final String pkg;           // 空串 = 老文件没有 pkg 列
        /** v4：采集时的单调毫秒（/proc/uptime），-1 = 老文件没有这一列 */
        final long monoMs;
        /** v4：采集进程会话标识（启动时生成，进程存活期间不变），空串 = 老文件没有这一列 */
        final String session;

        /** 有效秒：同一天内单调不减；文件内大幅回拨按行序顺延，不做跨午夜 +24h 折算 */
        int sec;

        /**
         * 这一秒是否属于本局的「大厅」：只标紧贴局首 / 局尾的大厅（大厅与结算统一算大厅），
         * 连续 ≥{@link #OFF_MIN_SEC} 秒、帧率不到本局基准的一半、且刷新率同时降档。
         * 大厅秒不算低帧、不算"没跑满"，也不进对局口径的均值 / 最低；仍计入前台口径与局时长。
         * 局中短掉档不标（不算大厅），照常算对局内低帧。
         */
        boolean off;

        Row(String raw, String time, int tod, int fps, int hz, String note,
            int dropped, int jank, int intervalP95, String pkg,
            long monoMs, String session) {
            this.raw = raw;
            this.time = time;
            this.tod = tod;
            this.fps = fps;
            this.hz = hz;
            this.note = note;
            this.dropped = dropped;
            this.jank = jank;
            this.intervalP95 = intervalP95;
            this.pkg = pkg;
            this.monoMs = monoMs;
            this.session = session == null ? "" : session;
            this.sec = tod;
        }

        boolean sample() { return fps >= 0; }
    }

    /** 低帧段：连续 ≥3 秒的真低 */
    static final class Segment {
        final int startSec;
        final int endSec;
        final String startText;
        final String endText;
        final int minFps;
        final int jank;

        Segment(int startSec, int endSec, String startText, String endText, int minFps, int jank) {
            this.startSec = startSec;
            this.endSec = endSec;
            this.startText = startText;
            this.endText = endText;
            this.minFps = minFps;
            this.jank = jank;
        }

        int seconds() { return endSec - startSec + 1; }
    }

    /** 一局（对局）：一次连续的游戏前台时段，内部 ≥{@link #OFF_SPLIT_SEC} 秒的局间大厅段会被拆开 */
    static final class Session {
        final String date;          // yyyyMMdd
        final String pkg;           // 空串 = 未知（老文件没有 pkg 列）
        final int startSec;
        final int endSec;
        final String startText;
        final String endText;
        final int durationSec;      // 局时长（秒）：endSec − startSec + 周期（1 秒档 +1，2 秒档 +2），含缺拍的空秒
        final int frames;           // 前台有效样本行数（含大厅）
        final int gameFrames;       // 对局有效样本行数（不含局首/局尾大厅）
        final double avgFps;        // 对局平均帧率（排除局首/局尾大厅）
        final int minFps;           // 对局最低帧率（排除局首/局尾大厅）
        final double fgAvgFps;      // 前台平均帧率（整段前台，含大厅）
        final int fgMinFps;         // 前台最低帧率（整段前台，含大厅）
        final int lowTh;            // 本局的低帧线（自适应，见 lowThreshold）
        final int jank;             // 段/秒增量合计；没有数据的行不参与
        final int dropped;
        final int maxIntervalP95;   // -1 = 整局没有 P95 数据
        final List<Segment> segments;
        final int shortLowCount;    // 1–2 秒的真低：次数
        final int shortLowSeconds;  // 它们加起来多少秒
        final int offSeconds;       // 大厅时长（秒，局首/局尾大厅+结算，按时间跨度累计、按采样周期加权；不是样本条数）
        /** 采集完整率：局内缺失的秒数（durationSec − 有有效样本的覆盖秒数；2 秒档每行按 2 秒计） */
        final int missingSec;
        /** 采集异常：note=stall 的秒数（前台却连续零帧） */
        final int stallSec;
        /** 采集异常：切屏/挂起后恢复的样本数（note=resume，该拍帧间隔与卡顿不可信） */
        final int resumeCount;
        /** 采集异常：同局内 session 变化（采集进程重启/重新部署脚本）次数 */
        final int sessionRestarts;
        /** 采集异常：mono_ms 倒退超过 1 秒（设备重启，单调时钟归零）次数 */
        final int deviceReboots;
        /** 采集异常：同 session 内墙上时间差与 mono_ms 差偏差超过 5 秒（系统改时）次数 */
        final int clockAdjusts;
        final List<Row> rows;

        Session(String date, String pkg, int startSec, int endSec, String startText, String endText,
                int durationSec, int frames, int gameFrames,
                double avgFps, int minFps, double fgAvgFps, int fgMinFps,
                int lowTh, int jank, int dropped,
                int maxIntervalP95,
                List<Segment> segments, int shortLowCount, int shortLowSeconds, int offSeconds,
                int missingSec, int stallSec, int resumeCount,
                int sessionRestarts, int deviceReboots, int clockAdjusts,
                List<Row> rows) {
            this.date = date;
            this.pkg = pkg;
            this.startSec = startSec;
            this.endSec = endSec;
            this.startText = startText;
            this.endText = endText;
            this.durationSec = durationSec;
            this.frames = frames;
            this.gameFrames = gameFrames;
            this.avgFps = avgFps;
            this.minFps = minFps;
            this.fgAvgFps = fgAvgFps;
            this.fgMinFps = fgMinFps;
            this.lowTh = lowTh;
            this.jank = jank;
            this.dropped = dropped;
            this.maxIntervalP95 = maxIntervalP95;
            this.segments = segments;
            this.shortLowCount = shortLowCount;
            this.shortLowSeconds = shortLowSeconds;
            this.offSeconds = offSeconds;
            this.missingSec = missingSec;
            this.stallSec = stallSec;
            this.resumeCount = resumeCount;
            this.sessionRestarts = sessionRestarts;
            this.deviceReboots = deviceReboots;
            this.clockAdjusts = clockAdjusts;
            this.rows = rows;
        }

        /** 有有效样本覆盖的秒数（2 秒档每行按周期加权，已夹在 [0, durationSec]）；完整率与历史页共用这一口径 */
        int coveredSec() {
            int covered = durationSec - missingSec;
            if (covered < 0) covered = 0;
            if (covered > durationSec) covered = durationSec;
            return covered;
        }

        /** 完整率百分比（0–100，四舍五入）：有有效样本的秒数 / 局时长 */
        int completenessPct() {
            if (durationSec <= 0) return 0;
            return (int) Math.round(100.0 * coveredSec() / durationSec);
        }

        /** 有没有任何采集异常（缺失秒、零帧、恢复、重启、改时） */
        boolean hasCollectionIssue() {
            return missingSec > 0 || stallSec > 0 || resumeCount > 0
                    || sessionRestarts > 0 || deviceReboots > 0 || clockAdjusts > 0;
        }

        boolean hasLow() { return !segments.isEmpty(); }

        int lowSeconds() {
            int n = 0;
            for (Segment s : segments) n += s.seconds();
            return n;
        }

        boolean inSegment(int sec) {
            for (Segment s : segments) {
                if (sec >= s.startSec && sec <= s.endSec) return true;
            }
            return false;
        }
    }

    // ---------- 兼容入口：调用方（Activity/Service/Tests）继续用 HistoryStore.* ----------
    // 实现拆在 HistoryParser（解析/规范化）、HistoryAnalyzer（切局/低帧）、HistoryExporter（导出）。
    // 1.8.5 外审治理：只拆实现，常量、模型与口径不变；tests/java 全量回归。

    static List<Row> parse(List<String> lines) { return HistoryParser.parse(lines); }

    static List<Row> parseDay(List<List<String>> files) { return HistoryParser.parseDay(files); }

    static boolean isBoundary(String note) { return HistoryParser.isBoundary(note); }

    static List<Session> sessions(String date, List<Row> rows) {
        return HistoryAnalyzer.sessions(date, rows);
    }

    static int lowThreshold(List<Row> rows) { return HistoryAnalyzer.lowThreshold(rows); }

    static boolean isLow(Row r, int lowTh) { return HistoryAnalyzer.isLow(r, lowTh); }

    static boolean isSubTarget(Row r, int lowTh) { return HistoryAnalyzer.isSubTarget(r, lowTh); }

    static String detailCsv(List<Session> sessions, boolean lowOnly) {
        return HistoryExporter.detailCsv(sessions, lowOnly);
    }

    static String summaryCsv(List<Session> sessions) { return HistoryExporter.summaryCsv(sessions); }

    static String shortPkg(String pkg) { return HistoryExporter.shortPkg(pkg); }

    static String anomalyText(Session s) { return HistoryExporter.anomalyText(s); }

    static String lowRangesText(Session s, int max) { return HistoryExporter.lowRangesText(s, max); }

    static String detailName(String date, String pkg, boolean lowOnly) {
        return HistoryExporter.detailName(date, pkg, lowOnly);
    }

    static String summaryName(String from, String to, String pkgTag, boolean lowOnly) {
        return HistoryExporter.summaryName(from, to, pkgTag, lowOnly);
    }

    static String sessionName(String date, String pkg, String startText) {
        return HistoryExporter.sessionName(date, pkg, startText);
    }

    static String fmt1(double v) { return HistoryExporter.fmt1(v); }

    static int secOfDay(String time) { return HistoryParser.secOfDay(time); }

    static int intOf(String s, int def) { return HistoryParser.intOf(s, def); }
}