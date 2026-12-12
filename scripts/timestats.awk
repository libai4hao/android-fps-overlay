# 从一次 `dumpsys SurfaceFlinger --timestats -dump` 快照里，取出目标应用的出帧图层。
#
# 用法：awk -v pkg=com.example.game -f timestats.awk < snapshot.txt
# 输出：每个匹配图层一行 ——
#   <图层id> <总帧数> <刷新率:帧数,...> <合并 averageFPS> <droppedFrames> <卡顿帧> <p2p> <d2p>
#       没有匹配到图层时不输出任何内容。
#   <卡顿帧> 是累计值：present2present 直方图里间隔超过 1.5 个实际帧周期的帧数，
#   算不出来时输出 `-`（不输出 0——0 表示"确实一帧没卡"）。
#   <p2p> / <d2p> 是 present2present / desired2present 两条累计直方图的稀疏编码：
#   只写非零桶，形如 `16:2692,33:22437,50:2191`，单位 ms；图层里没有这条直方图时输出 `-`。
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
# pkg 可以是空格分隔的多个包名（一台机器上想同时看两个游戏），逐个拼进同一个正则：
# 同一时刻只有一个在前台，剩下的靠帧差（select_layer.awk）筛掉不出帧的旧图层。
BEGIN {
    if (pkg == "") {
        pkg_re = "^$"
    } else {
        n = split(pkg, arr, " ")
        pat = ""
        for (i = 1; i <= n; i++) {
            if (arr[i] == "") continue
            p = arr[i]
            gsub(/\./, "\\.", p)
            if (pat != "") pat = pat "|"
            pat = pat p
        }
        if (pat == "") pkg_re = "^$"
        else pkg_re = "(^|[^A-Za-z0-9_.])(" pat ")(/|\\]|$)"
    }
}

# 把 `0ms=0 1ms=0 16ms=2692 ...` 里的非零桶并进累计表 H[id,kind,bucket]。
# 不能像早期版本那样"后一块覆盖前一块"：同一图层会按刷新率切块（120Hz 一块、60Hz 一块），
# 直方图也是每块一份。真机上最后一块往往是个几乎不出帧的 60Hz 块（4 帧），
# 覆盖上去就成了永远不变的 4 个桶，P95 一直在 - 上——2026-12-10 真机遇到。
# 帧数本来就是逐块累加的，直方图必须同样累加，才能和帧数对得上。
function add_hist(s, id, kind,   n, i, kv, x, ms) {
    n = split(s, kv, " ")
    for (i = 1; i <= n; i++) {
        split(kv[i], x, "=")
        if (x[2] + 0 > 0) {
            ms = x[1]
            sub(/ms$/, "", ms)
            H[id, kind, ms + 0] += x[2] + 0
        }
    }
}

# 反过来把一张累加表拼成按桶升序的稀疏串；一个桶都没有时返回 -
function hist_str(id, kind,   key, parts, arr, n, i, j, t, out) {
    n = 0
    for (key in H) {
        split(key, parts, SUBSEP)
        if (parts[1] == id && parts[2] == kind) arr[n++] = parts[3] + 0
    }
    if (n == 0) return "-"
    for (i = 1; i < n; i++) {
        t = arr[i]; j = i - 1
        while (j >= 0 && arr[j] > t) { arr[j + 1] = arr[j]; j-- }
        arr[j + 1] = t
    }
    out = ""
    for (i = 0; i < n; i++) out = out (out == "" ? "" : ",") arr[i] ":" H[id, kind, arr[i]]
    return out
}

/^displayRefreshRate = / { hz = $3; in_layer = 0; hist_want = ""; next }

