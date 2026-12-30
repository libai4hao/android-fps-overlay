package com.libai4hao.fpsoverlay;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.app.DatePickerDialog;
import android.content.DialogInterface;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.os.Build;
import android.os.Bundle;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.BaseAdapter;
import android.widget.DatePicker;
import android.widget.LinearLayout;
import android.widget.ListView;
import android.widget.TextView;
import android.widget.Toast;

import java.util.ArrayList;
import java.util.Calendar;
import java.util.List;
import java.util.Locale;

/**
 * 历史主页：默认展示最近的对局，按时间 / 游戏 / 低帧筛选，右上角进设置，底部导出。
 *
 * 数据全部来自 App 自己的 files/history（采集侧双写进来的），不申请任何存储权限。
 * 解析与切局在 {@link HistoryStore}（纯函数、有单测），读文件在 {@link HistorySource}。
 */
public class HistoryActivity extends Activity {

    private static final String TAG = "FpsOverlay";
    private static final int MODE_TODAY = 0;
    private static final int MODE_YESTERDAY = 1;
    private static final int MODE_WEEK = 2;
    private static final int MODE_PICK = 3;

    private static final int C_BG = 0xFF101215;
    private static final int C_CARD = 0xFF1C1C1E;
    private static final int C_TEXT = 0xFFFFFFFF;
    private static final int C_DIM = 0xFF9A9A9A;
    private static final int C_ACCENT = 0xFF7BD88F;
    private static final int C_WARN = 0xFFFFB86B;

    private int mode = MODE_TODAY;
    private String from;
    private String to;
    private boolean lowOnly;
    private String pkgFilter = "";

    private List<HistoryStore.Session> all = new ArrayList<HistoryStore.Session>();
    private final List<HistoryStore.Session> shown = new ArrayList<HistoryStore.Session>();
    /** 上次读到的数据变更戳，onResume 时比对，没变就不重读 */
    private volatile String loadedStamp = "";
    // 状态条与变更戳都要读文件，放后台单线程，别卡 UI
    private final java.util.concurrent.ExecutorService io =
            java.util.concurrent.Executors.newSingleThreadExecutor();
    /**
     * 加载请求序号：每次 reload 自增，回调只认最后一次。快速连点日期时，
     * 先发的请求可能后回来，会把新区间的结果覆盖成旧区间的（1.7.10 复查修）。
     */
    private int loadSeq = 0;
    /** 部分文件没读出来时的提示语（null = 全部读到），状态条上要一直看得见 */
    private String partialNote = null;
    /** 上次加载回调里采集是否在运行；render() 重设状态条时沿用，不再 fork 一次读数 */
    private boolean lastCollecting = false;

    private TextView status;
    private TextView dateBtn;
    private TextView lowBtn;
    private TextView pkgBtn;
    private TextView empty;
    private BaseAdapter adapter;

