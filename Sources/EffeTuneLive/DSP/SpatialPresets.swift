//  SpatialPresets.swift
//  2ch を 7.1.4 へ広げ、AirPods の空間オーディオで聴くための段の並び。
//  **使う人の鎖には入れない。**出力先の画面（OutputView）で 1 つ選ぶと、鎖の後ろ・出力補正の
//  前に付く（OutputCorrection）。鎖に足す形だと、選び替えるたびに前のものを消さないと二重に
//  掛かり、鎖を丸ごと替えると消えた。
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
//  並びは L R C LFE Ls Rs Rls Rrs と、高い所の前左右・後ろ左右（ETSurroundLayout.height714）。
//  LFE は使わない（どの場所も低い所まで鳴るので、足すと低音だけ増える）。

import Foundation

/// 広げ方。選んでいない（nil）ときはステレオのまま出す。rawValue は出力先ごとに保存する。
enum ETSurroundStyle: String, CaseIterable, Identifiable {
    case upmix, upmixWide, club, arena

    var id: String { rawValue }
    var name: String {
        switch self {
        case .upmix: return "Upmix"
        case .upmixWide: return "Upmix Wide"
        case .club: return "Club Stage"
        case .arena: return "Arena Stage"
        }
    }
    /// 段の並び。
    var preset: ETSystemPreset { ETSpatialPresets.preset(self) }
}

enum ETSpatialPresets {

    private static let category = "Surround"

    static func preset(_ style: ETSurroundStyle) -> ETSystemPreset {
        switch style {
        case .upmix: return upmix
        case .upmixWide: return upmixWide
        case .club: return club
        case .arena: return arena
        }
    }

    private static let upmix = make(ETSurroundStyle.upmix.name, wide: false)
    private static let upmixWide = make(ETSurroundStyle.upmixWide.name, wide: true)
    private static let club = stage(ETSurroundStyle.club.name, stay: 0.35, cross: 0.2, send: [0.5, 0.45, 0.5, 0.4], halls: [
            Hall(time: 1.7, wait: 14, base: 13, spread: 6, damp: 4.5, lowCut: 150, wet: 48),
            Hall(time: 1.9, wait: 34, base: 17, spread: 7, damp: 5, lowCut: 160, wet: 48),
            Hall(time: 1.6, wait: 11, base: 12, spread: 5, damp: 4.5, lowCut: 220, wet: 40),
            Hall(time: 1.8, wait: 26, base: 16, spread: 6, damp: 5, lowCut: 220, wet: 40),
    ])
    private static let arena = stage(ETSurroundStyle.arena.name, stay: 0.35, cross: 0.1, send: [0.4, 0.42, 0.32, 0.34], ambience: 1, halls: [
            Hall(time: 4.4, wait: 30, base: 29, spread: 23, damp: 4.5, lowCut: 140, wet: 38,
                 drift: 5, width: 200, scatter: 0.35),
            Hall(time: 5, wait: 84, base: 41, spread: 25, damp: 5, lowCut: 150, wet: 42,
                 drift: 5, width: 200, scatter: 0.35),
            Hall(time: 4.2, wait: 44, base: 17, spread: 18, damp: 4.5, lowCut: 200, wet: 33,
                 drift: 6, width: 200),
            Hall(time: 4.8, wait: 92, base: 19, spread: 21, damp: 5.2, lowCut: 200, wet: 35,
                 drift: 6, width: 200),
    ])

    /// 会場の 1 方向ぶんの響き（FDN Reverb）。
    private struct Hall {
        let time, wait, base, spread, damp, lowCut, wet: Double
        var drift = 3.0
        var width = 100.0
        /// 前段で反射を細かく散らす響きの長さ（秒）。0 は置かない。
        var scatter = 0.0
    }

