# 从一次 `dumpsys SurfaceFlinger --timestats -dump` 快照里，取出目标应用的出帧图层计数。
#
# 用法：awk -v pkg=com.example.game -f timestats.awk < snapshot.txt
# 输出：<totalFrames> <displayRefreshRate> <averageFPS> <droppedFrames>
#       没有匹配到图层时不输出任何内容。
#
# 只认带 SurfaceView 的层：窗口层只在 UI 变化时出帧，拿它算会把数字拉得很低。
#
# 局限：全局段（config / statsStart / totalP2PTime 等，出现在第一个 layerName 之前）不受影响；
# 但若未来 dump 在图层块之后再出现不带 layerName 前缀的全局 totalFrames 行，且最后一层恰好匹配，
# 该行会被误并入本层计数。

/^layerName = / {
    in_layer = (index($0, pkg) > 0 && index($0, "SurfaceView") > 0)
    next
}

in_layer && /^totalFrames = / {
    split($0, a, "= ")
    total_frames = a[length(a)]
}

in_layer && /^displayRefreshRate = / {
    split($0, a, "= ")
    hz = a[length(a)]
    sub(/[^0-9].*$/, "", hz)
}

in_layer && /^averageFPS = / {
    split($0, a, "= ")
    avg = a[length(a)]
}

in_layer && /^droppedFrames = / {
    split($0, a, "= ")
    dr = a[length(a)]
}

END {
    if (total_frames != "") print total_frames, (hz == "" ? 0 : hz), (avg == "" ? "-" : avg), (dr == "" ? "-" : dr)
}
