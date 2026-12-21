package com.libai4hao.fpsoverlay;

import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.List;
import java.util.Locale;

/**
 * 历史 CSV 解析与规范化（1.8.5 从 HistoryStore 拆出的 Parser）：
 * 表头映射、行解析、单文件内回拨顺延、跨文件有效秒合并、完全重复行去重。
 * 不 import android.*，普通 JVM 可单测（tests/java）。
 */
final class HistoryParser {

    private HistoryParser() { }

    /** 表头 → 列下标；没有表头的老文件按 v1 五列 */
    private static final class Cols {
        int time = 0, fps = 1, hz = 2, note = 4, dropped = -1, jank = -1, ip95 = -1, pkg = -1;
        int monoMs = -1, session = -1;

        static Cols of(String header) {
            Cols c = new Cols();
            String[] p = header.split(",", -1);
            for (int i = 0; i < p.length; i++) {
                String k = p[i].trim();
                if ("time".equals(k)) c.time = i;
                else if ("fps".equals(k)) c.fps = i;
                else if ("hz".equals(k)) c.hz = i;
                else if ("note".equals(k)) c.note = i;
                else if ("dropped".equals(k)) c.dropped = i;
                else if ("jank".equals(k)) c.jank = i;
                else if ("interval_p95".equals(k)) c.ip95 = i;
                else if ("pkg".equals(k)) c.pkg = i;
                else if ("mono_ms".equals(k)) c.monoMs = i;
                else if ("session".equals(k)) c.session = i;
            }
            return c;
        }
    }

    /**
     * 解析单个文本流（一行一个源文件，比如单测或单个 CSV）。文件内按写入行序处理：
     * 大幅回拨的行顺延到上一有效秒 +1，不再按 tod 全局排序。
     */
    static List<HistoryStore.Row> parse(List<String> lines) {
        return parseDay(Collections.singletonList(lines));
    }

    /**
     * 解析同一天的多个文件（`-2.csv` / `-v1.csv` / `-import.csv` 等）。
     *
     * 1.8.2 修正（M5）：每个文件各自解析、保留文件内行序。采集进程是顺序追加的，
     * 系统时钟大幅回拨（>10 秒）时行序仍然是真的，只是 tod 倒退了；旧实现先按 tod 全局排序，
     * 回拨后的行会被插到更早的那一局中间、把两局揉碎。现在文件内遇到 tod 倒退就按
     * `prev + 1` 顺延（和采集脚本 next_stamp 处理小幅回拨同一思路），显示时间也改用顺延后的值。
     * 多个文件之间用「有效秒」稳定合并（同秒保持读取先后），再做完全重复行去重——
     * 这样 `-2.csv` 的轮转续写、`-v1.csv` 的老表头留档和 `-import.csv` 的迁移导入都不依赖文件名字典序，
     * 也不按文件硬拆对局。
     */
    static List<HistoryStore.Row> parseDay(List<List<String>> files) {
        List<HistoryStore.Row> rows = new ArrayList<HistoryStore.Row>();
        if (files == null) return rows;
        for (List<String> lines : files) {
            rows.addAll(parseOneFile(lines));
        }
        // 稳定排序：同 sec 的不同文件行保持原读取顺序；每个文件内部已经单调，排序不会打乱行序
        Collections.sort(rows, new Comparator<HistoryStore.Row>() {
            @Override public int compare(HistoryStore.Row a, HistoryStore.Row b) { return a.sec - b.sec; }
        });
        dedupe(rows);
        normalize(rows);
        return rows;
    }

    private static List<HistoryStore.Row> parseOneFile(List<String> lines) {
        List<HistoryStore.Row> rows = new ArrayList<HistoryStore.Row>();
        Cols cols = new Cols();
        if (lines != null) {
            for (String line : lines) {
                if (line == null) continue;
                String s = line.trim();
                if (s.length() == 0) continue;
                if (s.startsWith("time,")) { cols = Cols.of(s); continue; }
                HistoryStore.Row r = row(s, cols);
                if (r != null) rows.add(r);
            }
        }
        // 行序就是采集写入顺序：时钟大幅回拨时后续行的 tod 更小，但在时间上仍然在后。
        // 不能回退，否则会和上一局交错；按上一有效秒 +1 顺延，显示时间同步改成顺延后的 HH:MM:SS。
        int prev = -1;
        for (HistoryStore.Row r : rows) {
            if (prev >= 0 && r.tod < prev) {
                r.sec = prev + 1;
                r.time = fmtHms(r.sec);
            } else {
                r.sec = r.tod;
            }
            prev = r.sec;
        }
        return rows;
    }

