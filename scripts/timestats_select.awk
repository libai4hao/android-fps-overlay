# 解析一次 `dumpsys SurfaceFlinger --timestats -dump` 快照，并直接从候选图层里挑出"正在出帧"的那一层。
#
# 用法：awk -v pkg=<目标包名，可空格分隔多个> [-v prev=<上一拍快照文件>] [-v last=<上次选中的图层id>] \
#           [-v snapout=<本拍快照写出文件>] \
#           [-v hist=<直方图窗口文件> -v histtmp=<裁剪后的新窗口写这里> -v histmax=<窗口行数> -v histid=<窗口归属图层>] \
#           -f timestats_select.awk < snapshot.txt
# 输出：选中图层一行（十列，字段含义与 select_layer 一致）：
#   <图层id> <总帧数> <刷新率:帧数,...> <合并 averageFPS> <droppedFrames> <帧差|-> <该图层上一拍的分桶|->
#   <上一拍 dropped|-> <p2p 直方图|-> <d2p 直方图|->
#   没有候选图层时不输出任何内容。
# 1.8.16：带上 hist 参数时，在选中图层行后面再附五列直方图统计
#   <帧间隔P95|-> <上屏延迟P95|-> <卡顿帧|-> <本秒新增帧|-> <基准ms|->
#   （规则与原 hist_stats.awk 完全一致：读 hist 里已有的窗口行，把本拍 `<图层id> <p2p> <d2p>` 接在后面、
#   裁到最近 histmax 行写进 histtmp；是否把 histtmp 提交回 hist 由 fpsd.sh 决定——只有这一拍出了合法
#   读数才提交，保证"无效拍不进窗口"与旧流程一致）。不传 hist 时输出仍是十列，旧夹具用例不受影响。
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
# 管道结束标记：在 END 原样输出给 shell；预过滤必须放行 '_' 开头的行（否则 !in_layer 时会被跳过）。
# $3 是 /proc/uptime 的秒串（如 12345.678），字符串拆整数/小数后换算毫秒，不依赖 %f 的浮点精度。
# 1.8.10 预过滤，1.8.21 前置到所有规则最前：非图层块里只有 displayRefreshRate / layerName 两类行
# （均以 d / l 开头）会影响状态，其余行（约 1MB dump 的绝大多数）用不到。旧位置在 /^__end / 与
# 超时哨兵之后、{ sub(/\r$/) } 之前，这些被丢掉的行每行都要先跑两次正则和一次 sub；前置后第一道
# 规则就跳过。layer 块内（in_layer=1）不过滤；放行 '_'（__end 标记）、'*' 与含 DUMP TIMEOUT 的行——
# 超时哨兵由 dumpsys 的超时线程异步写 stdout，若 dump 恰好截在没有换行的半行，哨兵会接在半行后面
# （整行不以 '*' 开头），所以按子串放行（合成一条交替正则：单次正则遍，不额外拖慢热路径），下面
# 哨兵规则也不锚行首（其他 _ / * 开头的行没有规则匹配）。
!in_layer && !/^[ld_*]|DUMP TIMEOUT/ { next }
/^__end / {
    end_rc = $2
    split($3, _eu, ".")
    end_ms = _eu[1] * 1000 + substr(_eu[2] "000", 1, 3)
    has_end = 1
    next
}
# 1.8.20 P2：dumpsys -t 超时。AOSP dumpsys.cpp 在 -t 到点时打印哨兵行
#   *** SERVICE 'SurfaceFlinger' DUMP TIMEOUT (5000ms) EXPIRED ***
# 但进程仍以 0 正常退出，单看退出码会把残缺输出当成完整 dump。哨兵行由第一道预过滤放行（含接在半行
# 后面的情形），这里不锚行首、按 SERVICE ... DUMP TIMEOUT 子串识别，END 里把 end_rc 改写成 124，
# 与 timeout 杀掉时的口径一致：fpsd.sh 计入 dump_to 并按 P0 整拍跳过（不提交残缺基线、不出读数）。
/SERVICE .*DUMP TIMEOUT/ {
    timed_out = 1
    next
}
{ sub(/\r$/, "") }

