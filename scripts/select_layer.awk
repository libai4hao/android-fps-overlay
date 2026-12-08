# 从这一拍的图层清单里挑出"正在出帧"的图层，并算它与上一拍的帧差。
#
# 用法：awk -v prev=<上一拍快照文件> [-v last=<上次选中的图层id>] \
#           -f select_layer.awk < 本拍快照（timestats.awk 的输出）>
# 输出：<图层id> <总帧数> <刷新率:帧数,...> <合并 averageFPS> <droppedFrames> <帧差|-> <该图层上一拍的分桶|->
#       没有候选图层时不输出任何内容。
#
# 为什么要比帧差而不是比累计帧数：同一个包可能同时存在多个 SurfaceView（Activity 重建、
# 分屏、旧实例残留），旧实例的累计帧数可能高达几万，虽然早就不出帧了，按"帧数最多"选
# 就会一直锁死在它上面，读到的是死数字。这里按"这一拍还在长"排序：
#   帧差 > 0 的 > 上一拍没有的（新图层，基线待建）> 帧差为 0 的
# 同档再比帧差、累计帧数，最后回退到上次选中的图层，避免两拍之间来回跳。
#
# 帧差为 - 表示上一拍快照里没有这个图层（新出现、或计数器被 -clear 重置），
# fpsd.sh 见到 - 只重建基线、不出读数，否则会把几十秒的累计帧当成 1 秒的量。
#
# 第 7 列是"选中的这个图层"在上一拍的分桶串：换图层那一拍，调用方要的基线是同一图层
# 上一次快照，而不是上一拍选中的那个图层，所以由这里一并给出。第 6 列为 - 时第 7 列也是 -。

BEGIN {
    if (prev != "") {
        while ((getline pline < prev) > 0) {
            n = split(pline, pf, " ")
            if (n >= 2) {
                prev_frames[pf[1]] = pf[2] + 0
                if (n >= 3) { prev_buckets[pf[1]] = pf[3] }
            }
        }
        close(prev)
    }
}

{
    sub(/\r$/, "")
    if (NF < 2) { next }
    id = $1
    frames[id] = $2 + 0
    buckets[id] = $3
    avg[id] = $4
    dropped[id] = $5 + 0
}

END {
    best_id = ""
    for (id in frames) {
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
        if (best_delta >= 0 && (best_id in prev_buckets) && prev_buckets[best_id] != "") {
            pout = prev_buckets[best_id]
        }
        print best_id, frames[best_id], buckets[best_id], avg[best_id], dropped[best_id], delta_out, pout
    }
}
