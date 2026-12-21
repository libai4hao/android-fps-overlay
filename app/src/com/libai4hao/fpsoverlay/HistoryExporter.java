package com.libai4hao.fpsoverlay;

import java.util.List;
import java.util.Locale;

/**
 * 历史导出（1.8.5 从 HistoryStore 拆出的 Exporter）：明细 CSV、汇总 CSV 与导出文件名。
 * 不 import android.*，普通 JVM 可单测（tests/java）。
 */
final class HistoryExporter {

    private HistoryExporter() { }

    /**
     * 明细导出：只输出有效帧样本（`exit_game` 没有帧率，保留它只会让 Excel 多一行空数据）。
     * lowOnly 时再收窄到低帧段内的秒。
     */
    static String detailCsv(List<HistoryStore.Session> sessions, boolean lowOnly) {
        StringBuilder sb = new StringBuilder(HistoryStore.HEADER).append('\n');
        for (HistoryStore.Session s : sessions) {
            for (HistoryStore.Row r : s.rows) {
                if (!r.sample()) continue;
                if (lowOnly && !s.inSegment(r.sec)) continue;
                // 老文件（v1/v2/v3）的行比 v4 表头短：导出时补空列到 12 列，避免同名文件里混宽度
                sb.append(padV4(r.raw)).append('\n');
            }
        }
        return sb.toString();
    }

    /** 把任意旧格式行补齐到 v4 的 12 列（只在末尾补逗号，不动已有列） */
    static String padV4(String raw) {
        int fields = raw.split(",", -1).length;
        StringBuilder b = new StringBuilder(raw);
        while (fields < 12) { b.append(','); fields++; }
        return b.toString();
    }

    /**
     * 首页/详情用的采集异常摘要：没异常返回 "无"；有则只列命中的项。
     * 零帧 = note=stall 秒数；切屏恢复 = note=resume 次数；采集重启 = session 变化；
     * 设备重启 = mono_ms 倒退；改时 = 同 session 内墙上时间与 mono_ms 偏差过大。
     */
    static String anomalyText(HistoryStore.Session s) {
        StringBuilder b = new StringBuilder();
        appendPart(b, s.stallSec > 0, "零帧 " + s.stallSec + "s");
        appendPart(b, s.resumeCount > 0, "切屏恢复 " + s.resumeCount + " 次");
        appendPart(b, s.sessionRestarts > 0, "采集重启 " + s.sessionRestarts + " 次");
        appendPart(b, s.deviceReboots > 0, "设备重启 " + s.deviceReboots + " 次");
        appendPart(b, s.clockAdjusts > 0, "改时 " + s.clockAdjusts + " 次");
        return b.length() == 0 ? "无" : b.toString();
    }

    private static void appendPart(StringBuilder b, boolean on, String part) {
        if (!on) return;
        if (b.length() > 0) b.append(" · ");
        b.append(part);
    }

    /** 低帧区间摘要：最多列 max 段（起点–终点），多出的写「等 N 段」 */
    static String lowRangesText(HistoryStore.Session s, int max) {
        if (s.segments.isEmpty()) return "无";
        StringBuilder b = new StringBuilder();
        int n = Math.min(max, s.segments.size());
        for (int i = 0; i < n; i++) {
            if (i > 0) b.append('、');
            HistoryStore.Segment seg = s.segments.get(i);
            b.append(seg.startText).append('–').append(seg.endText);
        }
        if (s.segments.size() > n) b.append(" 等 ").append(s.segments.size()).append(" 段");
        return b.toString();
    }

    /**
     * 汇总导出：一局一行。
     * frames / game_frames 是样本行数（前台含大厅 / 对局不含局首、局尾大厅）；avg_fps / min_fps 为对局口径，
     * fg_avg_fps / fg_min_fps 为前台口径；off_seconds 是大厅时长（列名沿用兼容，秒，时间跨度，不是样本条数）；
     * max_interval_p95 是局内各秒的最大值，不是重算的分位数。
     */
    static String summaryCsv(List<HistoryStore.Session> sessions) {
        StringBuilder sb = new StringBuilder(HistoryStore.SUMMARY_HEADER).append('\n');
        for (HistoryStore.Session s : sessions) {
            sb.append(s.date).append(',')
                    .append(s.startText).append(',')
                    .append(s.endText).append(',')
                    .append(s.pkg).append(',')
                    .append(s.frames).append(',')
                    .append(s.gameFrames).append(',')
                    .append(fmt1(s.avgFps)).append(',')
                    .append(s.minFps).append(',')
                    .append(fmt1(s.fgAvgFps)).append(',')
                    .append(s.fgMinFps).append(',')
                    .append(s.offSeconds).append(',')
                    .append(s.jank).append(',')
                    .append(s.dropped).append(',')
                    .append(s.segments.size()).append(',')
                    .append(s.lowSeconds()).append(',')
                    .append(s.maxIntervalP95 < 0 ? "" : String.valueOf(s.maxIntervalP95))
                    .append('\n');
        }
        return sb.toString();
    }

    /** 包名短名：com.tencent.tmgp.dfm → dfm（只留字母数字，最多 16 位） */
    static String shortPkg(String pkg) {
        if (pkg == null || pkg.length() == 0) return "unknown";
        int i = pkg.lastIndexOf('.');
        String tail = i >= 0 ? pkg.substring(i + 1) : pkg;
        StringBuilder b = new StringBuilder();
        for (int k = 0; k < tail.length() && b.length() < 16; k++) {
            char c = tail.charAt(k);
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) b.append(c);
        }
        return b.length() == 0 ? "unknown" : b.toString();
    }

    static String detailName(String date, String pkg, boolean lowOnly) {
        return "fps-" + shortPkg(pkg) + "-" + date + (lowOnly ? "-low" : "") + ".csv";
    }

    /**
     * 汇总导出文件名：与明细导出同一套约定 fps-<游戏>-<日期范围>[-low].csv，
     * 这里再加一层 summary-。1.8.2 前这里只按日期命名，按游戏筛选或只勾了
     * 「只看低帧」导出的文件与全量导出同名，落在同一个下载目录里互相覆盖。
     * pkgTag 由调用方给（过滤为全部时是 "all"，不是 shortPkg("") 的 "unknown"）。
     */
    static String summaryName(String from, String to, String pkgTag, boolean lowOnly) {
        String range = from.equals(to) ? from : from + "-" + to;
        return "fps-summary-" + pkgTag + "-" + range + (lowOnly ? "-low" : "") + ".csv";
    }

    static String sessionName(String date, String pkg, String startText) {
        String t = startText == null ? "" : startText.replace(":", "");
        if (t.length() > 4) t = t.substring(0, 4);
        return "fps-" + shortPkg(pkg) + "-" + date + (t.length() > 0 ? "-" + t : "") + ".csv";
    }

    static String fmt1(double v) {
        return String.format(Locale.US, "%.1f", v);
    }
}