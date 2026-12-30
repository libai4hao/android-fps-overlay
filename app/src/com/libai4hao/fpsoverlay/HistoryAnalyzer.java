package com.libai4hao.fpsoverlay;

import java.util.ArrayList;
import java.util.List;

/**
 * 历史分析（1.8.5 从 HistoryStore 拆出的 Analyzer）：切局、大厅识别、低帧线、低帧段与双口径统计。
 * 口径写死在 docs/data-format.md 的「切局」「低帧口径」「汇总口径」三节。
 * 不 import android.*，普通 JVM 可单测（tests/java）。
 */
final class HistoryAnalyzer {

    private HistoryAnalyzer() { }

    /**
     * 推断这段样本的采样周期（秒）：1 秒档或老 CSV（缺 mono_ms）返回 1，2 秒档返回 2。
     * 用相邻样本 mono_ms 差值的中位数（10 秒以上的断档不参与），CSV 格式不变；
     * 2 秒档下"缺一拍不算断"的阈值、覆盖秒数、卡顿秒数都按周期加权，否则完整率会显示约 50%、卡顿秒数少一半。
     * 同一段里热切换过周期时按占多数的周期近似。
     * 1 秒档丢拍很多时（超过一半间隔变成 2 秒）中位数也会落到 2 秒附近，所以还要求下四分位
     * 同样 ≥1.5 秒（至少 75% 的间隔是 2 秒级）才判 2 秒档，避免 1 秒档慢机把覆盖/卡顿秒数翻倍。
     */
    private static int periodSec(List<HistoryStore.Row> rows) {
        int n = 0;
        long[] d = new long[Math.max(1, rows.size())];
        for (int i = 1; i < rows.size(); i++) {
            long a = rows.get(i - 1).monoMs;
            long b = rows.get(i).monoMs;
            if (a < 0 || b < 0) continue;
            long dm = b - a;
            if (dm > 0 && dm < 10000) d[n++] = dm;
        }
        if (n == 0) return 1;
        java.util.Arrays.sort(d, 0, n);
        return d[n / 2] >= 1500 && d[n / 4] >= 1500 ? 2 : 1;
    }

    /**
     * 切局：`exit_game` / `switch` 收尾；相邻有效样本差 &gt; 30 秒断开；
     * 样本的 pkg 变了也断开（多包名时两款游戏连着玩，中间没有 exit_game）；
     * 一段连续前台会话内部还要按「局间大厅」（大厅/结算统一算大厅，见 splitLongOff）再拆成多局。
     *
     * 为什么 pkg 变化必须切：`build()` 取段里第一个非空 pkg 当整局的包名，采集侧又只把
     * "当前前台是哪个"写进 pkg 列。A 玩着直接切到 B 时，前台探针一直报"在游戏里"，
     * 不写 exit_game 也不写 leave，于是这一段会合成一局、包名记成 A，历史页按游戏筛选
     * 与局详情就都串了（2026-12-12 复核发现）。老文件没有 pkg 列（空串）不参与判断。
     *
     * 只有 exit_game / switch、没有任何有效帧的片段不生成局。
     */
    static List<HistoryStore.Session> sessions(String date, List<HistoryStore.Row> rows) {
        List<HistoryStore.Session> out = new ArrayList<HistoryStore.Session>();
        List<HistoryStore.Row> cur = new ArrayList<HistoryStore.Row>();
        int prevSec = -1;
        String curPkg = "";
        for (HistoryStore.Row r : rows) {
            if (!r.sample()) {
                if (HistoryParser.isBoundary(r.note) && !cur.isEmpty()) {
                    appendSessions(out, date, cur);
                    cur = new ArrayList<HistoryStore.Row>();
                    prevSec = -1;
                    curPkg = "";
                }
                continue;
            }
            boolean pkgChanged = curPkg.length() > 0 && r.pkg != null && r.pkg.length() > 0
                    && !r.pkg.equals(curPkg);
            boolean gap = !cur.isEmpty() && prevSec >= 0 && r.sec - prevSec > HistoryStore.GAP_SEC;
            if (pkgChanged || gap) {
                if (!cur.isEmpty()) appendSessions(out, date, cur);
                cur = new ArrayList<HistoryStore.Row>();
                prevSec = -1;
                curPkg = "";
            }
            cur.add(r);
            if (curPkg.length() == 0 && r.pkg != null && r.pkg.length() > 0) curPkg = r.pkg;
            prevSec = r.sec;
        }
        if (!cur.isEmpty()) appendSessions(out, date, cur);
        return out;
    }

