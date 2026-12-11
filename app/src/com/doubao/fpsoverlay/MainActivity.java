package com.doubao.fpsoverlay;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.os.Build;
import android.os.Bundle;
import android.util.Log;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.Window;
import android.view.WindowManager;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;

import java.io.File;

/**
 * 位置选择器：两列按钮，选完即关，位置写入 files/pos.txt 由 OverlayService 读取。
 * 带 silent extra 启动时只拉起服务、不显示界面（供守护脚本调用）。
 */
public class MainActivity extends Activity {

    private static final String TAG = "FpsOverlay";

    private int dp(float v) {
        return (int) TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics());
    }

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        Intent it = getIntent();
        // 命令入口（给设备侧脚本用）：am start -n pkg/.MainActivity --es pos off
        // 效果与用户点一下按钮完全一致——写 pos.txt 再显式送给服务。
        // 为什么不直接 am start-foreground-service：Service 是 exported=false，adb shell（uid 2000）
        // 发不进命令（Error: Requires permission not exported from uid 2000），而把 Service 导出
        // 等于允许任意应用启停浮层。Activity 本来就是 launcher 入口（exported=true），
        // 顺带还能解冻被 ROM 冻住的进程。放在 silent 之前：命令模式不需要界面。
        String cmd = it == null ? null : it.getStringExtra("pos");
        if (cmd != null) {
            boolean saved = writePos(cmd);
            startForegroundService(new Intent(this, OverlayService.class).putExtra("pos", cmd));
            if (!saved) Log.w(TAG, "命令模式下 pos.txt 没写成功：" + cmd + "（本轮仍按命令执行）");
            finish();
            return;
        }
        if (it != null && it.getBooleanExtra("silent", false)) {
            startSvc();
            finish();
            return;
        }
        // Android 13+ 通知是运行时权限。只影响通知栏那条常驻通知，前台服务与浮层不受影响：
        // 被拒也照常 startForeground，绝不因此停服务。
        if (Build.VERSION.SDK_INT >= 33 &&
                checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, 1);
        }
        Window w = getWindow();
        w.setBackgroundDrawableResource(android.R.color.transparent);
        w.addFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND);
        WindowManager.LayoutParams wa = w.getAttributes();
        wa.dimAmount = 0.45f;
        w.setAttributes(wa);

        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(16), dp(14), dp(16), dp(16));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(0xF21C1C1E);
        bg.setCornerRadius(dp(16));
        box.setBackground(bg);

        TextView title = new TextView(this);
        title.setText("帧率浮层");
        title.setTextColor(Color.WHITE);
        title.setTextSize(16);
        title.setGravity(Gravity.CENTER);
        title.setIncludeFontPadding(false);
        title.setPadding(0, 0, 0, dp(4));
        box.addView(title);

        TextView tip = new TextView(this);
        tip.setText("选位置");
        tip.setTextColor(Color.parseColor("#9A9A9A"));
        tip.setTextSize(11);
        tip.setGravity(Gravity.CENTER);
        tip.setIncludeFontPadding(false);
        tip.setPadding(0, 0, 0, dp(10));
        box.addView(tip);

        String[][] items = new String[][]{
                {"左上角", "top_left"},
                {"右上角", "top_right"},
                {"左下角", "bottom_left"},
                {"右下角", "bottom_right"},
                {"顶部居中", "top_center"},
                {"右侧居中", "mid_right"}
        };
        LinearLayout grid = new LinearLayout(this);
        grid.setOrientation(LinearLayout.VERTICAL);
        LinearLayout row = null;
        for (int i = 0; i < items.length; i++) {
            if (i % 2 == 0) {
                row = new LinearLayout(this);
                row.setOrientation(LinearLayout.HORIZONTAL);
                row.setGravity(Gravity.CENTER);
                grid.addView(row);
            }
            row.addView(btn(items[i][0], items[i][1], false));
        }
        box.addView(grid);
        box.addView(btn("关闭浮层", "off", true));

        // 居中小卡片，避免整屏变暗后仍盖住全部画面
        android.widget.FrameLayout frame = new android.widget.FrameLayout(this);
        android.widget.FrameLayout.LayoutParams flp = new android.widget.FrameLayout.LayoutParams(
                dp(250),
                android.widget.FrameLayout.LayoutParams.WRAP_CONTENT);
        flp.gravity = Gravity.CENTER;
        box.setLayoutParams(flp);
        frame.addView(box);
        setContentView(frame);
    }

    private View btn(final String label, final String pos, boolean danger) {
        TextView t = new TextView(this);
        t.setText(label);
        t.setTextSize(14);
        t.setTextColor(danger ? Color.parseColor("#FF7B72") : Color.WHITE);
        t.setGravity(Gravity.CENTER);
        t.setIncludeFontPadding(false);
        t.setPadding(0, dp(11), 0, dp(11));
        GradientDrawable g = new GradientDrawable();
        g.setColor(danger ? 0x2AFF7B72 : 0x22FFFFFF);
        g.setCornerRadius(dp(10));
        t.setBackground(g);
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(dp(112), LinearLayout.LayoutParams.WRAP_CONTENT);
        p.topMargin = dp(6);
        t.setLayoutParams(p);
        t.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) {
                boolean saved = writePos(pos);
                // 直接把命令送给服务：不再指望它去轮询 pos.txt
                startForegroundService(new Intent(MainActivity.this, OverlayService.class).putExtra("pos", pos));
                // 落盘失败不能静默：关闭命令会立刻生效，但磁盘上还是旧位置，看护脚本按旧位置
                // 可能把浮层重新拉起来。至少要让用户知道"这次选择重启后不保留"。
                if (!saved) {
                    Toast.makeText(MainActivity.this,
                            "位置没能保存（重启后可能失效），浮层本轮仍会按这次选择切换",
                            Toast.LENGTH_LONG).show();
                }
                finish();
            }
        });
        return t;
    }

    /**
     * 写 pos.txt，返回是否真的落盘成功。
     * 旧实现拿 getExternalFilesDir() 当唯一目录、异常全部吞掉：目录返回 null 就直接 return，
     * 写失败也不告诉任何人——服务按命令关掉了，磁盘上却还是旧位置。
     * 落盘本身（临时文件 + fsync + 改名 + 覆盖失败重试）抽到 {@link PosFile}，与 UI 无关，
     * 三条失败路径都在 tests/java 里跑过。
     */
    private boolean writePos(String pos) {
        File d = OverlayService.dataDir(this);
        PosFile.Result r = PosFile.save(d, pos);
        if (r == PosFile.Result.DIR_UNUSABLE) {
            Log.w(TAG, "pos.txt 目录不可用：" + d);
            return false;
        }
        if (r == PosFile.Result.RENAME_FAILED) {
            Log.w(TAG, "pos.txt 改名失败，目录：" + d);
            return false;
        }
        if (r == PosFile.Result.WRITE_FAILED) {
            Log.w(TAG, "写 pos.txt 失败，目录：" + d);
            return false;
        }
        return true;
    }

    private void startSvc() {
        startForegroundService(new Intent(this, OverlayService.class));
    }
}