    private static String fmtHms(int sec) {
        int s = ((sec % 86400) + 86400) % 86400;
        return String.format(Locale.US, "%02d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60);
    }

    private static HistoryStore.Row row(String s, Cols c) {
        String[] p = s.split(",", -1);
        int need = Math.max(c.time, Math.max(c.fps, Math.max(c.hz, c.note)));
        if (p.length <= need) return null;
        String time = field(p, c.time);
        int tod = secOfDay(time);
        if (tod < 0) return null;
        int fps = intOf(field(p, c.fps), -1);
        int hz = Math.max(0, intOf(field(p, c.hz), 0));
        String note = field(p, c.note);
        if (fps < 0 && !isBoundary(note)) return null;
        return new HistoryStore.Row(s, time, tod, fps, hz, note,
                intOf(field(p, c.dropped), -1), intOf(field(p, c.jank), -1),
                intOf(field(p, c.ip95), -1), field(p, c.pkg),
                longOf(field(p, c.monoMs), -1L), field(p, c.session));
    }

    private static void dedupe(List<HistoryStore.Row> rows) {
        int w = 0;
        for (int i = 0; i < rows.size(); i++) {
            if (w > 0 && rows.get(i).raw.equals(rows.get(w - 1).raw)) continue;
            rows.set(w++, rows.get(i));
        }
        while (rows.size() > w) rows.remove(rows.size() - 1);
    }

    /**
     * 跨文件合并后的最后一道保险：按有效秒保证单调不减（单个文件内部已在 parseOneFile 顺延过）。
     * 同秒多行不制造断档；一局不跨日：文件按天命名、按日期分组解析，午夜那一局在文件边界处切开，
     * 不做"加 24 小时接起来"的折算——跨文件续写（2MB 换号、老表头留档）仍在同一天内，
     * 真正跨天的数据本来就在另一个文件里。
     */
    private static void normalize(List<HistoryStore.Row> rows) {
        int prev = -1;
        for (HistoryStore.Row r : rows) {
            // 不能拿原始 tod 覆盖 parseOneFile 顺延后的有效秒；这里只保底不让有效秒回退
            if (prev >= 0 && r.sec < prev) {
                r.sec = prev + 1;
                r.time = fmtHms(r.sec);
            }
            prev = r.sec;
        }
    }

    /** 没有帧率、但表示"这一局到此为止"的标记行 */
    static boolean isBoundary(String note) {
        return "exit_game".equals(note) || "switch".equals(note);
    }

    static int secOfDay(String time) {
        if (time == null) return -1;
        String[] p = time.split(":");
        if (p.length != 3) return -1;
        int h = intOf(p[0], -1), m = intOf(p[1], -1), s = intOf(p[2], -1);
        if (h < 0 || h > 23 || m < 0 || m > 59 || s < 0 || s > 59) return -1;
        return h * 3600 + m * 60 + s;
    }

    /**
     * 读取 v4 的 mono_ms（单调毫秒，uptime，可能超过 int 范围）。
     * 空、"-"、非数字都返回 def（-1 = 老文件没有这一列）。
     */
    static long longOf(String s, long def) {
        if (s == null) return def;
        String t = s.trim();
        if (t.length() == 0 || "-".equals(t)) return def;
        try {
            return Long.parseLong(t);
        } catch (Throwable e) {
            return def;
        }
    }

    static int intOf(String s, int def) {
        if (s == null) return def;
        String t = s.trim();
        if (t.length() == 0 || "-".equals(t)) return def;
        try {
            return Integer.parseInt(t);
        } catch (Throwable e) {
            return def;
        }
    }

    private static String field(String[] p, int idx) {
        if (idx < 0 || idx >= p.length) return "";
        return p[idx].trim();
    }
}