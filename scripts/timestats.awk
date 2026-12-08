# 从一次 `dumpsys SurfaceFlinger --timestats -dump` 快照里，取出目标应用的出帧图层计数。
#
# 用法：awk -v pkg=com.example.game -f timestats.awk < snapshot.txt
# 输出：<图层id> <总帧数> <刷新率:帧数,...> <合并 averageFPS> <droppedFrames>
#       没有匹配到图层时不输出任何内容。
#
# 同一图层的统计会按刷新率切成多块（120Hz / 60Hz 各一块），帧数必须逐块累加：只看最后
# 一块的话，一旦出现 60Hz 块读数就停在那里，回到 120Hz 也不再增长。
#
# 只认带 SurfaceView 的层：窗口层只在 UI 变化时出帧，拿它算会把数字拉得很低。
#
# 局限：全局段（config / statsStart / totalP2PTime 等，出现在第一个 layerName 之前）
# 里若出现 displayRefreshRate，会被先记成"当前刷新率"；随后的 layerName 会重置匹配状态，
# 且只有命中图层的 totalFrames 才计数，所以不影响结果。但若未来 dump 在图层块之后再出现
# 不带 layerName 前缀、却带 totalFrames 的行，且紧跟匹配图层，该行会被误并入本层计数。
{ sub(/\r$/, "") }

/^displayRefreshRate = / { hz = $3; on = 0; next }

/^layerName = / {
    on = (index($0, pkg) > 0 && index($0, "SurfaceView") > 0)
    if (on) {
        id = $0
        sub(/.*#/, "", id)
    }
    next
}

on && /^totalFrames = / {
    cur = $3
    n[id] += cur
    b[id] = b[id] (b[id] ? "," : "") hz ":" cur
}

on && /^droppedFrames = / { dr[id] += $3 }

on && /^averageFPS = / {
    # averageFPS 只对该块有效，按帧数加权才是合并后的平均值
    if ($3 > 0) {
        f[id] += cur
        s[id] += cur / $3
    }
    on = 0
}

END {
    for (i in n) {
        if (n[i] > best) {
            best = n[i]
            k = i
        }
    }
    if (best) print k, best, b[k], (s[k] ? sprintf("%.1f", f[k] / s[k]) : "-"), dr[k] + 0
}
