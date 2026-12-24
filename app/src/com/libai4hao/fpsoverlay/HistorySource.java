package com.libai4hao.fpsoverlay;

import android.content.Context;
import android.os.Handler;
import android.os.Looper;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileInputStream;
import java.io.InputStreamReader;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.Comparator;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.ThreadFactory;

/**
 * 读 App 自己的历史目录（`files/history/fps-YYYYMMDD*.csv`），把 CSV 变成
 * {@link HistoryStore.Session} 列表。读文件与解析在单线程后台执行器里串行进行，结果回主线程。
 * 1.8.7-C：不再每次 load 新建 Thread；新请求会取消上一个尚未完成的任务并让过期结果作废，
 * 快速切日期时不会堆积线程，也不会让旧请求覆盖新请求。
 *
 * 只读自己的 external files：不需要存储权限，也不受 API 30 分区存储限制。
 * 一天可能有多个文件（2MB 换号 `-2.csv`、老表头留档 `-v1.csv`），按文件名日期分组后
 * 合并成一天再解析，切局规则见 {@link HistoryStore#sessions}。
 */
final class HistorySource {

    private static final String TAG = "FpsOverlay";
    /** fps.txt 超过这个时长没更新就认为采集没在跑（采集每 2 秒写一次） */
    private static final long COLLECTING_MS = 15000;
    /** 单文件行数上限：定义在 HistorySelect，判定逻辑与读历史分片一起做 JVM 单测 */
    private static final int MAX_LINES_PER_FILE = HistorySelect.MAX_LINES_PER_FILE;

    interface Callback {
        void onLoaded(Result r);
    }

    static final class Result {
        final String from;
        final String to;
        final List<HistoryStore.Session> sessions;
        final boolean collecting;
        final String error;      // null = 正常；有值表示整体失败（一个文件都没读出来）
        final String partial;    // null = 全部读到；有值 = 这些文件没读出来（列表不完整）

        Result(String from, String to, List<HistoryStore.Session> sessions,
               boolean collecting, String error, String partial) {
            this.from = from;
            this.to = to;
            this.sessions = sessions;
            this.collecting = collecting;
            this.error = error;
            this.partial = partial;
        }

        /** 有文件没读出来（但整体没失败）时为真 */
        boolean isPartial() {
            return error == null && partial != null && partial.length() > 0;
        }

        List<String> pkgs() {
            List<String> out = new ArrayList<String>();
            for (HistoryStore.Session s : sessions) {
                String p = s.pkg.length() == 0 ? "" : s.pkg;
                if (!out.contains(p)) out.add(p);
            }
            return out;
        }
    }

    /** 单线程后台执行器：读历史串行化，避免快速切日期时多个线程同时读文件 */
    private static final ExecutorService LOAD_POOL = Executors.newSingleThreadExecutor(new ThreadFactory() {
        @Override public Thread newThread(Runnable r) {
            Thread t = new Thread(r, "fps-history");
            t.setDaemon(true);
            return t;
        }
    });

    private HistorySource() { }

    static File dir(Context c) {
        return new File(OverlayService.dataDir(c), "history");
    }

    static String today() {
        return new SimpleDateFormat("yyyyMMdd", Locale.US).format(new Date());
    }

    /**
     * 区间内 CSV 的"变更戳"：文件名 + 长度 + 修改时间拼成一串。只 stat 不读内容，
     * 用来判断"离开这一页再回来时数据有没有变"，没变就不重读——重读会重建列表、
     * 把用户刚翻到的位置弹回顶部，而他们可能只是去设置页看了一眼。
     */
    static String stamp(Context c, String from, String to) {
        File d = dir(c);
        File[] files = d.isDirectory() ? d.listFiles() : null;
        if (files == null) return "";
        Arrays.sort(files, new Comparator<File>() {
            @Override public int compare(File a, File b) {
                return a.getName().compareTo(b.getName());
            }
        });
        StringBuilder sb = new StringBuilder();
        for (File f : files) {
            String date = dateOf(f.getName());
            if (date == null) continue;
            if (date.compareTo(from) < 0 || date.compareTo(to) > 0) continue;
            sb.append(f.getName()).append(':').append(f.length())
                    .append(':').append(f.lastModified()).append(';');
        }
        return sb.toString();
    }

    /** 日期加减天数；入参非法时原样返回 */
    static String shift(String date, int days) {
        try {
            SimpleDateFormat f = new SimpleDateFormat("yyyyMMdd", Locale.US);
            Date d = f.parse(date);
            return f.format(new Date(d.getTime() + days * 86400000L));
        } catch (Throwable t) {
            return date;
        }
    }