    private int dp(float v) {
        return (int) TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v,
                getResources().getDisplayMetrics());
    }

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        // 默认主题带一条系统标题栏（显示 android:label），页内已经有大标题，去掉免得重复；
        // 状态栏 / 导航栏跟着页面底色走，不然顶上会横着一条不同色。
        requestWindowFeature(android.view.Window.FEATURE_NO_TITLE);
        getWindow().setStatusBarColor(C_BG);
        getWindow().setNavigationBarColor(C_BG);
        to = HistorySource.today();
        from = to;
        setContentView(build());
        askNotificationPermission();
        reload();
    }

    @Override
    protected void onResume() {
        super.onResume();
        // 从设置页回来可能刚授权/刚关浮层；状态条与变更戳都读文件，放后台别卡 UI
        io.execute(new Runnable() {
            @Override public void run() {
                final String text = statusText();
                final String st = HistorySource.stamp(HistoryActivity.this, from, to);
                runOnUiThread(new Runnable() {
                    @Override public void run() {
                        if (isFinishing()) return;
                        if (Build.VERSION.SDK_INT >= 17 && isDestroyed()) return;
                        if (status != null) status.setText(text);
                        // 打完一局再回来，CSV 多了一段：变更戳不同才重读，避免无谓重建顶掉当前位置
                        if (status != null && !st.equals(loadedStamp)) reload();
                    }
                });
            }
        });
    }

    @Override
    protected void onDestroy() {
        super.onDestroy();
        io.shutdown();
    }

    @Override
    protected void onActivityResult(int req, int result, Intent data) {
        super.onActivityResult(req, result, data);
        if (req == CsvExport.REQ) {
            int st = CsvExport.finish(this, req, result, data);
            if (st == CsvExport.OK) {
                Toast.makeText(this, "已导出", Toast.LENGTH_SHORT).show();
            } else if (st == CsvExport.CANCELLED) {
                Toast.makeText(this, "取消导出", Toast.LENGTH_SHORT).show();
            } else {
                // 写失败时暂存文件被留下了：给出路径，用户还能用文件管理器或 adb pull 取走
                Toast.makeText(this, "导出失败，内容还在：\n"
                        + CsvExport.pending(this).getAbsolutePath(), Toast.LENGTH_LONG).show();
            }
        }
    }

    // ---------------------------------------------------------------- UI

    private View build() {
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(C_BG);
        root.setPadding(dp(16), dp(14), dp(16), dp(10));

        LinearLayout bar = new LinearLayout(this);
        bar.setOrientation(LinearLayout.HORIZONTAL);
        bar.setGravity(Gravity.CENTER_VERTICAL);
        TextView title = tv("帧率浮层", 18, C_TEXT, false);
        bar.addView(title, new LinearLayout.LayoutParams(0,
                LinearLayout.LayoutParams.WRAP_CONTENT, 1));
        bar.addView(chip("导出", new View.OnClickListener() {
            @Override public void onClick(View v) { pickExport(); }
        }));
        TextView gear = chip("设置", new View.OnClickListener() {
            @Override public void onClick(View v) {
                startActivity(new Intent(HistoryActivity.this, SettingsActivity.class));
            }
        });
        bar.addView(gear);
        root.addView(bar);

        status = tv("", 12, C_DIM, false);
        status.setSingleLine(true);
        status.setEllipsize(android.text.TextUtils.TruncateAt.END);
        status.setPadding(0, dp(6), 0, dp(10));
        root.addView(status);

        LinearLayout filters = new LinearLayout(this);
        filters.setOrientation(LinearLayout.HORIZONTAL);
        dateBtn = chip("", new View.OnClickListener() {
            @Override public void onClick(View v) { pickDate(); }
        });
        lowBtn = chip("", new View.OnClickListener() {
            @Override public void onClick(View v) {
                lowOnly = !lowOnly;
                render();
            }
        });
        pkgBtn = chip("", new View.OnClickListener() {
            @Override public void onClick(View v) { pickPkg(); }
        });
        pkgBtn.setVisibility(View.GONE);
        filters.addView(dateBtn);
        filters.addView(lowBtn);
        filters.addView(pkgBtn);
        root.addView(filters);

        // 列表与空态叠在同一个 FrameLayout 里：空态不能放在带 weight 的列表之后，否则被挤出屏幕
        android.widget.FrameLayout stage = new android.widget.FrameLayout(this);
        root.addView(stage, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, 0, 1));

        ListView list = new ListView(this);
        list.setDivider(null);
        list.setDividerHeight(dp(8));
        list.setPadding(0, dp(10), 0, 0);
        list.setClipToPadding(false);
        list.setSelector(android.R.color.transparent);
        adapter = new Adapter();
        list.setAdapter(adapter);
        list.setOnItemClickListener(new android.widget.AdapterView.OnItemClickListener() {
            @Override
            public void onItemClick(android.widget.AdapterView<?> p, View v, int i, long id) {
                if (i < 0 || i >= shown.size()) return;
                HistoryStore.Session s = shown.get(i);
                Intent it = new Intent(HistoryActivity.this, SessionActivity.class);
                it.putExtra("date", s.date);
                it.putExtra("startSec", s.startSec);
                it.putExtra("pkg", s.pkg);
                startActivity(it);
            }
        });
        stage.addView(list, new android.widget.FrameLayout.LayoutParams(
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT,
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT));

        empty = tv("", 13, C_DIM, false);
        empty.setGravity(Gravity.CENTER);
        empty.setPadding(dp(24), dp(40), dp(24), dp(40));
        empty.setVisibility(View.GONE);
        stage.addView(empty, new android.widget.FrameLayout.LayoutParams(
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT,
                android.widget.FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.CENTER_VERTICAL));

        LinearLayout bottom = new LinearLayout(this);
        bottom.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams bw = new LinearLayout.LayoutParams(0,
                LinearLayout.LayoutParams.WRAP_CONTENT, 1);
        bw.rightMargin = dp(8);
        TextView detail = chip("导出明细", new View.OnClickListener() {
            @Override public void onClick(View v) { exportDetail(); }
        });
        detail.setGravity(Gravity.CENTER);
        bottom.addView(detail, bw);
        TextView summary = chip("导出汇总", new View.OnClickListener() {
            @Override public void onClick(View v) { exportSummary(); }
        });
        summary.setGravity(Gravity.CENTER);
        bottom.addView(summary, new LinearLayout.LayoutParams(0,
                LinearLayout.LayoutParams.WRAP_CONTENT, 1));
        LinearLayout.LayoutParams blp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        blp.topMargin = dp(6);
        root.addView(bottom, blp);
        return root;
    }

    private TextView tv(String text, int size, int color, boolean bold) {
        TextView t = new TextView(this);
        t.setText(text);
        t.setTextSize(size);
        t.setTextColor(color);
        t.setIncludeFontPadding(false);
        if (bold) t.setTypeface(android.graphics.Typeface.DEFAULT_BOLD);
        return t;
    }

    private TextView chip(String text, View.OnClickListener click) {
        TextView t = tv(text, 13, C_TEXT, false);
        t.setGravity(Gravity.CENTER);
        t.setPadding(dp(10), dp(7), dp(10), dp(7));
        GradientDrawable g = new GradientDrawable();
        g.setColor(0x22FFFFFF);
        g.setCornerRadius(dp(9));
        t.setBackground(g);
        t.setOnClickListener(click);
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        p.rightMargin = dp(8);
        t.setLayoutParams(p);
        return t;
    }

    private void setChip(TextView t, String text, boolean on) {
        t.setText(text);
        GradientDrawable g = new GradientDrawable();
        g.setColor(on ? 0x337BD88F : 0x22FFFFFF);
        g.setCornerRadius(dp(9));
        t.setBackground(g);
    }

    // ---------------------------------------------------------------- 筛选

    private void pickDate() {
        final String[] items = new String[]{"今天", "昨天", "近 7 天", "选日期…"};
        new AlertDialog.Builder(this)
                .setTitle("时间范围")
                .setItems(items, new DialogInterface.OnClickListener() {
                    @Override public void onClick(DialogInterface d, int which) {
                        if (which == 0) { mode = MODE_TODAY; range(HistorySource.today(), 0, 0); }
                        // "昨天"就是昨天这一天。range 的第二个参数往回数、第三个往回数给 to 用：
                        // 只写 from=yesterday、to=今天的话，今天的对局会混进来——1.7.7 复核时
                        // 真机上"昨天"显示 22 局（昨天 6 + 今天 16），标题写着昨天、列表里全是今天的。
                        else if (which == 1) { mode = MODE_YESTERDAY; range(HistorySource.today(), -1, -1); }
                        else if (which == 2) { mode = MODE_WEEK; range(HistorySource.today(), -6, 0); }
                        else { mode = MODE_PICK; pickDay(); }
                    }
                })
                .show();
    }

    private void range(String anchor, int back, int toBack) {
        from = HistorySource.shift(anchor, back);
        to = HistorySource.shift(anchor, toBack);
        reload();
    }

    private void pickDay() {
        Calendar c = Calendar.getInstance();
        try {
            c.setTime(new java.text.SimpleDateFormat("yyyyMMdd", Locale.US).parse(to));
        } catch (Throwable ignored) { }
        new DatePickerDialog(this, new DatePickerDialog.OnDateSetListener() {
            @Override public void onDateSet(DatePicker v, int y, int m, int d) {
                from = String.format(Locale.US, "%04d%02d%02d", y, m + 1, d);
                to = from;
                reload();
            }
        }, c.get(Calendar.YEAR), c.get(Calendar.MONTH), c.get(Calendar.DAY_OF_MONTH)).show();
    }

    private void pickPkg() {
        final List<String> pkgs = new ArrayList<String>();
        pkgs.add("");
        for (HistoryStore.Session s : all) {
            if (!pkgs.contains(s.pkg)) pkgs.add(s.pkg);
        }
        final String[] items = new String[pkgs.size()];
        for (int i = 0; i < pkgs.size(); i++) {
            items[i] = pkgs.get(i).length() == 0 ? "全部游戏" : pkgs.get(i);
        }
        new AlertDialog.Builder(this)
                .setTitle("游戏")
                .setItems(items, new DialogInterface.OnClickListener() {
                    @Override public void onClick(DialogInterface d, int which) {
                        pkgFilter = pkgs.get(which);
                        render();
                    }
                })
                .show();
    }

    // ---------------------------------------------------------------- 数据

    private void reload() {
        status.setText("读取中…");
        empty.setVisibility(View.GONE);
        final int seq = ++loadSeq;
        final String fromAt = from;
        final String toAt = to;
        HistorySource.load(HistorySource.LANE_HISTORY, this, fromAt, toAt, new HistorySource.Callback() {
            @Override public void onLoaded(HistorySource.Result r) {
                // 过期请求：快速切日期时先发的可能后回来；Activity 已经关了也不能再动界面
                if (seq != loadSeq) return;
                if (!fromAt.equals(from) || !toAt.equals(to)) return;
                if (isFinishing()) return;
                if (Build.VERSION.SDK_INT >= 17 && isDestroyed()) return;
                all = r.sessions;
                partialNote = r.partial;
                if (r.error != null) {
                    Toast.makeText(HistoryActivity.this, "读取失败：" + r.error, Toast.LENGTH_LONG).show();
                } else if (r.isPartial()) {
                    Toast.makeText(HistoryActivity.this,
                            "部分历史文件读取失败，列表可能不完整：" + r.partial,
                            Toast.LENGTH_LONG).show();
                }
                // 选中的游戏在新区间里没有了就退回"全部"
                if (pkgFilter.length() > 0 && !r.pkgs().contains(pkgFilter)) pkgFilter = "";
                lastCollecting = r.collecting;
                render();
                // 成功回调之后再记「已加载到哪个 stamp」：请求被取消时不再假装读过了。
                // stamp 要扫目录 mtime，放后台算完回 UI 再落账。
                final String fAt = fromAt, tAt = toAt;
                io.execute(new Runnable() {
                    @Override public void run() {
                        final String st = HistorySource.stamp(HistoryActivity.this, fAt, tAt);
                        runOnUiThread(new Runnable() {
                            @Override public void run() {
                                if (fAt.equals(from) && tAt.equals(to)) loadedStamp = st;
                            }
                        });
                    }
                });
            }
        });
    }

    private void render() {
        shown.clear();
        for (HistoryStore.Session s : all) {
            if (lowOnly && !s.hasLow()) continue;
            if (pkgFilter.length() > 0 && !s.pkg.equals(pkgFilter)) continue;
            shown.add(s);
        }
        List<String> pkgs = new ArrayList<String>();
        for (HistoryStore.Session s : all) if (!pkgs.contains(s.pkg)) pkgs.add(s.pkg);
        pkgBtn.setVisibility(pkgs.size() > 1 ? View.VISIBLE : View.GONE);
        setChip(pkgBtn, pkgFilter.length() == 0 ? "全部游戏" : HistoryStore.shortPkg(pkgFilter),
                pkgFilter.length() > 0);

        setChip(dateBtn, dateLabel(), true);
        setChip(lowBtn, lowOnly ? "只看低帧 ✓" : "只看低帧", lowOnly);

        adapter.notifyDataSetChanged();
        empty.setText(all.isEmpty()
                ? "这段时间还没有历史数据。\n进游戏跑一局，回来就能看到。"
                : "当前筛选下没有对局（试试关掉「只看低帧」）");
        empty.setVisibility(shown.isEmpty() ? View.VISIBLE : View.GONE);
        // 切换筛选也会走这里：状态条里的"N 局"必须跟 shown 同步，不能只在整页加载完时才刷
        status.setText(statusText(lastCollecting));
    }

    private String dateLabel() {
        if (mode == MODE_TODAY) return "今天";
        if (mode == MODE_YESTERDAY) return "昨天";
        if (mode == MODE_WEEK) return "近 7 天";
        return from.equals(to) ? shortDate(from) : shortDate(from) + "–" + shortDate(to);
    }

    private String statusText() {
        return statusText(HistorySource.collecting(this));
    }

    private String statusText(boolean collecting) {
        // 一行写完：竖屏窄，带括号的说明会折成两行把筛选条挤下去；细节留给设置页的自检
        return dateLabel() + " · " + shown.size() + " 局 · "
                + (collecting ? "采集运行中" : "采集未运行")
                + (partialNote != null ? " · 有文件读取失败" : "");
    }

    private static String shortDate(String yyyymmdd) {
        if (yyyymmdd == null || yyyymmdd.length() != 8) return yyyymmdd;
        return Integer.parseInt(yyyymmdd.substring(4, 6)) + "/"
                + Integer.parseInt(yyyymmdd.substring(6, 8));
    }

    // ---------------------------------------------------------------- 导出

    private void pickExport() {
        new AlertDialog.Builder(this)
                .setTitle("导出")
                .setItems(new String[]{"明细 CSV（逐秒）", "汇总 CSV（一局一行）"},
                        new DialogInterface.OnClickListener() {
                            @Override public void onClick(DialogInterface d, int which) {
                                if (which == 0) exportDetail();
                                else exportSummary();
                            }
                        })
                .show();
    }

    /** 文件名里的游戏标签：全部游戏用 all，不要落成 unknown */
    private String pkgTag() {
        return pkgFilter.length() == 0 ? "all" : HistoryStore.shortPkg(pkgFilter);
    }

    private void exportDetail() {
        if (shown.isEmpty()) {
            Toast.makeText(this, "当前筛选没有数据可导出", Toast.LENGTH_SHORT).show();
            return;
        }
        String tag = from.equals(to) ? from : from + "-" + to;
        String name = "fps-" + pkgTag() + "-" + tag + (lowOnly ? "-low" : "") + ".csv";
        // 拼 CSV 与落盘都挪到后台线程：全量导出几千行，同步拼会卡住主线程
        // 后台线程只读快照：shown 由主线程 render() clear+重填，直接传会在迭代中途抛
        // ConcurrentModificationException，导出线程静默死掉、什么都不弹（1.8.17 修）
        final List<HistoryStore.Session> snap = new ArrayList<HistoryStore.Session>(shown);
        final boolean low = lowOnly;
        CsvExport.startAsync(this, name, new CsvExport.Text() {
            public String make() { return HistoryStore.detailCsv(snap, low); }
        });
    }

    private void exportSummary() {
        if (shown.isEmpty()) {
            Toast.makeText(this, "当前筛选没有数据可导出", Toast.LENGTH_SHORT).show();
            return;
        }
        // 文件名与明细导出同一套：带游戏筛选标签与 -low 后缀，不同筛选导出的汇总不再同名互盖
        final List<HistoryStore.Session> snap = new ArrayList<HistoryStore.Session>(shown);
        CsvExport.startAsync(this, HistoryStore.summaryName(from, to, pkgTag(), lowOnly),
                new CsvExport.Text() {
                    public String make() { return HistoryStore.summaryCsv(snap); }
                });
    }

    private void askNotificationPermission() {
        // 13+ 通知是运行时权限；拒了只影响通知栏条目，前台服务与浮层照常
        if (Build.VERSION.SDK_INT >= 33 &&
                checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)
                        != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, 1);
        }
    }

    // ---------------------------------------------------------------- 列表

    private final class Adapter extends BaseAdapter {
        @Override public int getCount() { return shown.size(); }
        @Override public Object getItem(int i) { return shown.get(i); }
        @Override public long getItemId(int i) { return i; }

        @Override
        public View getView(int i, View convert, ViewGroup parent) {
            Holder h;
            if (convert == null) {
                h = new Holder();
                LinearLayout box = new LinearLayout(HistoryActivity.this);
                box.setOrientation(LinearLayout.VERTICAL);
                box.setPadding(dp(12), dp(11), dp(12), dp(11));
                GradientDrawable g = new GradientDrawable();
                g.setColor(C_CARD);
                g.setCornerRadius(dp(12));
                box.setBackground(g);

                h.top = new LinearLayout(HistoryActivity.this);
                h.top.setOrientation(LinearLayout.HORIZONTAL);
                LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                lp.weight = 1;
                h.t1 = tv("", 15, C_TEXT, true);
                h.top.addView(h.t1, lp);
                h.t2 = tv("", 12, C_DIM, false);
                h.top.addView(h.t2);
                box.addView(h.top);

                h.mid = tv("", 13, C_DIM, false);
                h.mid.setPadding(0, dp(5), 0, 0);
                box.addView(h.mid);

                h.ct = tv("", 12, C_DIM, false);
                h.ct.setPadding(0, dp(3), 0, 0);
                box.addView(h.ct);

                h.foot = new LinearLayout(HistoryActivity.this);
                h.foot.setOrientation(LinearLayout.HORIZONTAL);
                h.foot.setPadding(0, dp(5), 0, 0);
                LinearLayout.LayoutParams fp = new LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                fp.weight = 1;
                h.f1 = tv("", 12, C_DIM, false);
                h.foot.addView(h.f1, fp);
                h.f2 = tv("", 12, C_DIM, false);
                h.foot.addView(h.f2);
                box.addView(h.foot);

                h.lr = tv("", 12, C_WARN, false);
                h.lr.setPadding(0, dp(3), 0, 0);
                box.addView(h.lr);

                box.setTag(h);
                convert = box;
            } else {
                h = (Holder) convert.getTag();
            }

            HistoryStore.Session s = shown.get(i);
            h.t1.setText(s.startText + "–" + s.endText);
            h.t2.setText(HistoryStore.shortPkg(s.pkg));
            h.mid.setText("对局均 " + Math.round(s.avgFps) + " · 最低 " + s.minFps + " · 卡顿 " + s.jank);
            // 1.8.7-C 采集完整率：有效秒数 / 时长、缺失秒数、采集异常（零帧/恢复/重启/改时）。
            // 有效秒数用 s.coveredSec()（与完整率同一口径：按采样周期加权），不直接用 s.frames——
            // 那是样本行数，2 秒档会出现「有效 30/60 秒」但完整率 100% 的矛盾。
            h.ct.setText("完整率 " + s.completenessPct() + "% · 有效 " + s.coveredSec() + "/" + s.durationSec
                    + " 秒 · 缺失 " + s.missingSec + " 秒 · 异常：" + HistoryStore.anomalyText(s));
            h.ct.setTextColor(s.hasCollectionIssue() ? C_WARN : C_DIM);
            String p95 = s.maxIntervalP95 < 0 ? "P95 --" : "P95 " + s.maxIntervalP95 + "ms";
            h.f1.setText(p95 + " · " + s.durationSec + " 秒"
                    + (s.offSeconds > 0 ? "（大厅 " + s.offSeconds + "s）" : ""));
            if (s.hasLow()) {
                h.f2.setText("⚠ " + s.segments.size() + " 段低帧 · " + s.lowSeconds() + "s");
                h.f2.setTextColor(C_WARN);
            } else {
                h.f2.setText("✓ 无低帧");
                h.f2.setTextColor(C_ACCENT);
            }
            if (s.hasLow()) {
                // 历史页直接给低帧区间（最多列两段），完整时间段与最低帧在局详情里
                h.lr.setText("低帧区间 " + HistoryStore.lowRangesText(s, 2));
                h.lr.setVisibility(View.VISIBLE);
            } else {
                h.lr.setVisibility(View.GONE);
            }
            return convert;
        }

        private final class Holder {
            LinearLayout top;
            TextView t1, t2, mid, ct, f1, f2, lr;
            LinearLayout foot;
        }
    }
}
