# 从一次 `dumpsys SurfaceFlinger --timestats -dump` 快照里，取出目标应用的出帧图层。
#
# 用法：awk -v pkg=com.example.game -f timestats.awk < snapshot.txt
# 输出：每个匹配图层一行 —— <图层id> <总帧数> <刷新率:帧数,...> <合并 averageFPS> <droppedFrames>
#       没有匹配到图层时不输出任何内容。
#
# 这里只负责"把每个图层的计数抠干净"，不决定用哪个图层：同一个包可能有多个 SurfaceView
# （Activity 重建、分屏、旧实例残留、ROM 保留已销毁图层的统计），要按两次快照的差值才能
# 判断哪个还在出帧，见 scripts/select_layer.awk。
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

# 包名按边界匹配：图层名是 SurfaceView[pkg/Activity]#id，pkg 后面必须紧跟 / 或 ]，
# 前面不能是标识符字符。子串匹配会让 com.example.game 命中 com.example.game.beta，
# 同机装了相似包名的应用时就会采到别人家的 SurfaceView。
BEGIN {
    if (pkg == "") {
        pkg_re = "^$"
    } else {
        p = pkg
        gsub(/\./, "\\.", p)
        pkg_re = "(^|[^A-Za-z0-9_.])" p "(/|\\]|$)"
    }
}

/^displayRefreshRate = / { hz = $3; in_layer = 0; next }

/^layerName = / {
    in_layer = ($0 ~ pkg_re && index($0, "SurfaceView") > 0)
    if (in_layer) {
        layer_id = $0
        sub(/.*#/, "", layer_id)
    }
    next
}

in_layer && /^totalFrames = / {
    block_frames = $3
    frames[layer_id] += block_frames
    buckets[layer_id] = buckets[layer_id] (buckets[layer_id] ? "," : "") hz ":" block_frames
}

in_layer && /^droppedFrames = / { dropped[layer_id] += $3 }

in_layer && /^averageFPS = / {
    # averageFPS 只对该块有效，按帧数加权才是合并后的平均值
    if ($3 > 0) {
        avg_frames[layer_id] += block_frames
        avg_time[layer_id] += block_frames / $3
    }
    in_layer = 0
}

END {
    for (id in frames) {
        avg = (avg_time[id] ? sprintf("%.1f", avg_frames[id] / avg_time[id]) : "-")
        print id, frames[id], buckets[id], avg, dropped[id] + 0
    }
}
