# 解析一次 `dumpsys SurfaceFlinger --timestats -dump` 快照，并直接从候选图层里挑出"正在出帧"的那一层。
#
# 用法：awk -v pkg=<目标包名，可空格分隔多个> [-v prev=<上一拍快照文件>] [-v last=<上次选中的图层id>] \
#           [-v snapout=<本拍快照写出文件>] -f timestats_select.awk < snapshot.txt
# 输出：选中图层一行（十列，字段含义与 select_layer 一致）：
#   <图层id> <总帧数> <刷新率:帧数,...> <合并 averageFPS> <droppedFrames> <帧差|-> <该图层上一拍的分桶|->
#   <上一拍 dropped|-> <p2p 直方图|-> <d2p 直方图|->
#   没有候选图层时不输出任何内容。
# 1.8.10 管道模式：fpsd.sh 把 dump 直接管道进本脚本，在 dump 结束后补一行 `__end <rc> <uptime秒>`。
# 若输入里有这一行，在 END 最前面原样输出 `__end <rc> <结束毫秒>`（供 shell 解析退出码与结束时刻）；
# 没有这一行的文件输入行为完全不变（fixture 单测不受影响）。
# 同时把本拍所有候选图层（每层一行，七列，格式同旧 timestats.awk）写到 snapout，供下一拍做基线；
# snapout 为空时不写文件。
#
# 1.8.7-B：原来 timestats.awk 与 select_layer.awk 分两次 awk 进程，中间还要把快照落盘再读回；
# 这里合并成一次解析：解析完直接按上一拍快照（BEGIN 读入）排序选层，只把结果写 snapshot，
# 每拍省 2 次 fork 与一次中间文件读写。解析与选层规则逐条照搬，输出字段保持完全一致。
#
# 解析口径（原 timestats.awk）：
#   只认带 SurfaceView 的层：窗口层只在 UI 变化时出帧，拿它算会把数字拉得很低。
#   同一图层的统计会按刷新率切成多块（120Hz / 60Hz 各一块），帧数和直方图必须逐块累加，
#   不能只看最后一块（真机上最后一块往往是几乎不出帧的 60Hz 块）。
#   p2p / d2p 是累计直方图的稀疏编码（只写非零桶），没有这条直方图时输出 `-`。
#   包名按边界匹配，pkg 后面必须紧跟 / 或 ]，前面不能是标识符字符，避免命中相似包名。
#
# 选层口径（原 select_layer.awk）：
#   同一个包可能同时存在多个 SurfaceView（Activity 重建、分屏、旧实例残留），旧实例累计帧数
#   可能高达几万但早就不出帧，按"帧数最多"选就会锁死在死数字上。这里按"这一拍还在长"排序：
#   帧差 > 0 的 > 上一拍没有的（新图层，基线待建）> 帧差为 0 的；同档再比帧差、累计帧数，
#   最后回退到上次选中的图层，避免两拍之间来回跳。
#   帧差为 - 表示上一拍快照里没有这个图层（新出现、或计数器被 -clear 重置），调用方只重建基线、
#   不出读数，否则会把几十秒的累计帧当成 1 秒的量。
#   第 7/8 列是"选中的这个图层"在上一拍的分桶串与 dropped，不是上一拍选中的那个图层；
#   第 6 列为 - 时第 7、8 列也是 -。
#   卡顿帧不在这里算：卡顿必须先对两拍直方图求差、再对这一秒的增量套阈值（1.7.9 修），
#   见 scripts/hist_stats.awk。
#
# 局限：全局段（config / statsStart / totalP2PTime 等，出现在第一个 layerName 之前）
# 里若出现 displayRefreshRate，会被先记成"当前刷新率"；随后的 layerName 会重置匹配状态，
# 且只有命中图层的 totalFrames 才计数，所以不影响结果。但若未来 dump 在图层块之后再出现
# 不带 layerName 前缀、却带 totalFrames 的行，且紧跟匹配图层，该行会被误并入本层计数。
# 管道结束标记：必须先于预过滤识别（否则 !in_layer 时以 '_' 开头的行会被跳过），在 END 原样输出给 shell。
# $3 是 /proc/uptime 的秒串（如 12345.678），字符串拆整数/小数后换算毫秒，不依赖 %f 的浮点精度。
/^__end / {
    end_rc = $2
    split($3, _eu, ".")
    end_ms = _eu[1] * 1000 + substr(_eu[2] "000", 1, 3)
    has_end = 1
    next
}
{ sub(/\r$/, "") }
# 1.8.10 预过滤：非图层块里只有 displayRefreshRate / layerName 两类行（均以 d / l 开头）会影响状态，
# 其余行（约 1MB dump 的绝大多数）直接跳过。layer 块内（in_layer=1）不过滤。
!in_layer && !/^[ld]/ { next }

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

    # 上一拍快照（每行 `<id> <frames> <buckets> <avg> <dropped> <p2p> <d2p>`）
    if (prev != "") {
        while ((getline pline < prev) > 0) {
            np = split(pline, pf, " ")
            if (np >= 2) {
                prev_frames[pf[1]] = pf[2] + 0
                if (np >= 3) { prev_buckets[pf[1]] = pf[3] }
                # 老 ROM 没有这些字段时是 -，"+ 0" 会把它变成 0（"确实没丢帧"），要跳过
                if (np >= 5 && pf[5] != "-") { prev_dropped[pf[1]] = pf[5] + 0 }
            }
        }
        close(prev)
    }

    # 本拍快照输出文件先清空：哪怕这一拍没有候选图层，调用方看文件为空也知道是"没图层"
    if (snapout != "") printf "" > snapout
}