    /// ライブ会場。音は正面のステージからだけ出し、横・後ろ・上には響きだけを返す。
    ///
    /// Spatial Mapper が前の音を横・後ろ・上へも送り、その 4 組を FDN Reverb が響き 100% に
    /// 替える（元の音が横から直に聞こえると、ステージの位置が崩れる）。壁の遠い所ほど遅らせる。
    ///
    /// 実際の処理を手元で回して測った値（2026-12-28。前の音に対する響きの合計 / 残響の長さ /
    /// 後ろの壁から返るまで）: Club -4.4dB / 0.8〜1.1 秒 / 49ms、Arena -6.0dB / 2.5〜2.9 秒 / 135ms。
    /// 残響の長さが time より短いのは、高い所が damp で先に減るため。
    ///
    /// Arena は横と後ろに短い響き（scatter）を前段で挟む。FDN Reverb 1 段だけで広い会場を作ると
    /// 反射がまばらに始まり、なめらかになるまで 0.26 秒かかって響きが浮いて聞こえた。挟むと
    /// 0.05〜0.07 秒。Stereo Width は 200 にする（100 だと左右の響きの相関が 0.79、200 で 0.36）。
    /// 1 段の版と聴き比べて、こちらだけを残した（2026-12-28、本人）。
    private static func stage(_ name: String, stay: Double, cross: Double, send: [Double],
                              ambience: Double = 0.9, halls: [Hall]) -> ETSystemPreset {
        let front: [Int: (Double, Double)] = [0: (0.85, -0.15), 1: (-0.15, 0.85), 2: (0.5, 0.5)]
        var direct = front
        var diffuse: [Int: (Double, Double)] = [0: (stay, 0), 1: (0, stay)]
        for (i, left) in [4, 6, 8, 10].enumerated() {
            direct[left] = (send[i], send[i] * cross)
            direct[left + 1] = (send[i] * cross, send[i])
            diffuse[left] = (ambience, 0)
            diffuse[left + 1] = (0, ambience)
        }
        // 会場の拡声器らしく、低い所を持ち上げる。足した分と響きの分は先に下げておく。
        var chain: [[String: Any]] = [
            ["name": "Volume", "enabled": true, "parameters": ["vl": -4]],
            ["name": "5Band PEQ", "enabled": true, "parameters": [
                "f0": 80, "g0": 3.5, "q0": 0.7, "t0": "ls", "e0": true,
                "f1": 300, "g1": -1.5, "q1": 0.9, "t1": "pk", "e1": true,
                "f2": 1000, "g2": 0, "q2": 1, "t2": "pk", "e2": true,
                "f3": 3200, "g3": 1.5, "q3": 0.9, "t3": "pk", "e3": true,
                "f4": 10000, "g4": -1, "q4": 0.7, "t4": "hs", "e4": true,
            ] as [String: Any]],
            mapper(directness: 90, direct: direct, diffuse: diffuse, residual: direct),
        ]
        for (channel, hall) in zip(["56", "78", "910", "1112"], halls) {
            if hall.scatter > 0 {
                chain.append(["name": "FDN Reverb", "enabled": true, "channel": channel, "parameters": [
                    "rt": hall.scatter, "dt": 8, "pd": 0, "bd": 12.7, "ds": 11.3, "hd": 1.5, "lc": 60,
                    "md": 2, "mr": 0.47, "df": 100, "wm": 100, "dm": 0, "sw": 200,
                ] as [String: Any]])
            }
            chain.append(["name": "FDN Reverb", "enabled": true, "channel": channel, "parameters": [
                "rt": hall.time, "dt": 8, "pd": hall.wait, "bd": hall.base, "ds": hall.spread,
                "hd": hall.damp, "lc": hall.lowCut, "md": hall.drift, "mr": hall.scatter > 0 ? 0.23 : 0.3, "df": 100,
                "wm": hall.wet, "dm": 0, "sw": hall.width,
            ] as [String: Any]])
        }
        return preset(name, chain)
    }

    private static func mapper(directness: Double, direct: [Int: (Double, Double)],
                               diffuse: [Int: (Double, Double)],
                               residual: [Int: (Double, Double)]) -> [String: Any] {
        ["name": "Spatial Mapper", "enabled": true, "channel": "A", "parameters": [
            "ic": 2, "bd": "32", "dr": directness, "sp": 0, "de": 100, "ph": 20, "ts": 55, "ep": false,
            "dm": matrix(direct), "fm": matrix(diffuse), "rm": matrix(residual),
        ] as [String: Any]]
    }

    private static func preset(_ name: String, _ chain: [[String: Any]]) -> ETSystemPreset {
        let data = try? JSONSerialization.data(withJSONObject: ["pipeline": chain])
        return ETSystemPreset(category: category, name: name, effectCount: chain.count,
                              json: data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}")
    }

    private static func make(_ name: String, wide: Bool) -> ETSystemPreset {
        // 出力の番号（0 始まり）→ (L から, R から)
        let front: [Int: (Double, Double)] = [0: (0.85, -0.15), 1: (-0.15, 0.85), 2: (0.5, 0.5)]
        var direct = front
        if wide {
            // 左右の端の音を横まで回し込む。真ん中の音は L と R で打ち消して横へは出ない。
            direct[4] = (0.35, -0.35)
            direct[5] = (-0.35, 0.35)
        }
        // 横・後ろ・上の前・上の後ろの順。
        let places = [4, 6, 8, 10]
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

        var chain = [mapper(directness: 90, direct: direct, diffuse: diffuse, residual: residual)]
        let delays: [(String, Double)] = [("56", 9), ("78", 17), ("910", 6), ("1112", 23)]
        for (channel, ms) in delays {
            chain.append(["name": "Time Alignment", "enabled": true, "channel": channel,
                          "parameters": ["dl": ms]])
        }
        return preset(name, chain)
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
