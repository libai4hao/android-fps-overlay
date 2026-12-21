# 从滑动窗口里一次算出 P95 与这一秒的卡顿帧，并把窗口裁剪到最近 max 行。
#
# 用法：awk -v id=<图层id> -v max=<窗口最多行数> [-v out=<窗口文件>] -f hist_stats.awk < 窗口文件
# 窗口文件每行：<图层id> <present2present 直方图> <desired2present 直方图>
#   直方图是 timestats 的累计值，稀疏编码成 `16:2692,33:22437`（单位 ms，只含非零桶）。
#   最后一行是本拍，前面是最多 HIST_MAX 拍的窗口；文件由 fpsd.sh 维护，换层时会清空。
# 输出一行：`<帧间隔P95|-> <上屏延迟P95|-> <卡顿帧|-> <这一秒新增帧|-> <基准帧周期ms|->`
#   P95 算不出来时对应列是 `-`；卡顿无法判定时后三列全是 `-`。
#
# 1.8.7-B：合并原来的 frame_pct.awk、jank_delta.awk 与 fpsd.sh 里每拍两次的窗口维护
# （先 `tail -n 10 > tmp` 再 `mv`），一次读窗口副本同时完成三件事：少 3 次 fork，
# 窗口文件也只在内存里过一遍。分析对象仍是"裁剪后的最近 max 行"，与先 tail 再算完全一致。
#
# P95 口径（原 frame_pct.awk）：
#   timestats 的直方图是自统计开始起的累计值，必须窗口首末两拍相减才是这段窗口内真实落下的帧；
#   1 秒窗口只有 30–120 帧，折到 P95 会随一帧抖动跳桶，10 秒窗口才稳定。
#   按两份直方图键的并集判负增量：首拍有、末拍没有的桶也说明计数器被重置（稀疏编码下
#   整个桶会直接消失），不能只遍历末拍把它当成"没发生过"。
#   少于 3 拍、首末图层不同、任一列无效或窗口内帧数 < 20 时该列输出 `-`。
#
# 卡顿口径（原 jank_delta.awk）：
#   不能像 1.7.6–1.7.8 那样"用累计直方图套阈值、再按拍相减"：阈值取 1.5 × 实际帧周期，
#   而帧周期是从累计 averageFPS 推的，累计均值一直在漂；阈值跨过某个桶的边界时，这个桶里
#   整局历史帧会一次性算进或踢出卡顿，两拍相减就凭空冒出一大坨卡顿（30fps 锁帧场景实测：
#   29.9→30.1 那一拍报 40 帧，133% 卡顿，实际一帧没卡）。正确做法是先差后套。
#   基准取"这一秒自己的中位数"：窗口里混着 120Hz 和 60Hz 两段时，换成 60Hz 的那一秒会把
#   所有 16ms 帧都判成卡顿；只有这一秒帧数太少（< 3）时才退回整个窗口的中位数。
#   帧数太少、直方图缺失、换层（末两行 id 不同）、计数被 -clear 重置（增量为负）时输出 `-`：
#   未知就是未知，不能用 0 冒充"确实没卡"。

BEGIN {
    P = 95
    MIN_FRAMES = 20
    if (max == "") max = 10
    max += 0
    if (max < 1) max = 1
    n = 0
}

{ sub(/\r$/, ""); n++; lines[n] = $0 }

function parse_hist(s, arr,   n, i, kv, x) {
    n = split(s, kv, ",")
    for (i = 1; i <= n; i++) {
        split(kv[i], x, ":")
        if (x[2] + 0 > 0) arr[x[1] + 0] = x[2] + 0
    }
}

function pct(first, last,   fa, la, k, d, tot, keys, nk, i, j, t, cum) {
    if (first == "-" || last == "-" || first == "" || last == "") return "-"
    parse_hist(first, fa)
    parse_hist(last, la)

    tot = 0
    nk = 0
    for (k in la) {
        d = la[k] - ((k in fa) ? fa[k] : 0)
        # 负数说明计数器被 -clear 重置过，首末两拍不是同一条累计曲线
        if (d < 0) return "-"
        if (d > 0) { keys[nk++] = k + 0; tot += d }
    }
    # 只遍历末拍会漏掉"整桶消失"：直方图是稀疏编码，计数器重置后首拍有的桶可能一条都不剩，
    # 末拍根本不会出现这个键。所以按两份直方图键的并集判。
    for (k in fa) {
        if (k in la) continue
        if (fa[k] + 0 > 0) return "-"
    }
    # 窗口内帧太少（换了图层、刚重启、长时间卡死），百分位没有意义
    if (tot < MIN_FRAMES) return "-"

    # 桶最多 80 个，插入排序按毫秒升序；桶边界本身就有 1ms 精度，够用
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
        if (cum * 100 >= tot * P) return k
    }
    return keys[nk - 1]
}

# 加权中位数：按桶值升序累加，越过半数就给这个桶
function wmedian(arr, tot,   m, keys, i, j, t, acc, b) {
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

END {
    # 1) 窗口裁剪：分析对象是最近 max 行（与旧流程"先 tail 再算"同口径），并写回 out
    start = n - max + 1
    if (start < 1) start = 1
    if (out != "") for (k = start; k <= n; k++) printf "%s\n", lines[k] > out

    # 2) P95：窗口不足 3 拍或换过图层时整对输出 -
    po1 = "-"; po2 = "-"
    if (n - start + 1 >= 3) {
        split(lines[start], ff, " ")
        split(lines[n], ll, " ")
        if (ff[1] == ll[1]) {
            po1 = pct(ff[2], ll[2])
            po2 = pct(ff[3], ll[3])
        }
    }

    # 3) 卡顿帧：只取与 id 相同的行；末两行必须同层，否则无法判定
    jn = 0
    for (k = start; k <= n; k++) {
        m = split(lines[k], jf, " ")
        if (m < 2) continue
        if (id != "" && jf[1] != id) continue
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
        if (neg || cur <= 0) {
            # 计数器被重置 / 本秒一张都没有：输出 -
        } else {
            # 这一秒自己的分布估基准；帧数太少时退回窗口分布
            base = 0
            if (now >= 3) base = wmedian(j_dnow, now)
            else if (win >= 3) base = wmedian(j_dwin, win)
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

    print po1, po2, jo, jnow_s, jbase_s
}