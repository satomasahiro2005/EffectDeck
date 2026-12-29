//  ChainLayer.swift
//  音の通る順に並べた 3 つの層と、鎖の後ろの 2 つに何を入れるかの段取り。**Foundation だけ**
//  （ChainLayerTests）。
//
//  - main        使う人の鎖
//  - surround    2ch の鎖を出口の手前で広げる（AirPods Spatial Audio / Surround。OutputSurround）
//  - correction  出力先ごとの補正（OutputCorrection）
//
//  **3 つは別々の並びで持つ。**1 つを入れ替えても、ほかの層の段（instance・外の host・資産）には触らない。
//  エンジンへ渡すときだけ、この順に 1 本へつなげる（EffeTuneDSP.nodes）。

import Foundation

enum ETChainLayer: CaseIterable {
    case main
    case surround
    case correction
}

/// つなげた並びの中の位置（slot）と、層ごとの位置の計算。
/// main の slot は鎖の添字と同じなので、鎖だけを触る呼び手はそのまま通る。
enum ETChainSlots {

    /// slot がどの層の何番目か。範囲の外なら nil。
    static func locate(_ slot: Int, count: (ETChainLayer) -> Int) -> (layer: ETChainLayer, local: Int)? {
        guard slot >= 0 else { return nil }
        var local = slot
        for layer in ETChainLayer.allCases {
            let n = count(layer)
            if local < n { return (layer, local) }
            local -= n
        }
        return nil
    }

    /// その層の先頭の slot。
    static func start(of layer: ETChainLayer, count: (ETChainLayer) -> Int) -> Int {
        ETChainLayer.allCases.prefix { $0 != layer }.reduce(0) { $0 + count($1) }
    }

    /// slot の集まりを、層ごとの位置の集まりに分ける。範囲の外は捨てる。
    static func split(_ slots: IndexSet, count: (ETChainLayer) -> Int) -> [ETChainLayer: IndexSet] {
        slots.reduce(into: [:]) { out, slot in
            guard let at = locate(slot, count: count) else { return }
            out[at.layer, default: IndexSet()].insert(at.local)
        }
    }
}

// MARK: - 鎖の後ろの層に入れるもの

/// 入れたい・入っているプリセット。
struct ETLayerTarget: Equatable {
    /// 出力補正なら出力先の鍵。替わったら、同じプリセットでも読み直す。広げる層は出力先ごとではないので空。
    var device = ""
    var preset: String
    /// 中身の印。
    var stamp: Data

    /// 中身の印。鍵の順を固定した JSON。JSON にできない形は空の Data（落ちない）。
    /// data(withJSONObject:) は不正な値（NaN など）だとトラップするので、先に isValidJSONObject で見る。
    static func stamp(_ form: Any) -> Data {
        guard JSONSerialization.isValidJSONObject(form),
              let data = try? JSONSerialization.data(withJSONObject: form, options: [.sortedKeys])
        else { return Data() }
        return data
    }
}

/// 段取りを決めるための、1 つの層のいまの状態。
struct ETLayerState: Equatable {
    var isOn: Bool
    var isRemote: Bool
    /// エンジンが立っているか。
    var ready: Bool
    /// 入れたいもの。無ければ nil。
    var wanted: ETLayerTarget?
    /// 入っているもの。
    var loaded: ETLayerTarget?
}

enum ETLayerStep: Equatable {
    /// 外す。
    case unload
    /// 読み直す（入っているものは置き換わる）。
    case load(ETLayerTarget)
    /// 名前だけ変わった。段には触らない。
    case relabel(ETLayerTarget)
}

enum ETLayerPolicy {

    /// いまの状態から、やることを返す。何もしないなら nil。**入切・出力先の切り替え・選び直し・
    /// プリセットの変更・リモートの出入り・準備完了のどれが起きても、この 1 つで決める。**
    ///
    /// - エンジンが立っていないときは何もしない（段に触らない）。
    /// - 欲しいものは「入っていて、リモートでない」ときだけ wanted。
    /// - 同じ出力先で中身の印が同じなら、名前の付け替えなので読み直さない（音が途切れない）。
    /// - 出力先が替われば、同じプリセットでも読み直す。
    static func step(_ s: ETLayerState) -> ETLayerStep? {
        guard s.ready else { return nil }
        let desired = s.isOn && !s.isRemote ? s.wanted : nil
        guard desired != s.loaded else { return nil }
        guard let d = desired else { return .unload }
        if let l = s.loaded, l.device == d.device, l.stamp == d.stamp { return .relabel(d) }
        return .load(d)
    }
}
