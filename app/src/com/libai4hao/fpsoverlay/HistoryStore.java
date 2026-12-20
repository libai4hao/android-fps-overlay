package com.libai4hao.fpsoverlay;

import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.List;
import java.util.Locale;

/**
 * CSV 历史的纯函数层：解析、切局、低帧段、导出文本。
 *
 * 不 import 任何 android.*，可以直接在普通 JVM 上跑单测（tests/java），
 * 切局与低帧段的边界都在那里钉住，不依赖模拟器。
 *
 * 口径写死在 docs/data-format.md 的「切局」「低帧口径」「汇总口径」三节：
 * 真低 = 对局段里 fps &lt; 0.75×本局对局段 P90（下限 20，无上限；stall 天然落在里面，
 * 不重复计段）；大厅/结算这类"场外"秒（刷新率同时降档、连续 ≥5 秒）不算低帧；
 * 没跑满只做判定、不切段（当前不进 UI 与摘要），连续 ≥3 秒的真低才成段，1–2 秒的算短时抖动只进摘要。
 *
 * 统计分两套口径（1.8.2 外审复核收口）：
 *   对局口径（avgFps / minFps）—— 排除场外样本，评估实际游戏性能；低帧线、低帧段、告警色都用它；
 *   前台口径（fgAvgFps / fgMinFps）—— 包含整段前台的场外样本，评估完整游戏会话。
 * 场外时长 offSeconds 按时间跨度累计（末秒 − 首秒 + 1，缺拍的空秒也计入），不是样本行数。
 */
final class HistoryStore {

    private HistoryStore() { }

    /** 判定线兜底下限：低帧线不会低于它（极低帧率机型/锁 20 帧时仍能分辨抖动） */
    static final int LOW_MIN_FPS = 20;
    /** 低帧线 = 本局对局段基准的这么多倍（1.7.9 起去掉 45 的上限） */
    static final double LOW_RATIO = 0.75;
    /** 本局基准取 P90：代表"这一局跑得起来的时候能到多少"，不会被半局掉帧拉低 */
    static final int BASE_PCT = 90;
    /** 场外段（大厅/结算）：帧率不高于基准的这个比例 */
    static final double OFF_FPS_RATIO = 0.5;
    /** 场外段：刷新率也要降档（120Hz 局里系统把屏幕切回 60Hz 才命中） */
    static final double OFF_HZ_RATIO = 0.75;
    /** 连续这么多秒的"降档 + 低帧"才归为场外；更短的按对局算（对局中切刷新率实测 2–6 秒） */
    static final int OFF_MIN_SEC = 5;
    /** 相邻两条有效样本差超过它就断档切局 */
    static final int GAP_SEC = 30;
    /** 连续这么多秒的真低才算一个低帧段 */
    static final int SEG_MIN_SEC = 3;

    static final String HEADER =
            "time,fps,hz,sf_avg,note,dropped,jank,interval_p95,latency_p95,pkg";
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

        /** 有效秒：同一天内单调不减；文件内大幅回拨按行序顺延，不做跨午夜 +24h 折算 */
        int sec;

        /**
         * 这一秒是否属于"场外"（大厅 / 结算）：连续 ≥{@link #OFF_MIN_SEC} 秒、帧率不到本局基准的
         * 一半、且刷新率同时降档。场外秒不算低帧、不算"没跑满"，也不进对局口径的均值 / 最低；
         * 仍计入前台口径与局时长。
         */
        boolean off;

