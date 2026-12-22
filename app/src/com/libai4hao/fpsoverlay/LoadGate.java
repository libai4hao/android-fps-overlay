package com.libai4hao.fpsoverlay;

import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.Future;

/**
 * 读历史的任务闸门：每个调用方（lane）各记自己的代次与在跑任务。
 *
 * 1.8.11 之前只有一个 static Future：History 页一读就把 Session 页的请求打断，反之亦然，
 * 被丢弃的回调让另一边永远停在「读取中…」。按 lane 隔离后，取消只作用于本 lane，
 * 过期结果按 lane + 代次丢弃。纯逻辑，不 import android，可在 JVM 上单测。
 */
final class LoadGate {

    private final Map<String, Integer> gens = new HashMap<String, Integer>();
    private final Map<String, Future<?>> running = new HashMap<String, Future<?>>();

    /** 开一个新代次并返回它；同 lane 的代次只增不减 */
    synchronized int begin(String lane) {
        Integer old = gens.get(lane);
        int g = (old == null ? 0 : old.intValue()) + 1;
        gens.put(lane, Integer.valueOf(g));
        return g;
    }

    /** 这个代次是否仍是本 lane 最新的：旧的、未知 lane 的一律不接受 */
    synchronized boolean accepts(String lane, int gen) {
        Integer cur = gens.get(lane);
        return cur != null && cur.intValue() == gen;
    }

    /** 记下本 lane 最新任务，返回被替换的旧任务（调用方负责 cancel） */
    synchronized Future<?> swap(String lane, Future<?> f) {
        Future<?> prev = running.get(lane);
        running.put(lane, f);
        return prev;
    }
}