    /** 一段连续前台会话先按「局间大厅」拆成若干对局，再各自 build（每局重算自己的大厅与低帧线） */
    private static void appendSessions(List<HistoryStore.Session> out, String date,
                                       List<HistoryStore.Row> seg) {
        for (List<HistoryStore.Row> part : splitLongOff(seg)) {
            out.add(build(date, part));
        }
    }

    /**
     * 把一段连续前台会话按「局间大厅」拆成多局（大厅 / 结算统一算大厅）。
     *
     * 2026-12-21 真机：在游戏里连打 4 局、中间只回大厅/结算，进程一直是前台，
     * 没有 exit_game / 断档 / 换包名，旧规则把 91 分钟并成一局。这里先用整段 P90
     * 按大厅候选判据（连续 ≥5 秒低帧 + 降刷新率）标出候选段，再把相邻候选块之间
     * 不超过 {@link HistoryStore#OFF_SPLIT_SEC} 秒的短暂回升（如回到对局 6 秒、1 秒又退出）
     * 并入同一段；合并后的跨度达到 {@link HistoryStore#OFF_SPLIT_SEC} 秒即视为局间大厅，
     * 切成两局，边界行（含被并进去的短回升）不归属任何一局，原始 CSV 不删行。
     * 对局内部 5–18 秒的临时掉档不够长，留在局内照常统计（见 markOff：只有紧贴局首/局尾的
     * 大厅/结算才算大厅，局中短掉档算对局内低帧）。
     */
    private static List<List<HistoryStore.Row>> splitLongOff(List<HistoryStore.Row> seg) {
        List<List<HistoryStore.Row>> parts = new ArrayList<List<HistoryStore.Row>>();
        if (seg.isEmpty()) return parts;
        markCandidates(seg);
        // 候选块 = 连续标 off 的行（缺一拍不算断：间隔 ≤ 2×周期，1 秒档 2 秒、2 秒档 4 秒）；合并相隔很近的块
        int period = periodSec(seg);
        int gapMax = period * 2;
        List<int[]> zones = new ArrayList<int[]>();
        int i = 0;
        while (i < seg.size()) {
            if (!seg.get(i).off) { i++; continue; }
            int rs = i, re = i;
            while (re + 1 < seg.size() && seg.get(re + 1).off
                    && seg.get(re + 1).sec - seg.get(re).sec <= gapMax) {
                re++;
            }
            if (!zones.isEmpty()) {
                int[] prev = zones.get(zones.size() - 1);
                int gapSec = seg.get(rs).sec - seg.get(prev[1]).sec - 1;
                if (gapSec <= HistoryStore.OFF_SPLIT_SEC) {
                    prev[1] = re;
                    i = re + 1;
                    continue;
                }
            }
            zones.add(new int[]{rs, re});
            i = re + 1;
        }
        // 合并后跨度达到门槛的才切；不够长的候选块留在局内（对局内短掉档不算大厅，照常统计）
        int from = 0;
        boolean split = false;
        for (int[] z : zones) {
            int span = seg.get(z[1]).sec - seg.get(z[0]).sec + period;
            if (span < HistoryStore.OFF_SPLIT_SEC) continue;
            split = true;
            if (z[0] > from) {
                parts.add(new ArrayList<HistoryStore.Row>(seg.subList(from, z[0])));
            }
            from = z[1] + 1;
        }
        if (split) {
            if (from < seg.size()) {
                parts.add(new ArrayList<HistoryStore.Row>(seg.subList(from, seg.size())));
            }
        } else {
            parts.add(seg);
        }
        return parts;
    }

