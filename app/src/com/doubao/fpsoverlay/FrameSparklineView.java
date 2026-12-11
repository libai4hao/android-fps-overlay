package com.doubao.fpsoverlay;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.DashPathEffect;
import android.graphics.Paint;
import android.view.View;

/**
 * 最近 40 拍的帧率折线（1 秒一拍 ≈ 40 秒）。只有 Canvas 画线，不引图表库：
 * 整套浮层的依赖一直是零，这个 View 也就一百行。
 *
 * 几个刻意的取舍：
 * <ul>
 *   <li>不做坐标轴与文字：浮层尺寸只有 140×36dp，刻度放上去就没地方画线了，</li>
 *   <li>顶部虚线就是目标刷新率（本拍读到的 hz），线到顶＝满帧，</li>
 *   <li>按段着色而不是整条变色：同一屏里能同时看到"刚才卡了一下、现在恢复了"，</li>
 *   <li>点少时不居中、不拉伸，始终从左边长出来（横轴一格 = 1 拍，和 CSV 的秒对齐）。</li>
 * </ul>
 */
public class FrameSparklineView extends View {

    /** 与浮层第二行同一套配色：绿=流畅、琥珀=轻微波动、红=明显掉帧 */
    private static final int C_GOOD = 0xFF8CFFA8;
    private static final int C_WARN = 0xFFFFD166;
    private static final int C_BAD = 0xFFFF8A80;

    /** 保留最近 40 拍 */
    private static final int CAPACITY = 40;

    private final float[] fps = new float[CAPACITY];
    private int count = 0;
    /** 本帧的目标刷新率，只用它画参考线与算"满帧比例" */
    private float targetHz = 60f;

    private final Paint line = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint grid = new Paint(Paint.ANTI_ALIAS_FLAG);

    public FrameSparklineView(Context c) {
        super(c);
        line.setStyle(Paint.Style.STROKE);
        line.setStrokeCap(Paint.Cap.ROUND);
        line.setStrokeWidth(dp(2));
        grid.setStyle(Paint.Style.STROKE);
        grid.setStrokeWidth(1f);
        grid.setColor(0x33FFFFFF);
        // 虚线：和实线折线区分开，不抢视线。不设 PathEffect 的话画出来是实线。
        grid.setPathEffect(new DashPathEffect(new float[]{dp(3), dp(3)}, 0));
    }

    private float dp(float v) {
        return v * getResources().getDisplayMetrics().density;
    }

    /** 每来一份新读数推一个点；hz 只用来定纵轴上限与参考线 */
    public void pushSample(float sampleFps, float hz) {
        if (hz > 0) targetHz = hz;
        if (count < CAPACITY) {
            fps[count++] = sampleFps;
        } else {
            System.arraycopy(fps, 1, fps, 0, CAPACITY - 1);
            fps[CAPACITY - 1] = sampleFps;
        }
        invalidate();
    }

    @Override
    protected void onDraw(Canvas canvas) {
        super.onDraw(canvas);
        int w = getWidth();
        int h = getHeight();
        if (w <= 0 || h <= 0 || count < 2) return;

        float top = h * 0.12f;
        float bottom = h;
        canvas.drawLine(0, top, w, top, grid);

        // 纵轴上限取 max(目标刷新率, 60)：hz 缺失（老脚本 / 刚换层）时按 60 兜底，
        // 免得一条 0 值把线压成贴在底边的一条直线
        float scale = Math.max(targetHz, 60f);
        // 横轴按整个宽度切成 CAPACITY-1 格：滚起来时线不会因为"点多点少"左右跳
        float step = (float) w / (CAPACITY - 1);

        for (int i = 1; i < count; i++) {
            float prev = fps[i - 1];
            float cur = fps[i];
            float ratio = targetHz > 0 ? cur / targetHz : 1f;
            line.setColor(ratio >= 0.90f ? C_GOOD : (ratio >= 0.70f ? C_WARN : C_BAD));
            float x1 = (i - 1) * step;
            float x2 = i * step;
            float y1 = bottom - (Math.min(prev, scale) / scale) * (bottom - top);
            float y2 = bottom - (Math.min(cur, scale) / scale) * (bottom - top);
            canvas.drawLine(x1, y1, x2, y2, line);
        }
    }
}