        Row(String raw, String time, int tod, int fps, int hz, String note,
            int dropped, int jank, int intervalP95, String pkg) {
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

    /** 一局（session）：一次连续的游戏前台时段 */
    static final class Session {
        final String date;          // yyyyMMdd
        final String pkg;           // 空串 = 未知（老文件没有 pkg 列）
        final int startSec;
        final int endSec;
        final String startText;
        final String endText;
        final int durationSec;      // 局时长（秒）：endSec − startSec + 1，含缺拍的空秒
        final int frames;           // 前台有效样本行数（含场外）
        final int gameFrames;       // 对局有效样本行数（不含场外）
        final double avgFps;        // 对局平均帧率（排除场外）
        final int minFps;           // 对局最低帧率（排除场外）
        final double fgAvgFps;      // 前台平均帧率（整段前台，含场外）
        final int fgMinFps;         // 前台最低帧率（整段前台，含场外）
        final int lowTh;            // 本局的低帧线（自适应，见 lowThreshold）
        final int jank;             // 段/秒增量合计；没有数据的行不参与
        final int dropped;
        final int maxIntervalP95;   // -1 = 整局没有 P95 数据
        final List<Segment> segments;
        final int shortLowCount;    // 1–2 秒的真低：次数
        final int shortLowSeconds;  // 它们加起来多少秒
        final int offSeconds;       // 场外时长（秒，按时间跨度累计；不是样本条数）
        final List<Row> rows;

        Session(String date, String pkg, int startSec, int endSec, String startText, String endText,
                int durationSec, int frames, int gameFrames,
                double avgFps, int minFps, double fgAvgFps, int fgMinFps,
                int lowTh, int jank, int dropped,
                int maxIntervalP95,
                List<Segment> segments, int shortLowCount, int shortLowSeconds, int offSeconds,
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
            this.rows = rows;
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

    /** 表头 → 列下标；没有表头的老文件按 v1 五列 */
    private static final class Cols {
        int time = 0, fps = 1, hz = 2, note = 4, dropped = -1, jank = -1, ip95 = -1, pkg = -1;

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
            }
            return c;
        }
    }

    /**
     * 解析单个文本流（一行一个源文件，比如单测或单个 CSV）。文件内按写入行序处理：
     * 大幅回拨的行顺延到上一有效秒 +1，不再按 tod 全局排序。
     */
    static List<Row> parse(List<String> lines) {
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
    static List<Row> parseDay(List<List<String>> files) {
        List<Row> rows = new ArrayList<Row>();
        if (files == null) return rows;
        for (List<String> lines : files) {
            rows.addAll(parseOneFile(lines));
        }
        // 稳定排序：同 sec 的不同文件行保持原读取顺序；每个文件内部已经单调，排序不会打乱行序
        Collections.sort(rows, new Comparator<Row>() {
            @Override public int compare(Row a, Row b) { return a.sec - b.sec; }
        });
        dedupe(rows);
        normalize(rows);
        return rows;
    }

    private static List<Row> parseOneFile(List<String> lines) {
        List<Row> rows = new ArrayList<Row>();
        Cols cols = new Cols();
        if (lines != null) {
            for (String line : lines) {
                if (line == null) continue;
                String s = line.trim();
                if (s.length() == 0) continue;
                if (s.startsWith("time,")) { cols = Cols.of(s); continue; }
                Row r = row(s, cols);
                if (r != null) rows.add(r);
            }
        }
        // 行序就是采集写入顺序：时钟大幅回拨时后续行的 tod 更小，但在时间上仍然在后。
        // 不能回退，否则会和上一局交错；按上一有效秒 +1 顺延，显示时间同步改成顺延后的 HH:MM:SS。
        int prev = -1;
        for (Row r : rows) {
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

    private static Row row(String s, Cols c) {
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
        return new Row(s, time, tod, fps, hz, note,
                intOf(field(p, c.dropped), -1), intOf(field(p, c.jank), -1),
                intOf(field(p, c.ip95), -1), field(p, c.pkg));
    }

    private static void dedupe(List<Row> rows) {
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
    private static void normalize(List<Row> rows) {
        int prev = -1;
        for (Row r : rows) {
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

    /**
     * 切局：`exit_game` / `switch` 收尾；相邻有效样本差 &gt; 30 秒断开；
     * 样本的 pkg 变了也断开（多包名时两款游戏连着玩，中间没有 exit_game）。
     *
     * 为什么 pkg 变化必须切：`build()` 取段里第一个非空 pkg 当整局的包名，采集侧又只把
     * "当前前台是哪个"写进 pkg 列。A 玩着直接切到 B 时，前台探针一直报"在游戏里"，
     * 不写 exit_game 也不写 leave，于是这一段会合成一局、包名记成 A，历史页按游戏筛选
     * 与局详情就都串了（2026-12-12 复核发现）。老文件没有 pkg 列（空串）不参与判断。
     *
     * 只有 exit_game / switch、没有任何有效帧的片段不生成局。
     */
    static List<Session> sessions(String date, List<Row> rows) {
        List<Session> out = new ArrayList<Session>();
        List<Row> cur = new ArrayList<Row>();
        int prevSec = -1;
        String curPkg = "";
        for (Row r : rows) {
            if (!r.sample()) {
                if (isBoundary(r.note) && !cur.isEmpty()) {
                    out.add(build(date, cur));
                    cur = new ArrayList<Row>();
                    prevSec = -1;
                    curPkg = "";
                }
                continue;
            }
            boolean pkgChanged = curPkg.length() > 0 && r.pkg != null && r.pkg.length() > 0
                    && !r.pkg.equals(curPkg);
            boolean gap = !cur.isEmpty() && prevSec >= 0 && r.sec - prevSec > GAP_SEC;
            if (pkgChanged || gap) {
                if (!cur.isEmpty()) out.add(build(date, cur));
                cur = new ArrayList<Row>();
                prevSec = -1;
                curPkg = "";
            }
            cur.add(r);
            if (curPkg.length() == 0 && r.pkg != null && r.pkg.length() > 0) curPkg = r.pkg;
            prevSec = r.sec;
        }
        if (!cur.isEmpty()) out.add(build(date, cur));
        return out;
    }

    private static Session build(String date, List<Row> rows) {
        int sum = 0, min = Integer.MAX_VALUE, jank = 0, dropped = 0, maxIp = -1;
        String pkg = "";
        for (Row r : rows) {
            sum += r.fps;
            if (r.fps < min) min = r.fps;
            if (r.jank >= 0) jank += r.jank;
            if (r.dropped >= 0) dropped += r.dropped;
            if (r.intervalP95 > maxIp) maxIp = r.intervalP95;
            if (pkg.length() == 0 && r.pkg != null && r.pkg.length() > 0) pkg = r.pkg;
        }
        List<Segment> segs = new ArrayList<Segment>();
        int shortCount = 0, shortSecs = 0;
        // 先标场外（大厅/结算），再算低帧线：结算界面那 30 帧不该进基准，也不该被当成低帧
        markOff(rows);
        int lowTh = lowThreshold(rows);
        // 两套统计口径（见类注释）：对局口径排除场外，低帧线 / 低帧段 / 告警色也都按它；
        // 前台口径包含整段前台样本。场外时长按时间跨度累计（缺拍的空秒也算），不是行数。
        int gameN = 0, gameSum = 0, gameMin = Integer.MAX_VALUE;
        int offSecs = 0, offStart = -1, offEnd = -1;
        for (Row r : rows) {
            if (r.off) {
                if (offStart < 0) offStart = r.sec;
                offEnd = r.sec;
            } else {
                if (offStart >= 0) {
                    offSecs += offEnd - offStart + 1;
                    offStart = -1;
                }
                gameN++;
                gameSum += r.fps;
                if (r.fps < gameMin) gameMin = r.fps;
            }
        }
        if (offStart >= 0) offSecs += offEnd - offStart + 1;
        double fgAvg = (double) sum / rows.size();
        // gameN 理论上不会为 0（markOff 的候选线是 P90 的一半，最高那一档样本永远不是场外）；
        // 真出现全被标场外的极端数据时退回前台口径，不给 NaN / 0。
        double avgFps = gameN > 0 ? (double) gameSum / gameN : fgAvg;
        int gameMinFps = gameN > 0 ? gameMin : min;
        int i = 0;
        while (i < rows.size()) {
            if (!isLow(rows.get(i), lowTh)) { i++; continue; }
            int j = i;
            while (j + 1 < rows.size() && isLow(rows.get(j + 1), lowTh)
                    && rows.get(j + 1).sec - rows.get(j).sec <= 2) {   // 缺一拍不算断，与 markOff 一致
                j++;
            }
            Row a = rows.get(i);
            Row z = rows.get(j);
            int seconds = z.sec - a.sec + 1;
            int minFps = Integer.MAX_VALUE, segJank = 0;
            for (int k = i; k <= j; k++) {
                Row r = rows.get(k);
                if (r.fps < minFps) minFps = r.fps;
                if (r.jank >= 0) segJank += r.jank;
            }
            if (seconds >= SEG_MIN_SEC) {
                segs.add(new Segment(a.sec, z.sec, a.time, z.time, minFps, segJank));
            } else {
                shortCount++;
                shortSecs += seconds;
            }
            i = j + 1;
        }
        Row first = rows.get(0);
        Row last = rows.get(rows.size() - 1);
        int durationSec = last.sec - first.sec + 1;
        return new Session(date, pkg, first.sec, last.sec, first.time, last.time,
                durationSec, rows.size(), gameN,
                avgFps, gameMinFps, fgAvg, min,
                lowTh, jank, dropped, maxIp, segs, shortCount,
                shortSecs, offSecs, rows);
    }

    /**
     * 标出"场外"秒（大厅 / 结算）：连续 ≥{@link #OFF_MIN_SEC} 秒、帧率不高于本局 P90 的
     * {@link #OFF_FPS_RATIO}，且这段的刷新率也不高于本局基准刷新率（P90）的 {@link #OFF_HZ_RATIO}。
     *
     * 为什么要先分场外：一局其实是"一段前台时间"，大厅和结算都在里面。结算界面游戏锁 30 帧、
     * 屏幕回到 60Hz，旧口径会把它整段标成低帧；而对局里从 120 掉到 50（刷新率没降）反而不标。
     * 两个信号一起用才分得开：结算必然伴随着系统把刷新率切回去。
     *
     * 阈值故意保守（≥5 秒、帧率≤一半）：对局中系统临时切 60Hz 的那种段实测 2–6 秒，
     * 宁可多报几条低帧，也不要把真实的 30 帧对局段藏起来。刷新率数据缺失（hz=0）的秒不参与。
     */
    private static void markOff(List<Row> rows) {
        int refFps = p90(rows, false);
        int refHz = baseHz(rows);
        if (refFps <= 0 || refHz <= 0) return;
        int i = 0;
        while (i < rows.size()) {
            if (!offCandidate(rows.get(i), refFps, refHz)) { i++; continue; }
            int j = i;
            // 缺一拍不算断：采样约 1.06 秒一拍（1 秒锚点 + 每拍约 60ms 开销），dumpsys 慢的秒会整拍跳过。按"差 ≤1 才算连续"
            // 会把一段 90 秒的结算切成 3–4 秒的碎片，碎片过不了 5 秒门槛、反倒被当成低帧段
            // （2026-12-12 真机数据里就是这么碎的）。
            while (j + 1 < rows.size() && offCandidate(rows.get(j + 1), refFps, refHz)
                    && rows.get(j + 1).sec - rows.get(j).sec <= 2) {
                j++;
            }
            if (rows.get(j).sec - rows.get(i).sec + 1 >= OFF_MIN_SEC) {
                for (int k = i; k <= j; k++) rows.get(k).off = true;
            }
            i = j + 1;
        }
    }

    private static boolean offCandidate(Row r, int refFps, int refHz) {
        return r.sample() && r.hz > 0
                && r.fps <= refFps * OFF_FPS_RATIO
                && r.hz <= refHz * OFF_HZ_RATIO;
    }

    /** 本局基准刷新率：有帧率、有刷新率那些秒的 P90（代表"对局时屏幕跑多快"）；没有时返回 0 */
    private static int baseHz(List<Row> rows) {
        int n = 0;
        for (Row r : rows) if (r.sample() && r.hz > 0) n++;
        if (n == 0) return 0;
        int[] v = new int[n];
        int k = 0;
        for (Row r : rows) if (r.sample() && r.hz > 0) v[k++] = r.hz;
        return p90Of(v, n);
    }

    /**
     * 本局的低帧线：0.75×本局<b>对局段</b>的 P90，只夹下限 {@link #LOW_MIN_FPS}，不再有上限。
     *
     * 1.7.9 去掉 45 的上限：120 帧的局里低帧线落到 89，对局中掉到 50 才算低帧——
     * 以前卡在 45，掉一半反而"不算低"。锁 30 帧的局仍按本局自己的 P90 换算（线落到 22），
     * 不会因为跑得慢就整局告警。场外段（大厅/结算）不参与这条线。
     */
    static int lowThreshold(List<Row> rows) {
        if (p90(rows, true) <= 0) return LOW_MIN_FPS;
        int th = (int) Math.round(p90(rows, true) * LOW_RATIO);
        if (th < LOW_MIN_FPS) th = LOW_MIN_FPS;
        return th;
    }

    /**
     * 有效样本的 P90（最近秩法，样本少时自然落到最大值）；没有样本时返回 0。
     * skipOff=true 时跳过场外秒（低帧线只按对局段定）。
     */
    private static int p90(List<Row> rows, boolean skipOff) {
        int n = 0;
        for (Row r : rows) if (r.sample() && !(skipOff && r.off)) n++;
        if (n == 0) return 0;
        int[] v = new int[n];
        int k = 0;
        for (Row r : rows) if (r.sample() && !(skipOff && r.off)) v[k++] = r.fps;
        return p90Of(v, n);
    }

    /** 最近秩法取 P90：样本少时自然落到最大值 */
    private static int p90Of(int[] v, int n) {
        java.util.Arrays.sort(v);
        int idx = (int) Math.ceil(BASE_PCT / 100.0 * n) - 1;
        if (idx < 0) idx = 0;
        if (idx >= n) idx = n - 1;
        return v[idx];
    }

    /** 真低：对局段里低于本局的低帧线（`stall` 的 0–4 帧天然在这里，不再单独立项） */
    static boolean isLow(Row r, int lowTh) {
        return r.sample() && !r.off && r.fps < lowTh;
    }

    /** 没跑满：< 0.75×hz 但不算真低；不切段、不进 UI 标注与摘要（目前只有单测调用）。场外秒不标（结算跑 30/60 不是"没跑满"） */
    static boolean isSubTarget(Row r, int lowTh) {
        return r.sample() && !r.off && r.hz > 0 && r.fps >= lowTh && r.fps * 4 < r.hz * 3;
    }

    /**
     * 明细导出：只输出有效帧样本（`exit_game` 没有帧率，保留它只会让 Excel 多一行空数据）。
     * lowOnly 时再收窄到低帧段内的秒。
     */
    static String detailCsv(List<Session> sessions, boolean lowOnly) {
        StringBuilder sb = new StringBuilder(HEADER).append('\n');
        for (Session s : sessions) {
            for (Row r : s.rows) {
                if (!r.sample()) continue;
                if (lowOnly && !s.inSegment(r.sec)) continue;
                sb.append(r.raw).append('\n');
            }
        }
        return sb.toString();
    }

    /**
     * 汇总导出：一局一行。
     * frames / game_frames 是样本行数（前台含场外 / 对局不含场外）；avg_fps / min_fps 为对局口径，
     * fg_avg_fps / fg_min_fps 为前台口径；off_seconds 是场外时长（时间跨度，不是样本条数）；
     * max_interval_p95 是局内各秒的最大值，不是重算的分位数。
     */
    static String summaryCsv(List<Session> sessions) {
        StringBuilder sb = new StringBuilder(SUMMARY_HEADER).append('\n');
        for (Session s : sessions) {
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

    static int secOfDay(String time) {
        if (time == null) return -1;
        String[] p = time.split(":");
        if (p.length != 3) return -1;
        int h = intOf(p[0], -1), m = intOf(p[1], -1), s = intOf(p[2], -1);
        if (h < 0 || h > 23 || m < 0 || m > 59 || s < 0 || s > 59) return -1;
        return h * 3600 + m * 60 + s;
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
