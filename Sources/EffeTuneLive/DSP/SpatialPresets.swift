//  SpatialPresets.swift
//  2ch を AirPods の空間オーディオ向けに広げる鎖。**試験用。**
//
//  Spatial Mapper が帯域ごとに「はっきりした音」「響き」「残り」へ分ける。
//  - はっきりした音と残りは前の 3 本へ。真ん中の音は C が主役になり、左右の音は左右に残る。
//    係数は 2ch → 3ch の振り直し（角度 45 度）で、どこに置いた音でも合計の大きさが変わらない。
//  - 響きは前にも少し残し、横・後ろ・上へ配る。同じ響きが同時に鳴ると頭の中へ寄るので、
//    場所ごとに数 ms ずつ遅らせる。
//  - 残りは左右の差だけを横・後ろ・上へも出す。真ん中の歌は打ち消し合って回らない。
//
//  **Separation は 0。**上げると、はっきり響きと言える帯域しか響きに入らず、歌に響きが
//  混ざった普通の曲では横から何も鳴らない（合成音で確かめた。75 で 0%、0 で狙いどおり）。
//  **Energy Preservation は切る。**入れると成分ごとの合計が元に揃い、広げる量を係数で決められない。
//
//  並びは L R C LFE Ls Rs Rls Rrs と、高い所の前左右・後ろ左右（SpatialOutput の Layout）。
//  LFE は使わない（どの場所も低い所まで鳴るので、足すと低音だけ増える）。

import Foundation

enum ETSpatialPresets {

    static let category = "Headphone Surround"

    static let all: [ETSystemPreset] = [
        make("5.1", wide: false, height: false),
        make("5.1 Wide", wide: true, height: false),
        make("7.1.4", wide: false, height: true),
        make("7.1.4 Wide", wide: true, height: true),
    ]

    private static func make(_ name: String, wide: Bool, height: Bool) -> ETSystemPreset {
        // 出力の番号（0 始まり）→ (L から, R から)
        let front: [Int: (Double, Double)] = [0: (0.85, -0.15), 1: (-0.15, 0.85), 2: (0.5, 0.5)]
        var direct = front
        if wide {
            // 左右の端の音を横まで回し込む。真ん中の音は L と R で打ち消して横へは出ない。
            direct[4] = (0.35, -0.35)
            direct[5] = (-0.35, 0.35)
        }
        // 横・後ろ・上の前・上の後ろの順。5.1 は横だけ。
        let places = height ? [4, 6, 8, 10] : [4]
        let ambience: [Double] = wide ? [1, 0.9, 0.8, 0.7] : [0.9, 0.7, 0.5, 0.4]
        let sides: [Double] = wide ? [0.7, 0.5, 0.4, 0.35] : [0.45, 0.3, 0.2, 0.15]
        let stay = wide ? 0.3 : 0.5
        var diffuse: [Int: (Double, Double)] = [0: (stay, 0), 1: (0, stay)]
        var residual = front
        for (i, left) in places.enumerated() {
            diffuse[left] = (ambience[i], 0)
            diffuse[left + 1] = (0, ambience[i])
            residual[left] = (sides[i], -sides[i])
            residual[left + 1] = (-sides[i], sides[i])
        }

        var chain: [[String: Any]] = [[
            "name": "Spatial Mapper", "enabled": true, "channel": "A",
            "parameters": [
                "ic": 2, "bd": "32", "dr": 90, "sp": 0, "de": 100, "ph": 20, "ts": 55, "ep": false,
                "dm": matrix(direct), "fm": matrix(diffuse), "rm": matrix(residual),
            ] as [String: Any],
        ]]
        let delays: [(String, Double)] = height
            ? [("56", 9), ("78", 17), ("910", 6), ("1112", 23)] : [("56", 12)]
        for (channel, ms) in delays {
            chain.append(["name": "Time Alignment", "enabled": true, "channel": channel,
                          "parameters": ["dl": ms]])
        }
        let data = try? JSONSerialization.data(withJSONObject: ["pipeline": chain])
        return ETSystemPreset(category: category, name: name, effectCount: chain.count,
                              json: data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}")
    }

    /// 16×16。行が出力、列が入力。
    private static func matrix(_ rows: [Int: (Double, Double)]) -> [Double] {
        var m = [Double](repeating: 0, count: 256)
        for (out, from) in rows {
            m[out * 16] = from.0
            m[out * 16 + 1] = from.1
        }
        return m
    }
}

/// 画面に並べる同梱プリセット。上流のもの（Generated）の前に、この枝のものを置く。
/// **5.1 / 7.1.4 の出口が切れている間は出さない。**2ch のまま使うとセンターへ回した歌が消える。
var ETBundledPresets: [ETSystemPreset] {
    (ETSpatialTest.enabled ? ETSpatialPresets.all : []) + ETSystemPresets
}
