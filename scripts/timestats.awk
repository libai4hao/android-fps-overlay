# 从一次 `dumpsys SurfaceFlinger --timestats -dump` 快照里，取出目标应用的出帧图层计数。
#
# 用法：awk -v pkg=com.example.game -f timestats.awk < snapshot.txt
# 输出：<totalFrames> <displayRefreshRate> <averageFPS> <droppedFrames>
#       没有匹配到图层时不输出任何内容。
#
# 只认带 SurfaceView 的层：窗口层只在 UI 变化时出帧，拿它算会把数字拉得很低。

/^layerName = / {
    inb = (index($0, pkg) > 0 && index($0, "SurfaceView") > 0)
    next
}

inb && /^totalFrames = / {
    split($0, a, "= ")
    tf = a[length(a)]
}

inb && /^displayRefreshRate = / {
    split($0, a, "= ")
    hz = a[length(a)]
    sub(/[^0-9].*$/, "", hz)
}

inb && /^averageFPS = / {
    split($0, a, "= ")
    avg = a[length(a)]
}

inb && /^droppedFrames = / {
    split($0, a, "= ")
    dr = a[length(a)]
}

END {
    if (tf != "") print tf, (hz == "" ? 0 : hz), (avg == "" ? "-" : avg), (dr == "" ? "-" : dr)
}
