package com.doubao.fpsoverlay;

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

/**
 * 读 App 自己的历史目录（`files/history/fps-YYYYMMDD*.csv`），把 CSV 变成
 * {@link HistoryStore.Session} 列表。读文件与解析全在后台线程，结果回主线程。
 *
 * 只读自己的 external files：不需要存储权限，也不受 API 30 分区存储限制。
 * 一天可能有多个文件（2MB 换号 `-2.csv`、老表头留档 `-v1.csv`），按文件名日期分组后
 * 合并成一天再解析，切局规则见 {@link HistoryStore#sessions}。
 */
final class HistorySource {

    private static final String TAG = "FpsOverlay";
    /** fps.txt 超过这个时长没更新就认为采集没在跑（采集每 2 秒写一次） */
    private static final long COLLECTING_MS = 15000;
    /** 单行数保护：一天最多 86400 行，读到 2 万行说明文件不对，别把内存吃光 */
    private static final int MAX_LINES_PER_FILE = 40000;

    interface Callback {
        void onLoaded(Result r);
    }

    static final class Result {
        final String from;
        final String to;
        final List<HistoryStore.Session> sessions;
        final boolean collecting;
        final String error;      // null = 正常；有值表示读的时候出了异常

        Result(String from, String to, List<HistoryStore.Session> sessions,
               boolean collecting, String error) {
            this.from = from;
            this.to = to;
            this.sessions = sessions;
            this.collecting = collecting;
            this.error = error;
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

    private HistorySource() { }

    static File dir(Context c) {
        return new File(OverlayService.dataDir(c), "history");
    }

    static String today() {
        return new SimpleDateFormat("yyyyMMdd", Locale.US).format(new Date());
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

    /** 采集是否在跑：看 fps.txt 的更新时间（游戏不在前台时它仍然每 2 秒覆盖写一次） */
    static boolean collecting(Context c) {
        File f = new File(OverlayService.dataDir(c), "fps.txt");
        return System.currentTimeMillis() - f.lastModified() < COLLECTING_MS;
    }

    static void load(final Context ctx, final String from, final String to, final Callback cb) {
        final Handler ui = new Handler(Looper.getMainLooper());
        final Context app = ctx.getApplicationContext();
        Thread t = new Thread(new Runnable() {
            @Override public void run() {
                Result r;
                try {
                    r = loadSync(app, from, to);
                } catch (Throwable e) {
                    r = new Result(from, to, new ArrayList<HistoryStore.Session>(),
                            collecting(app), String.valueOf(e));
                }
                final Result fr = r;
                ui.post(new Runnable() {
                    @Override public void run() { cb.onLoaded(fr); }
                });
            }
        }, "fps-history");
        t.setDaemon(true);
        t.start();
    }

    private static Result loadSync(Context ctx, String from, String to) throws Exception {
        List<HistoryStore.Session> out = new ArrayList<HistoryStore.Session>();
        File dir = dir(ctx);
        File[] files = dir.isDirectory() ? dir.listFiles() : null;
        if (files != null) {
            // 文件名按日期分组；同一天的 -2.csv / -v1.csv 相邻（前缀相同），一次读一天
            Arrays.sort(files, new Comparator<File>() {
                @Override public int compare(File a, File b) {
                    return a.getName().compareTo(b.getName());
                }
            });
            String curDate = null;
            List<String> lines = new ArrayList<String>();
            for (File f : files) {
                String date = dateOf(f.getName());
                if (date == null) continue;
                if (date.compareTo(from) < 0 || date.compareTo(to) > 0) continue;
                if (curDate != null && !curDate.equals(date)) {
                    out.addAll(HistoryStore.sessions(curDate, HistoryStore.parse(lines)));
                    lines = new ArrayList<String>();
                }
                curDate = date;
                read(f, lines);
            }
            if (curDate != null) {
                out.addAll(HistoryStore.sessions(curDate, HistoryStore.parse(lines)));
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
        return new Result(from, to, out, collecting(ctx), null);
    }

    /** fps-YYYYMMDD.csv / fps-YYYYMMDD-2.csv / fps-YYYYMMDD-v1.csv → YYYYMMDD */
    static String dateOf(String name) {
        if (name == null || !name.startsWith("fps-") || !name.endsWith(".csv")) return null;
        if (name.length() < 12) return null;
        String d = name.substring(4, 12);
        for (int i = 0; i < d.length(); i++) {
            if (d.charAt(i) < '0' || d.charAt(i) > '9') return null;
        }
        return d;
    }

    private static void read(File f, List<String> out) {
        BufferedReader r = null;
        try {
            r = new BufferedReader(new InputStreamReader(new FileInputStream(f), "UTF-8"));
            String line;
            int n = 0;
            while ((line = r.readLine()) != null && n++ < MAX_LINES_PER_FILE) {
                out.add(line);
            }
        } catch (Throwable t) {
            android.util.Log.w(TAG, "读历史文件失败：" + f.getName(), t);
        } finally {
            if (r != null) {
                try { r.close(); } catch (Throwable ignored) { }
            }
        }
    }
}