    /**
     * 采集是否在跑。三档判断，从最可信的往下退：
     *
     * 1. `/data/local/tmp/fpsd.beat`（脚本每拍写一次的采集心跳，闲置时也在跳；目录对其他用户
     *    只有 --x，路径能穿过、文件 0666 可读，读不到就往下退）；
     * 2. 今天的历史文件刚被写过——对局中每拍追加，离开那一刻写 leave / exit_game；1.8.4 起空闲时不再
     *    每分钟补一条 `exit_game`，所以它只在活跃期与刚离开后的 150 秒内兜底；
     * 3. `fps.txt` 的更新时间——只有游戏在前台时它才每 2 秒覆盖写，所以只给 15 秒。
     *
     * 只用第 3 条会把"在桌面待着"误报成"采集没跑"（1.4.8 里踩过一次）。
     */
    static boolean collecting(Context c) {
        long now = System.currentTimeMillis();
        long beat = readLong("/data/local/tmp/fpsd.beat");
        if (beat > 0) {
            long ms = beat > 1000000000000L ? beat : beat * 1000L;
            long diff = now - ms;
            if (diff > -5000 && diff < 20000) return true;
        }
        File h = new File(dir(c), "fps-" + today() + ".csv");
        if (h.isFile() && now - h.lastModified() < 150000) return true;
        File f = new File(OverlayService.dataDir(c), "fps.txt");
        return now - f.lastModified() < 15000;
    }

    /** 读一个小文件里的整数（心跳是纯数字 + 换行）；读不到返回 -1 */
    static long readLong(String path) {
        java.io.FileInputStream in = null;
        try {
            in = new java.io.FileInputStream(path);
            byte[] b = new byte[32];
            int n = in.read(b);
            if (n <= 0) return -1;
            String s = new String(b, 0, n, "UTF-8").trim();
            return Long.parseLong(s);
        } catch (Throwable t) {
            return -1;
        } finally {
            if (in != null) {
                try { in.close(); } catch (Throwable ignored) { }
            }
        }
    }

    /** 调用方 lane：History 页与 Session 页各读各的，谁也不能把谁取消掉 */
    static final String LANE_HISTORY = "history";
    static final String LANE_SESSION = "session";
    private static final LoadGate GATE = new LoadGate();

    static void load(String lane, final Context ctx, final String from, final String to, final Callback cb) {
        final int gen = GATE.begin(lane);
        // 取消本 lane 上一个任务：排队中的直接移除；正在读的通过 interrupt 让 read/loadSync 尽快退出。
        Future<?> prev = GATE.swap(lane, null);
        if (prev != null) prev.cancel(true);
        final Handler ui = new Handler(Looper.getMainLooper());
        final Context app = ctx.getApplicationContext();
        Future<?> f = LOAD_POOL.submit(new Runnable() {
            @Override public void run() {
                if (!GATE.accepts(lane, gen)) return;
                Result r;
                try {
                    r = loadSync(app, from, to);
                } catch (Throwable e) {
                    // 被新请求取消/取代：不回调，避免把中断当成读取失败弹给用户
                    if (!GATE.accepts(lane, gen) || Thread.currentThread().isInterrupted()) return;
                    r = new Result(from, to, new ArrayList<HistoryStore.Session>(),
                            collecting(app), String.valueOf(e), null);
                }
                if (!GATE.accepts(lane, gen) || Thread.currentThread().isInterrupted()) return;
                final Result fr = r;
                ui.post(new Runnable() {
                    @Override public void run() {
                        if (!GATE.accepts(lane, gen)) return;
                        cb.onLoaded(fr);
                    }
                });
            }
        });
        prev = GATE.swap(lane, f);
        if (prev != null) prev.cancel(true);
    }

