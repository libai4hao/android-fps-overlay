package com.libai4hao.fpsoverlay;

/**
 * 读线程产出的不可变样本：主线程拿到它只做两件事——判 pos 变更、按 fps 刷字。
 * 不 import android.*，普通 JVM 可直接单测（tests/java）。
 */
final class OverlaySample {

    final long at;          // 产出这份样本的时刻（单调毫秒，与 cmdAt 同一口径）
    final String pos;       // pos.txt 的内容，null 表示读不到
    final int fps;          // >= 0 有效；-1 表示该隐藏
    final int hz;           // 本窗口内有新增帧的最高刷新率，0 表示没拿到
    final String ft;        // 帧间隔 P95（"16.0" 这种），null 表示这一拍没有有效窗口
    final String jank;      // 卡顿占比（"1.2"），null 表示没有数据
    final String temp;      // 温度（"41"），null 表示没有数据
    final String tempSrc;   // 温度来源：BAT / SOC / CPU，null 表示老脚本（按电池显示）
    final String mode;      // mode.txt 的内容（minimal / standard / chart），null 读不到时按极简
    final String path;      // 读数来源文件
    final long age;         // 采样时该文件已多久没更新
    final long stamp;       // 读数文件的 mtime，一份文件 = 一拍；0 表示没有读数
    final String why;       // 隐藏原因

    OverlaySample(long at, String pos, int fps, int hz, String ft, String jank, String temp, String tempSrc,
                  String mode, String path, long age, long stamp, String why) {
        this.at = at; this.pos = pos; this.fps = fps; this.hz = hz;
        this.ft = ft; this.jank = jank; this.temp = temp; this.tempSrc = tempSrc; this.mode = mode;
        this.path = path; this.age = age; this.stamp = stamp; this.why = why;
    }

    boolean sameAs(OverlaySample o) {
        if (o == null) return false;
        return fps == o.fps && hz == o.hz && eq(pos, o.pos) && eq(path, o.path) && eq(why, o.why)
                && eq(ft, o.ft) && eq(jank, o.jank) && eq(temp, o.temp) && eq(tempSrc, o.tempSrc)
                && eq(mode, o.mode);
    }

    /**
     * 1.8.7 样本驱动刷新：这份样本是否值得立刻唤醒主线程。
     * 除了展示字段变化，还要认"读数文件 mtime 换了"——数值稳定时（满帧、jank 恒 0）
     * 图表档靠新 stamp 推点，只比 sameAs 会把折线冻住。隐藏原因只看"有无"：
     * 过期原因的文案里带 age，每拍都不同，不能当成新事件。
     */
    boolean isNewerThan(OverlaySample o) {
        if (o == null) return true;
        if (stamp != o.stamp) return true;
        boolean sameShown = fps == o.fps && hz == o.hz && eq(pos, o.pos) && eq(path, o.path)
                && eq(ft, o.ft) && eq(jank, o.jank) && eq(temp, o.temp) && eq(tempSrc, o.tempSrc)
                && eq(mode, o.mode);
        return !sameShown || (why == null) != (o.why == null);
    }

    private static boolean eq(String a, String b) { return a == null ? b == null : a.equals(b); }
}