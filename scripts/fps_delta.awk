# 由两次快照的帧数差与真实耗时算出出帧率，并做合法性过滤与钳制。
#
# 用法：awk -v d=<帧差> -v t=<耗时毫秒> [-v hz=<刷新率>] \
#           [-v pb="120:1588,60:48" -v cb="120:1600,60:48"] -f fps_delta.awk
# 输出：<fps> <note> <hz>，note 为 ok / clamp / stall；输入不合理时不输出任何内容。
#
# 给了前后两次分桶（pb/cb）时，hz 取"本窗口内有新增帧的最高刷新率"：帧数没变的高刷桶
# 说明这段时间其实跑在低刷上，不能拿它钳制读数。0–4 帧记为 stall（画面卡住/掉到个位数）。

BEGIN {
    if (cb != "") {
        m = split(pb, p, ",")
        for (i = 1; i <= m; i++) {
            split(p[i], x, ":")
            old[x[1]] = x[2]
        }
        hz = 0
        m = split(cb, c, ",")
        for (i = 1; i <= m; i++) {
            split(c[i], x, ":")
            if (x[2] + 0 > old[x[1]] + 0 && x[1] + 0 > hz) hz = x[1] + 0
        }
    }

    # dumpsys 本身有抖动，采样间隔不在这个区间就算脏数据
    if (t < 400 || t > 4000) exit 0

    fps = int(d * 1000 / t + 0.5)
    if (d < 0 || fps > 180) exit 0

    note = (fps < 5 ? "stall" : "ok")
    if (hz > 0 && fps > hz) {
        fps = hz
        note = "clamp"
    }
    print fps, note, hz + 0
}