# 把 `0ms=0 1ms=0 16ms=2692 ...` 里的非零桶并进累计表 H[id,kind,bucket]。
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

# 把一张累加表拼成按桶升序的稀疏串；一个桶都没有时返回 -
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
    # 不合并的话 "120:1588,60:48,120:30" 里有两个 120，下游按刷新率建索引时后一块覆盖前一块，
    # 只有 60Hz 在涨也会被判成 120Hz 有新增帧。
    # 没有 displayRefreshRate 的老 ROM 记成 0：不处理会拼出 ":1000" 这种空 key 的分桶。
    h = (hz == "" ? 0 : hz)
    if (!((layer_id, h) in hzf)) hz_order[layer_id] = hz_order[layer_id] (hz_order[layer_id] != "" ? " " : "") h
    hzf[layer_id, h] += block_frames
}

in_layer && /^droppedFrames = / { dropped[layer_id] += $3 }

# jankyFrames 不读：ColorOS + Vulkan 的游戏层这一项恒为 0，卡顿帧改由 present2present
# 直方图自算（见 scripts/hist_stats.awk）。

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
    if (has_end) print "__end", end_rc, end_ms
    # 1) 生成候选快照（顺序照搬原 timestats.awk 的 for (id in frames)），存下选层所需字段
    nc = 0
    for (id in frames) {
        nb = split(hz_order[id], hs, " ")
        b = ""
        for (k = 1; k <= nb; k++) b = b (b != "" ? "," : "") hs[k] ":" hzf[id, hs[k]]
        avg = (avg_time[id] ? sprintf("%.1f", avg_frames[id] / avg_time[id]) : "-")
        p_s = hist_str(id, "p2p")
        d_s = hist_str(id, "d2p")
        nc++
        cand_id[nc] = id
        c_buckets[id] = b
        c_avg[id] = avg
        c_dropped[id] = dropped[id] + 0
        c_p2p[id] = p_s
        c_d2p[id] = d_s
        if (snapout != "") print id, frames[id], b, avg, dropped[id] + 0, p_s, d_s > snapout
    }

    # 2) 选层：排序规则与原 select_layer.awk 完全一致
    best_id = ""
    for (ci = 1; ci <= nc; ci++) {
        id = cand_id[ci]
        if (id in prev_frames) {
            delta = frames[id] - prev_frames[id]
            # 负数说明计数器被 -clear 重置过：按"基线待建"处理，不能拿来出读数
            rank = (delta > 0 ? 3 : (delta == 0 ? 1 : 2))
        } else {
            delta = -1
            rank = 2
        }
        better = 0
        if (best_id == "") {
            better = 1
        } else if (rank != best_rank) {
            better = (rank > best_rank)
        } else if (delta != best_delta) {
            better = (delta > best_delta)
        } else if (frames[id] != frames[best_id]) {
            better = (frames[id] > frames[best_id])
        } else if (id == last && best_id != last) {
            better = 1
        }
        if (better) {
            best_id = id
            best_rank = rank
            best_delta = delta
        }
    }

    if (best_id != "") {
        delta_out = (best_delta < 0 ? "-" : best_delta + 0)
        # 帧差不可用时基线也没意义，一起记 -
        pout = "-"
        dout = "-"
        if (best_delta >= 0 && (best_id in prev_buckets) && prev_buckets[best_id] != "") {
            pout = prev_buckets[best_id]
        }
        if (best_delta >= 0 && (best_id in prev_dropped)) { dout = prev_dropped[best_id] + 0 }
        ph = (c_p2p[best_id] == "" ? "-" : c_p2p[best_id])
        dh = (c_d2p[best_id] == "" ? "-" : c_d2p[best_id])
        print best_id, frames[best_id], c_buckets[best_id], c_avg[best_id], c_dropped[best_id], delta_out, pout, dout, ph, dh
    }
}