    private static HistoryStore.Session build(String date, List<HistoryStore.Row> rows) {
        int sum = 0, min = Integer.MAX_VALUE, jank = 0, dropped = 0, maxIp = -1;
        String pkg = "";
        // 1.8.7-C 采集完整率 / 异常：按 v4 的 mono_ms/session 与 note 统计；
        // 老文件缺这两列（-1 / 空串）时只统计 note 和缺失秒，不误报重启/改时。
        int uniqueSecs = 0, stallSec = 0, resumeCount = 0;
        // 采样周期（1 或 2 秒）：2 秒档每行代表 2 秒，覆盖/卡顿秒数与"缺一拍"间隔都要按周期加权
        int period = periodSec(rows);
        int gapMax = period * 2;
        int sessionRestarts = 0, deviceReboots = 0, clockAdjusts = 0;
        int lastSampleSec = -1, prevTod = -1;
        long prevMono = -1;
        String prevSession = "";
        for (HistoryStore.Row r : rows) {
            sum += r.fps;
            if (r.fps < min) min = r.fps;
            if (r.jank >= 0) jank += r.jank;
            if (r.dropped >= 0) dropped += r.dropped;
            if (r.intervalP95 > maxIp) maxIp = r.intervalP95;
            if (pkg.length() == 0 && r.pkg != null && r.pkg.length() > 0) pkg = r.pkg;
            if (r.sec != lastSampleSec) { uniqueSecs += period; lastSampleSec = r.sec; }
            if ("stall".equals(r.note)) stallSec += period;
            if ("resume".equals(r.note)) resumeCount++;
            if (prevTod >= 0) {
                boolean rebooted = false;
                if (r.monoMs >= 0 && prevMono >= 0) {
                    long dm = r.monoMs - prevMono;
                    if (dm < -1000) {
                        // 单调时钟倒退：设备重启（uptime 归零）或时钟源异常
                        deviceReboots++;
                        rebooted = true;
                    } else if (r.session.length() > 0 && r.session.equals(prevSession)) {
                        // 同一次采集进程内：原始墙上时钟差应与单调时间差一致；偏差过大说明系统改时。
                        // 这里必须用原始 tod（Row.tod），不能用归一化后的 sec——回拨会被顺延成 +1 秒藏掉。
                        long dw = (r.tod - prevTod) * 1000L;
                        long diff = dm - dw;
                        if (diff < 0) diff = -diff;
                        if (diff > 5000) clockAdjusts++;
                    }
                }
                // 设备重启会同时换 session，只记设备重启，不再重复记成采集进程重启
                if (!rebooted && prevSession.length() > 0 && r.session.length() > 0
                        && !r.session.equals(prevSession)) {
                    sessionRestarts++;
                }
            }
            prevTod = r.tod;
            prevMono = r.monoMs >= 0 ? r.monoMs : -1;
            prevSession = r.session;
        }
        List<HistoryStore.Segment> segs = new ArrayList<HistoryStore.Segment>();
        int shortCount = 0, shortSecs = 0;
        // 只标紧贴局首 / 局尾的大厅（大厅/结算）；局间大厅已在 splitLongOff 里切走，局中短掉档算对局内低帧
        markOff(rows);
        int lowTh = lowThreshold(rows);
        // 两套统计口径（见 HistoryStore 类注释）：对局口径排除局首/局尾大厅，低帧线 / 低帧段 / 告警色也都按它；
        // 前台口径包含整段前台样本。大厅时长按时间跨度累计（缺拍的空秒也算），不是行数。
        int gameN = 0, gameSum = 0, gameMin = Integer.MAX_VALUE;
        int offSecs = 0, offStart = -1, offEnd = -1;
        for (HistoryStore.Row r : rows) {
            if (r.off) {
                if (offStart < 0) offStart = r.sec;
                offEnd = r.sec;
            } else {
                if (offStart >= 0) {
                    offSecs += offEnd - offStart + period;
                    offStart = -1;
                }
                gameN++;
                gameSum += r.fps;
                if (r.fps < gameMin) gameMin = r.fps;
            }
        }
        if (offStart >= 0) offSecs += offEnd - offStart + period;
        double fgAvg = (double) sum / rows.size();
        // gameN 理论上不会为 0（markOff 的候选线是 P90 的一半，最高那一档样本永远不是大厅）；
        // 真出现全被标大厅的极端数据时退回前台口径，不给 NaN / 0。
        double avgFps = gameN > 0 ? (double) gameSum / gameN : fgAvg;
        int gameMinFps = gameN > 0 ? gameMin : min;
        int i = 0;
        while (i < rows.size()) {
            if (!isLow(rows.get(i), lowTh)) { i++; continue; }
            int j = i;
            while (j + 1 < rows.size() && isLow(rows.get(j + 1), lowTh)
                    && rows.get(j + 1).sec - rows.get(j).sec <= gapMax) {   // 缺一拍不算断，与 markOff 一致
                j++;
            }
            HistoryStore.Row a = rows.get(i);
            HistoryStore.Row z = rows.get(j);
            int seconds = z.sec - a.sec + period;
            int minFps = Integer.MAX_VALUE, segJank = 0;
            for (int k = i; k <= j; k++) {
                HistoryStore.Row r = rows.get(k);
                if (r.fps < minFps) minFps = r.fps;
                if (r.jank >= 0) segJank += r.jank;
            }
            if (seconds >= HistoryStore.SEG_MIN_SEC) {
                segs.add(new HistoryStore.Segment(a.sec, z.sec, a.time, z.time, minFps, segJank));
            } else {
                shortCount++;
                shortSecs += seconds;
            }
            i = j + 1;
        }
        HistoryStore.Row first = rows.get(0);
        HistoryStore.Row last = rows.get(rows.size() - 1);
        int durationSec = last.sec - first.sec + period;
        int missingSec = durationSec - uniqueSecs;
        if (missingSec < 0) missingSec = 0;
        return new HistoryStore.Session(date, pkg, first.sec, last.sec, first.time, last.time,
                durationSec, rows.size(), gameN,
                avgFps, gameMinFps, fgAvg, min,
                lowTh, jank, dropped, maxIp, segs, shortCount,
                shortSecs, offSecs, missingSec, stallSec, resumeCount,
                sessionRestarts, deviceReboots, clockAdjusts, rows);
    }