BEGIN {
    if (histmax == "") histmax = 10
    histmax += 0
    if (histmax < 1) histmax = 1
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
# 1.8.16：直方图统计（原 hist_stats.awk：P95 + 本秒卡顿帧 + 窗口裁剪）并进同一次 awk。
# 真机实测（PKG110/Android 17/mksh R59）单独起第二个 awk 每次约 25ms 实时，其中约 22ms 是
# one-true-awk 进程启动本身、算法只占约 3.8ms——合并后每拍只启动一次 awk，省掉一个进程。
# 下面的 h_pct / h_wmedian / h_parse 与 hist_stats.awk 算法逐条一致，口径注释见 docs/architecture.md。
function h_parse(s, arr,   n, i, kv, x) {
    n = split(s, kv, ",")
    for (i = 1; i <= n; i++) {
        split(kv[i], x, ":")
        if (x[2] + 0 > 0) arr[x[1] + 0] = x[2] + 0
    }
}

function h_pct(first, last,   fa, la, k, d, tot, keys, nk, i, j, t, cum) {
    if (first == "-" || last == "-" || first == "" || last == "") return "-"
    h_parse(first, fa)
    h_parse(last, la)

    tot = 0
    nk = 0
    for (k in la) {
        d = la[k] - ((k in fa) ? fa[k] : 0)
        if (d < 0) return "-"
        if (d > 0) { keys[nk++] = k + 0; tot += d }
    }
    for (k in fa) {
        if (k in la) continue
        if (fa[k] + 0 > 0) return "-"
    }
    if (tot < 20) return "-"

    for (i = 1; i < nk; i++) {
        t = keys[i]
        j = i - 1
        while (j >= 0 && keys[j] > t) { keys[j + 1] = keys[j]; j-- }
        keys[j + 1] = t
    }

    cum = 0
    for (i = 0; i < nk; i++) {
        k = keys[i]
        cum += la[k] - ((k in fa) ? fa[k] : 0)
        if (cum * 100 >= tot * 95) return k
    }
    return keys[nk - 1]
}

function h_wmedian(arr, tot,   m, keys, i, j, t, acc, b) {
    m = 0
    for (b in arr) if (arr[b] + 0 > 0) keys[m++] = b + 0
    for (i = 1; i < m; i++) {
        t = keys[i]
        j = i - 1
        while (j >= 0 && keys[j] + 0 > t) { keys[j + 1] = keys[j]; j-- }
        keys[j + 1] = t
    }
    acc = 0
    for (i = 0; i < m; i++) {
        acc += arr[keys[i]] + 0
        if (acc * 2 >= tot) return keys[i] + 0
    }
    return 0
}

# 读窗口并追加本拍行：histid 与选中图层不同（换层）时丢弃旧窗口行，等价于旧流程先 rm HIST 再追加
function h_load(   ln) {
    h_n = 0
    if (histid != best_id) return
    if (hist == "") return
    while ((getline ln < hist) > 0) {
        sub(/\r$/, "", ln)
        if (ln != "") { h_n++; h_lines[h_n] = ln }
    }
    close(hist)
}

# 在 h_lines 上算 P95/卡顿并裁剪写 histtmp；输出通过全局 h_po1/h_po2/h_jo/h_jnow/h_jbase 带回
function h_run(cur_line,   start, k, m, i, b, ff, ll, jf, j_parts, j_kv, jn, j_lids, j_cnt, j_bucket, jo, jnow_s, jbase_s, cur, now, win, neg, c, p, f, d, w, base, thr, j, po1, po2) {
    h_n++
    h_lines[h_n] = cur_line
    start = h_n - histmax + 1
    if (start < 1) start = 1
    if (histtmp != "") for (k = start; k <= h_n; k++) printf "%s\n", h_lines[k] > histtmp

    po1 = "-"; po2 = "-"
    if (h_n - start + 1 >= 3) {
        split(h_lines[start], ff, " ")
        split(h_lines[h_n], ll, " ")
        if (ff[1] == ll[1]) {
            po1 = h_pct(ff[2], ll[2])
            po2 = h_pct(ff[3], ll[3])
        }
    }

    jn = 0
    for (k = start; k <= h_n; k++) {
        m = split(h_lines[k], jf, " ")
        if (m < 2) continue
        if (best_id != "" && jf[1] != best_id) continue
        jn++
        j_lids[jn] = jf[1]
        m = split(jf[2], j_parts, ",")
        for (i = 1; i <= m; i++) {
            if (split(j_parts[i], j_kv, ":") < 2) continue
            b = j_kv[1] + 0
            j_cnt[jn, b] = j_kv[2] + 0
            j_bucket[b] = 1
        }
    }
    jo = "-"; jnow_s = "-"; jbase_s = "-"
    if (jn >= 2 && j_lids[jn] == j_lids[jn - 1]) {
        cur = 0; now = 0; win = 0; neg = 0
        for (b in j_bucket) {
            c = ((jn, b) in j_cnt ? j_cnt[jn, b] : 0)
            p = ((jn - 1, b) in j_cnt ? j_cnt[jn - 1, b] : 0)
            f = ((1, b) in j_cnt ? j_cnt[1, b] : 0)
            d = c - p
            if (d < 0) { neg = 1; d = 0 }
            w = c - f
            if (w < 0) w = 0
            j_dnow[b] = d
            j_dwin[b] = w
            cur += c
            now += d
            win += w
        }
        if (!(neg || cur <= 0)) {
            base = 0
            if (now >= 3) base = h_wmedian(j_dnow, now)
            else if (win >= 3) base = h_wmedian(j_dwin, win)
            if (base > 0) {
                thr = 1.5 * base
                j = 0
                for (b in j_dnow) if (b + 0 > thr) j += j_dnow[b] + 0
                jo = j
                jnow_s = now
                jbase_s = sprintf("%.1f", base)
            }
        }
    }
    h_po1 = po1; h_po2 = po2; h_jo = jo; h_jnow = jnow_s; h_jbase = jbase_s
}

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
    if (has_end) {
        # dumpsys -t 到点时退出码仍是 0，靠哨兵行判定：对 shell 一律报 124（超时）
        if (timed_out) end_rc = 124
        print "__end", end_rc, end_ms
    }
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
        if (hist != "") {
            if (ph != "-" && ph != "") {
                h_load()
                h_run(best_id " " ph " " dh)
                print best_id, frames[best_id], c_buckets[best_id], c_avg[best_id], c_dropped[best_id], delta_out, pout, dout, ph, dh, h_po1, h_po2, h_jo, h_jnow, h_jbase
            } else {
                print best_id, frames[best_id], c_buckets[best_id], c_avg[best_id], c_dropped[best_id], delta_out, pout, dout, ph, dh, "-", "-", "-", "-", "-"
            }
        } else {
            print best_id, frames[best_id], c_buckets[best_id], c_avg[best_id], c_dropped[best_id], delta_out, pout, dout, ph, dh
        }
    }
}