    private static Result loadSync(Context ctx, String from, String to) throws Exception {
        List<HistoryStore.Session> out = new ArrayList<HistoryStore.Session>();
        List<String> failed = new ArrayList<String>();
        int attempted = 0;
        File dir = dir(ctx);
        File[] files = dir.isDirectory() ? dir.listFiles() : null;
        if (files != null) {
            // 文件名按日期分组；同一天的 -2.csv / -v1.csv 相邻（前缀相同），一次读一天
            Arrays.sort(files, new Comparator<File>() {
                @Override public int compare(File a, File b) {
                    return a.getName().compareTo(b.getName());
                }
            });
            // 选择/分组是纯逻辑（HistorySelect）：区间过滤、同日聚组、越界丢弃都在那里单测。
            List<String> names = new ArrayList<String>();
            for (File f : files) names.add(f.getName());
            java.util.Map<String, File> byName = new java.util.HashMap<String, File>();
            for (File f : files) byName.put(f.getName(), f);
            List<List<String>> groups = HistorySelect.groupByDate(names, from, to);
            for (List<String> group : groups) {
                // 每个文件单独一个行列表：文件内按行序还原（大幅回拨顺延），跨文件再按有效秒稳定合并。
                List<List<String>> dayFiles = new ArrayList<List<String>>();
                for (String name : group) {
                    if (Thread.currentThread().isInterrupted()) throw new InterruptedException("superseded");
                    List<String> lines = new ArrayList<String>();
                    read(byName.get(name), lines, failed);
                    dayFiles.add(lines);
                    attempted++;
                }
                out.addAll(HistoryStore.sessions(HistoryNaming.dateOf(group.get(0)),
                        HistoryStore.parseDay(dayFiles)));
            }
        }
        // 新的在前：日期倒序，同一天按开局时间倒序
        Collections.sort(out, new Comparator<HistoryStore.Session>() {
            @Override public int compare(HistoryStore.Session a, HistoryStore.Session b) {
                int c = b.date.compareTo(a.date);
                if (c != 0) return c;
                return b.startSec - a.startSec;
            }
        });
        return result(from, to, out, ctx, attempted, failed);
    }

    /**
     * 完整 / 部分 / 完全失败三种状态：一个被匹配上的文件都没读出来时，界面要说"读取失败"，
     * 而不是"部分文件没读出来、列表可能不完整"——那会让人以为其他日期还有数据。
     */
    private static Result result(String from, String to, List<HistoryStore.Session> out, Context ctx,
                                 int attempted, List<String> failed) {
        String partial = failedText(failed);
        if (attempted > 0 && out.isEmpty() && failed.size() == attempted) {
            return new Result(from, to, out, collecting(ctx),
                    "所有历史文件都读取失败（" + partial + "）", null);
        }
        return new Result(from, to, out, collecting(ctx), null, partial);
    }

    /**
     * 读失败的文件名拼成一句给人看的话，最多列三个：读不到一个文件时列表只是不完整，
     * 界面上必须说清楚，不能当作"这段区间只有这些对局"（1.7.10 复查修）。
     */
    private static String failedText(List<String> failed) {
        if (failed.isEmpty()) return null;
        StringBuilder sb = new StringBuilder();
        int n = Math.min(3, failed.size());
        for (int i = 0; i < n; i++) {
            if (i > 0) sb.append('、');
            sb.append(failed.get(i));
        }
        if (failed.size() > n) sb.append(" 等 ").append(failed.size()).append(" 个");
        return sb.toString();
    }

    /** fps-YYYYMMDD.csv / fps-YYYYMMDD-2.csv / fps-YYYYMMDD-v1.csv → YYYYMMDD（1.8.5 抽到 HistoryNaming） */
    static String dateOf(String name) {
        return HistoryNaming.dateOf(name);
    }

    private static void read(File f, List<String> out, List<String> failed) throws InterruptedException {
        BufferedReader r = null;
        try {
            r = new BufferedReader(new InputStreamReader(new FileInputStream(f), "UTF-8"));
            String line;
            int n = 0;
            boolean truncated = false;
            while ((line = r.readLine()) != null) {
                if (Thread.currentThread().isInterrupted()) throw new InterruptedException("superseded");
                if (HistorySelect.exceedsCap(n)) { truncated = true; break; }
                out.add(line);
                n++;
            }
            if (truncated) {
                // 超过单文件行数上限：数据不全，必须记进 failed 让界面提示"部分读取"，
                // 不能静默截断后仍显示"完整"
                android.util.Log.w(TAG, "历史文件超过 " + MAX_LINES_PER_FILE + " 行已截断：" + f.getName());
                failed.add(f.getName());
            }
        } catch (InterruptedException e) {
            throw e;
        } catch (Throwable t) {
            // 记进 failed，由调用方汇总成"部分读取"提示：只写日志的话，界面会把
            // "读失败"显示成"这一天只有这些对局"。
            android.util.Log.w(TAG, "读历史文件失败：" + f.getName(), t);
            failed.add(f.getName());
        } finally {
            if (r != null) {
                try { r.close(); } catch (Throwable ignored) { }
            }
        }
    }
}