    /**
     * 大厅 / 结算在整段前台会话里统一按「大厅」处理：把连续 ≥{@link HistoryStore#OFF_MIN_SEC} 秒、
     * 帧率不高于本段 P90 的 {@link HistoryStore#OFF_FPS_RATIO}、且刷新率不高于本段基准刷新率（P90）的
     * {@link HistoryStore#OFF_HZ_RATIO} 的候选段全部标 off（仅 splitLongOff 用来识别局间大厅）。
     * 缺一拍不算断（相邻行差 ≤2×周期：1 秒档 2 秒、2 秒档 4 秒）：真机约 1 秒一拍，dumpsys 慢的那秒会整拍丢失，
     * 按 ≤1 秒算会把一段长大厅切碎成过不了 5 秒门槛的碎片（2026-12-12 真机踩过）。
     * 刷新率数据缺失（hz=0）的秒不参与。
     */
    private static void markCandidates(List<HistoryStore.Row> rows) {
        for (HistoryStore.Row r : rows) r.off = false;
        if (rows.isEmpty()) return;
        int period = periodSec(rows);
        int gapMax = period * 2;
        int refFps = p90(rows, false);
        int refHz = baseHz(rows);
        if (refFps <= 0 || refHz <= 0) return;
        int i = 0;
        while (i < rows.size()) {
            if (!offCandidate(rows.get(i), refFps, refHz)) { i++; continue; }
            int j = i;
            while (j + 1 < rows.size() && offCandidate(rows.get(j + 1), refFps, refHz)
                    && rows.get(j + 1).sec - rows.get(j).sec <= gapMax) {
                j++;
            }
            if (rows.get(j).sec - rows.get(i).sec + period >= HistoryStore.OFF_MIN_SEC) {
                for (int k = i; k <= j; k++) rows.get(k).off = true;
            }
            i = j + 1;
        }
    }

    /**
     * 标出本局的一局大厅：只认**紧贴局首或局尾**的大厅候选段（大厅/结算，连续
     * ≥{@link HistoryStore#OFF_MIN_SEC} 秒、`fps ≤ 本局基准 × {@link HistoryStore#OFF_FPS_RATIO}`、
     * `hz ≤ 本局基准 × {@link HistoryStore#OFF_HZ_RATIO}`，缺一拍不算断）。
     *
     * 为什么要按位置区分：真机（2026-12-21）同一局里 120fps 对局会穿插 5–18 秒的
     * 60Hz/30fps 掉档（开地图/背包/系统切档），它们不是大厅——以前只要持续 ≥5 秒就一律
     * 标"场外"，把对局里真实的低帧从均值/最低/低帧段里藏掉了（一局 56 秒）。现在：
     * - 局间大厅（合并后 ≥30 秒）已在切局时拆走，不进入任何一局；
     * - 拆完剩下的局首/局尾大厅（不足 30 秒的开局大厅 / 结算，或会话本身首尾）仍标 off，
     *   不算低帧、不进低帧线基准，也不进**对局口径**均值/最低，但计入前台口径与局时长；
     * - 局中短掉档不标 off，照常算低帧段（`fps < lowTh`）与对局口径。
     */
    private static void markOff(List<HistoryStore.Row> rows) {
        // 切局前会在整段会话上先标一次，拆出的子局要按自己的 P90 重标：先清掉旧标记
        for (HistoryStore.Row r : rows) r.off = false;
        if (rows.isEmpty()) return;
        int period = periodSec(rows);
        int gapMax = period * 2;
        int refFps = p90(rows, false);
        int refHz = baseHz(rows);
        if (refFps <= 0 || refHz <= 0) return;
        // 局首大厅
        if (offCandidate(rows.get(0), refFps, refHz)) {
            int j = 0;
            while (j + 1 < rows.size() && offCandidate(rows.get(j + 1), refFps, refHz)
                    && rows.get(j + 1).sec - rows.get(j).sec <= gapMax) {
                j++;
            }
            if (rows.get(j).sec - rows.get(0).sec + period >= HistoryStore.OFF_MIN_SEC) {
                for (int k = 0; k <= j; k++) rows.get(k).off = true;
            }
        }
        // 局尾大厅 / 结算（从末尾往前找同一条候选段，缺一拍不算断）
        int last = rows.size() - 1;
        if (offCandidate(rows.get(last), refFps, refHz)) {
            int i = last;
            while (i - 1 >= 0 && offCandidate(rows.get(i - 1), refFps, refHz)
                    && rows.get(i).sec - rows.get(i - 1).sec <= gapMax) {
                i--;
            }
            if (rows.get(last).sec - rows.get(i).sec + period >= HistoryStore.OFF_MIN_SEC) {
                for (int k = i; k <= last; k++) rows.get(k).off = true;
            }
        }
    }

