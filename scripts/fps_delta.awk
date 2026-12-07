# 由两次快照的帧数差与真实耗时算出出帧率，并做合法性过滤与钳制。
#
# 用法：awk -v d=<帧差> -v t=<耗时毫秒> -v hz=<刷新率> -f fps_delta.awk
# 输出：<fps> <note>，note 为 ok 或 clamp；输入不合理时不输出任何内容。

BEGIN {
    # dumpsys 本身有抖动，采样间隔不在这个区间就算脏数据
    if (t < 400 || t > 4000) exit 0

    fps = int(d * 1000 / t + 0.5)
    if (fps < 5 || fps > 180) exit 0

    note = "ok"
    if (hz > 0 && fps > hz) {
        fps = hz
        note = "clamp"
    }
    print fps, note
}
