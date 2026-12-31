package com.libai4hao.fpsoverlay;

import android.app.Activity;
import android.content.Intent;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.os.Build;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.util.List;

/**
 * 单局详情：一局的摘要 + 低帧段列表 + 导出这一局。
 *
 * 只拿到 date / startSec / pkg 三个值，进页面后重新读当天文件再定位——
 * 不序列化整局（几百行 Row 塞进 Intent 会撞 Binder 1MB 限制）。
 */
public class SessionActivity extends Activity {

    private static final int C_BG = 0xFF101215;
    private static final int C_CARD = 0xFF1C1C1E;
    private static final int C_TEXT = 0xFFFFFFFF;
    private static final int C_DIM = 0xFF9A9A9A;
    private static final int C_ACCENT = 0xFF7BD88F;
    private static final int C_WARN = 0xFFFFB86B;

    private String date;
    private int startSec;
    private String pkg;

    private LinearLayout body;
    private TextView status;
    private HistoryStore.Session session;
    private int loadSeq;

    private int dp(float v) {
        return (int) TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v,
                getResources().getDisplayMetrics());
    }

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        requestWindowFeature(android.view.Window.FEATURE_NO_TITLE);
        getWindow().setStatusBarColor(C_BG);
        getWindow().setNavigationBarColor(C_BG);
        date = getIntent().getStringExtra("date");
        startSec = getIntent().getIntExtra("startSec", -1);
        pkg = getIntent().getStringExtra("pkg");
        if (pkg == null) pkg = "";
        setContentView(build());
        load();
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
                Toast.makeText(this, "导出失败，内容还在：\n"
                        + CsvExport.pending(this).getAbsolutePath(), Toast.LENGTH_LONG).show();
            }
        }
    }

    private View build() {
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(C_BG);
        root.setPadding(dp(16), dp(14), dp(16), dp(12));

        LinearLayout bar = new LinearLayout(this);
        bar.setOrientation(LinearLayout.HORIZONTAL);
        bar.setGravity(Gravity.CENTER_VERTICAL);
        TextView back = chip("返回", new View.OnClickListener() {
            @Override public void onClick(View v) { finish(); }
        });
        bar.addView(back);
        TextView title = tv("对局详情", 17, C_TEXT, true);
        LinearLayout.LayoutParams tp = new LinearLayout.LayoutParams(0,
                LinearLayout.LayoutParams.WRAP_CONTENT, 1);
        tp.leftMargin = dp(4);
        bar.addView(title, tp);
        bar.addView(chip("导出本局", new View.OnClickListener() {
            @Override public void onClick(View v) { export(); }
        }));
        root.addView(bar);

        status = tv("读取中…", 12, C_DIM, false);
        status.setPadding(0, dp(8), 0, dp(10));
        root.addView(status);

        ScrollView sv = new ScrollView(this);
        body = new LinearLayout(this);
        body.setOrientation(LinearLayout.VERTICAL);
        sv.addView(body);
        root.addView(sv, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, 0, 1));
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
        return t;
    }

    private LinearLayout card() {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(13), dp(12), dp(13), dp(12));
        GradientDrawable g = new GradientDrawable();
        g.setColor(C_CARD);
        g.setCornerRadius(dp(12));
        box.setBackground(g);
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        p.bottomMargin = dp(10);
        box.setLayoutParams(p);
        return box;
    }

    private void kv(LinearLayout box, String k, String v, int color) {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setPadding(0, dp(4), 0, dp(4));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0,
                LinearLayout.LayoutParams.WRAP_CONTENT, 1);
        row.addView(tv(k, 13, C_DIM, false), lp);
        row.addView(tv(v, 13, color, true));
        box.addView(row);
    }

    private void load() {
        final int seq = ++loadSeq;
        HistorySource.load(HistorySource.LANE_SESSION, this, date, date, new HistorySource.Callback() {
            @Override public void onLoaded(HistorySource.Result r) {
                // 过期回调（退出后再回来/重复 load）不能再碰界面
                if (seq != loadSeq) return;
                if (isFinishing()) return;
                if (Build.VERSION.SDK_INT >= 17 && isDestroyed()) return;
                if (r.error != null) {
                    Toast.makeText(SessionActivity.this, "读取失败：" + r.error, Toast.LENGTH_LONG).show();
                    return;
                }
                if (r.isPartial()) {
                    Toast.makeText(SessionActivity.this,
                            "部分历史文件读取失败，详情可能不完整：" + r.partial,
                            Toast.LENGTH_LONG).show();
                }
                for (HistoryStore.Session s : r.sessions) {
                    if (s.startSec == startSec && s.pkg.equals(pkg)) { session = s; break; }
                }
                render(r);
            }
        });
    }

    private void render(HistorySource.Result r) {
        body.removeAllViews();
        if (session == null) {
            status.setText("没找到这一局（可能已被 30 天清理）");
            return;
        }
        HistoryStore.Session s = session;
        status.setText(s.date + " · " + HistoryStore.shortPkg(s.pkg)
                + (r.collecting ? " · 采集运行中" : ""));

        LinearLayout head = card();
        head.addView(tv(s.startText + "–" + s.endText, 19, C_TEXT, true));
        TextView dur = tv("时长 " + s.durationSec + " 秒 · 有效样本 " + s.frames + " 条"
                + (s.offSeconds > 0 ? "（含大厅 " + s.offSeconds + " 秒）" : ""), 12, C_DIM, false);
        dur.setPadding(0, dp(4), 0, dp(8));
        head.addView(dur);
        // 1.8.7-C 采集完整率与采集异常：有效秒数 / 时长、缺失秒数，以及零帧/恢复/重启/改时。
        // 有效秒数用 s.coveredSec()（与完整率同一口径：按采样周期加权），不直接用 s.frames——
        // 那是样本行数，2 秒档会出现「有效 30/60 秒」但完整率 100% 的矛盾（与历史页同口径）。
        kv(head, "完整率", s.completenessPct() + "% · 有效 " + s.coveredSec() + "/" + s.durationSec
                + " 秒 · 缺失 " + s.missingSec + " 秒", s.missingSec > 0 ? C_WARN : C_TEXT);
        kv(head, "采集异常", HistoryStore.anomalyText(s),
                s.hasCollectionIssue() ? C_WARN : C_DIM);
        // 主口径是「对局」（排除局首 / 局尾大厅，大厅与结算统一算大厅）：低帧段与告警色都按它算，
        // 结算锁 30 帧不再把整局指标和颜色带偏。局中短掉档不是大厅，照常计入对局口径与低帧段。
        // 有大厅样本时另列「前台」口径（含整段前台），两套数字的差就是大厅那几秒。
        kv(head, "对局平均帧率", Math.round(s.avgFps) + " fps", C_TEXT);
        kv(head, "对局最低帧率", s.minFps + " fps", s.minFps < s.lowTh ? C_WARN : C_TEXT);
        if (s.offSeconds > 0) {
            kv(head, "前台平均帧率", Math.round(s.fgAvgFps) + " fps", C_TEXT);
            kv(head, "前台最低帧率", s.fgMinFps + " fps", C_TEXT);
            kv(head, "大厅时长", s.offSeconds + " 秒（局首 / 局尾，含结算）", C_DIM);
        }
        kv(head, "卡顿 / 掉帧", s.jank + " / " + s.dropped, C_TEXT);
        kv(head, "帧间隔 P95", s.maxIntervalP95 < 0 ? "--" : s.maxIntervalP95 + " ms", C_TEXT);
        kv(head, "低帧段", s.segments.size() + " 段 · " + s.lowSeconds() + " 秒",
                s.hasLow() ? C_WARN : C_ACCENT);
        if (s.shortLowCount > 0) {
            kv(head, "短时抖动", s.shortLowCount + " 次 · " + s.shortLowSeconds + " 秒", C_DIM);
        }
        body.addView(head);

        LinearLayout list = card();
        list.addView(tv("低帧段（对局口径：连续 ≥3 秒 < " + s.lowTh + " fps，按本局对局段水平换算"
                + (s.offSeconds > 0 ? "；局首/局尾大厅 " + s.offSeconds + " 秒已排除" : "") + "）", 12, C_DIM, false));
        if (s.segments.isEmpty()) {
            TextView ok = tv("这一局没有低帧段", 13, C_ACCENT, false);
            ok.setPadding(0, dp(8), 0, 0);
            list.addView(ok);
        } else {
            for (HistoryStore.Segment seg : s.segments) {
                LinearLayout row = new LinearLayout(this);
                row.setOrientation(LinearLayout.HORIZONTAL);
                row.setPadding(0, dp(7), 0, 0);
                LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0,
                        LinearLayout.LayoutParams.WRAP_CONTENT, 1);
                row.addView(tv(seg.startText + "–" + seg.endText, 14, C_TEXT, false), lp);
                row.addView(tv(seg.seconds() + "s", 13, C_WARN, false));
                LinearLayout.LayoutParams lp2 = new LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                lp2.leftMargin = dp(12);
                TextView low = tv("最低 " + seg.minFps, 12, C_DIM, false);
                row.addView(low, lp2);
                list.addView(row);
            }
        }
        body.addView(list);

        TextView hint = tv("点右上角「导出本局」可以只导出这一局的逐秒明细。", 12, C_DIM, false);
        hint.setPadding(dp(2), 0, 0, dp(8));
        body.addView(hint);
    }

    private void export() {
        if (session == null) {
            Toast.makeText(this, "还没读到这一局", Toast.LENGTH_SHORT).show();
            return;
        }
        final java.util.List<HistoryStore.Session> one = new java.util.ArrayList<HistoryStore.Session>();
        one.add(session);
        String name = HistoryStore.sessionName(session.date, session.pkg, session.startText);
        // 逐秒明细可能很长：在后台线程拼（startAsync 的 make() 跑在后台），别卡 UI
        CsvExport.startAsync(this, name, new CsvExport.Text() {
            @Override public String make() { return HistoryStore.detailCsv(one, false); }
        });
    }
}