    private static boolean offCandidate(HistoryStore.Row r, int refFps, int refHz) {
        return r.sample() && r.hz > 0
                && r.fps <= refFps * HistoryStore.OFF_FPS_RATIO
                && r.hz <= refHz * HistoryStore.OFF_HZ_RATIO;
    }

    /** 本局基准刷新率：有帧率、有刷新率那些秒的 P90（代表"对局时屏幕跑多快"）；没有时返回 0 */
    private static int baseHz(List<HistoryStore.Row> rows) {
        int n = 0;
        for (HistoryStore.Row r : rows) if (r.sample() && r.hz > 0) n++;
        if (n == 0) return 0;
        int[] v = new int[n];
        int k = 0;
        for (HistoryStore.Row r : rows) if (r.sample() && r.hz > 0) v[k++] = r.hz;
        return p90Of(v, n);
    }

    /**
     * 本局的低帧线：0.75×本局<b>对局段</b>的 P90，只夹下限 {@link HistoryStore#LOW_MIN_FPS}，不再有上限。
     *
     * 1.7.9 去掉 45 的上限：120 帧的局里低帧线落到 89，对局中掉到 50 才算低帧——
     * 以前卡在 45，掉一半反而"不算低"。锁 30 帧的局仍按本局自己的 P90 换算（线落到 22），
     * 不会因为跑得慢就整局告警。局首/局尾大厅不参与这条线。
     */
    static int lowThreshold(List<HistoryStore.Row> rows) {
        if (p90(rows, true) <= 0) return HistoryStore.LOW_MIN_FPS;
        int th = (int) Math.round(p90(rows, true) * HistoryStore.LOW_RATIO);
        if (th < HistoryStore.LOW_MIN_FPS) th = HistoryStore.LOW_MIN_FPS;
        return th;
    }

    /**
     * 有效样本的 P90（最近秩法，样本少时自然落到最大值）；没有样本时返回 0。
     * skipOff=true 时跳过大厅秒（低帧线只按对局段定）。
     */
    private static int p90(List<HistoryStore.Row> rows, boolean skipOff) {
        int n = 0;
        for (HistoryStore.Row r : rows) if (r.sample() && !(skipOff && r.off)) n++;
        if (n == 0) return 0;
        int[] v = new int[n];
        int k = 0;
        for (HistoryStore.Row r : rows) if (r.sample() && !(skipOff && r.off)) v[k++] = r.fps;
        return p90Of(v, n);
    }

    /** 最近秩法取 P90：样本少时自然落到最大值 */
    private static int p90Of(int[] v, int n) {
        java.util.Arrays.sort(v);
        int idx = (int) Math.ceil(HistoryStore.BASE_PCT / 100.0 * n) - 1;
        if (idx < 0) idx = 0;
        if (idx >= n) idx = n - 1;
        return v[idx];
    }

    /** 真低：对局段里低于本局的低帧线（`stall` 的 0–4 帧天然在这里，不再单独立项） */
    static boolean isLow(HistoryStore.Row r, int lowTh) {
        return r.sample() && !r.off && r.fps < lowTh;
    }

    /** 没跑满：< 0.75×hz 但不算真低；不切段、不进 UI 标注与摘要（目前只有单测调用）。大厅秒不标（结算跑 30/60 不是"没跑满"） */
    static boolean isSubTarget(HistoryStore.Row r, int lowTh) {
        return r.sample() && !r.off && r.hz > 0 && r.fps >= lowTh && r.fps * 4 < r.hz * 3;
    }
}