/^layerName = / {
    # 上一条图层的统计到这里就结束了，哪怕它没走到 averageFPS（部分 ROM 的裁剪输出）
    in_layer = ($0 ~ pkg_re && index($0, "SurfaceView") > 0)
    hist_want = ""
    if (in_layer) {
        layer_id = $0
        sub(/.*#/, "", layer_id)
    }
    next
}

in_layer && /^totalFrames = / {
    block_frames = $3
    frames[layer_id] += block_frames
    # 同一刷新率可能有多块（renderRate / gameMode 不同各成一块），必须按刷新率合并：
    # 不合并的话 "120:1588,60:48,120:30" 里有两个 120，fps_delta.awk 按刷新率建索引时
    # 后一块覆盖前一块，只有 60Hz 在涨也会被判成 120Hz 有新增帧。
    # 没有 displayRefreshRate 的老 ROM 记成 0：不处理会拼出 ":1000" 这种空 key 的分桶，
    # 下游按 ":" 切出来的刷新率是空串，既和 0 分不开，串本身也不自解释
    h = (hz == "" ? 0 : hz)
    if (!((layer_id, h) in hzf)) hz_order[layer_id] = hz_order[layer_id] (hz_order[layer_id] != "" ? " " : "") h
    hzf[layer_id, h] += block_frames
}

in_layer && /^droppedFrames = / { dropped[layer_id] += $3 }

# jankyFrames 不读：ColorOS + Vulkan 的游戏层这一项恒为 0，卡顿帧改由 present2present
# 直方图自算（见文件末尾 END 段）。

# averageFPS 之后是这个图层的几条直方图。旧实现在这里把 in_layer 置 0，直方图就再也读不到；
# 改成记一个"本层计数已收完"的标志，in_layer 留到下一个 layerName / displayRefreshRate。
in_layer && /^averageFPS = / {
    # averageFPS 只对该块有效，按帧数加权才是合并后的平均值
    if ($3 > 0) {
        avg_frames[layer_id] += block_frames
        avg_time[layer_id] += block_frames / $3
    }
    counted = 1
}

in_layer && /^present2present histogram is as below:/ { hist_want = "p2p"; next }
in_layer && /^desired2present histogram is as below:/ { hist_want = "d2p"; next }

# 直方图主体紧跟标题行，一行 80 个 `桶ms=计数`
in_layer && hist_want != "" && /^[0-9]+ms=/ {
    add_hist($0, layer_id, hist_want)
    hist_want = ""
}

END {
    for (id in frames) {
        nb = split(hz_order[id], hs, " ")
        b = ""
        for (k = 1; k <= nb; k++) b = b (b != "" ? "," : "") hs[k] ":" hzf[id, hs[k]]
        avg = (avg_time[id] ? sprintf("%.1f", avg_frames[id] / avg_time[id]) : "-")
        # 卡顿帧：帧间隔超过 1.5 个"实际帧周期"的帧数（累计值，供下游按拍相减）。
        # 不用 SF 的 jankyFrames：ColorOS + Vulkan 的游戏 SurfaceView 层它恒为 0
        # （totalTimelineFrames = 0），拿它算出来的卡顿率永远是 0.0%（2026-12-12 真机）。
        # 也不拿刷新率当基准：60Hz 屏上游戏自己锁 30 帧时，每帧都是 33ms，
        # 按"1.5×刷新周期"会把整局都算成卡顿。基准必须是这一层实际在跑的帧周期。
        j = "-"
        nk2 = 0
        for (key in H) {
            split(key, kp, SUBSEP)
            if (kp[1] == id && kp[2] == "p2p") nk2++
        }
        if (nk2 > 0) {
            base = 0
            if (avg != "-" && avg + 0 > 0) base = 1000 / (avg + 0)
            else if (nb > 0) base = 1000 / (hs[1] + 0)
            if (base > 0) {
                thr = 1.5 * base
                j = 0
                for (key in H) {
                    split(key, kp, SUBSEP)
                    if (kp[1] == id && kp[2] == "p2p" && kp[3] + 0 > thr) j += H[key]
                }
            }
        }
        print id, frames[id], b, avg, dropped[id] + 0, j, hist_str(id, "p2p"), hist_str(id, "d2p")
    }
}
