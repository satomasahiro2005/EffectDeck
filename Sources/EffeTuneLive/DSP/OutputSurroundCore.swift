//  OutputSurroundCore.swift
//  鎖の下の AirPods Spatial Audio / Surround で選んだものと、その入れ物。**Foundation だけ**
//  （OutputSurroundTests）。持ち主は OutputSurround。
//
//  出力補正（OutputCorrectionCore）と違って、出力先 1 台ごとには分けない。**ただし AirPods と、本物の
//  多チャンネル出力は別に持つ。**AirPods のために入れたものが、つないだオーディオ機器の 3 番目から先の
//  端子から勝手に鳴らないように。

import Foundation

/// 掛けるプリセット。同梱のもの（ETSpatialPresets の名前）か、自分のもの（保存してある名前。
/// `フォルダ/名前`）。
enum ETSurroundPick: Hashable {
    case system(String)
    case user(String)

    init?(raw: String) {
        if raw.hasPrefix("system:") {
            self = .system(String(raw.dropFirst("system:".count)))
        } else if raw.hasPrefix("user:") {
            self = .user(String(raw.dropFirst("user:".count)))
        } else {
            return nil
        }
    }

    /// 保存する字。
    var raw: String {
        switch self {
        case .system(let name): return "system:" + name
        case .user(let name): return "user:" + name
        }
    }

    /// 画面に出す名前。
    var title: String {
        switch self {
        case .system(let name): return name
        case .user(let name): return ETUserPresetName.leaf(name)
        }
    }
}

/// どちらの出力のために選んだものか。
enum ETSurroundUse: CaseIterable {
    case airPods
    case speakers
}

/// 選んであるものと、入切。**3 つはいつも一緒に替える**（画面が、前のものと混ざった組を見ないように）。
struct ETSurroundChoice: Equatable {
    var pick: ETSurroundPick?
    var isOn = false
    /// 選んであるものの並び。3 本目より先を使わないプリセットなら nil。
    var layout: ETSurroundLayout?

    /// 掛けるなら、その並び。
    var active: ETSurroundLayout? { isOn ? layout : nil }

    /// 上書きされて 3 本目より先を使わなくなったら、消したときと同じく外す。残すと、一覧に無いものを
    /// 選んだまま、入っているのに何も掛からない。
    func checked() -> ETSurroundChoice {
        guard case .user? = pick, layout == nil else { return self }
        return ETSurroundChoice()
    }
}

/// 入れ物。**UserDefaults だけ**（iCloud とバックアップへは出さない）。
final class ETSurroundStoreCore {

    static func pickKey(_ use: ETSurroundUse) -> String {
        use == .airPods ? "surround.preset" : "surround.speakers.preset"
    }
    static func onKey(_ use: ETSurroundUse) -> String {
        use == .airPods ? "surround.on" : "surround.speakers.on"
    }
    /// AirPods をつないだときの案内を、もう出さないか。
    static let offeredKey = "outputCorrection.surroundOffered"

    private let storage: ETKeyValueStorage

    init(storage: ETKeyValueStorage) {
        self.storage = storage
    }

    func isOn(_ use: ETSurroundUse) -> Bool { storage.object(forKey: Self.onKey(use)) as? Bool ?? false }
    func pick(_ use: ETSurroundUse) -> ETSurroundPick? {
        (storage.object(forKey: Self.pickKey(use)) as? String).flatMap(ETSurroundPick.init(raw:))
    }

    /// 同じなら書かない。
    func set(_ pick: ETSurroundPick?, on: Bool, for use: ETSurroundUse) {
        if pick != self.pick(use) { storage.set(pick?.raw, forKey: Self.pickKey(use)) }
        if on != isOn(use) { storage.set(on, forKey: Self.onKey(use)) }
    }

    var isOffered: Bool { storage.object(forKey: Self.offeredKey) as? Bool ?? false }

    func setOffered() {
        guard !isOffered else { return }
        storage.set(true, forKey: Self.offeredKey)
    }

    /// 自分のプリセットの名前が変わった・消えた（to が nil）。消えたら外して切にする。
    /// 元の名前で引いて 1 度で決める（A→B と B→A の入れ替えでも順に当たらない）。
    func retarget(_ moves: [(from: String, to: String?)]) {
        for use in ETSurroundUse.allCases {
            guard case .user(let name)? = pick(use), let move = moves.last(where: { $0.from == name }) else { continue }
            set(move.to.map(ETSurroundPick.user), on: isOn(use) && move.to != nil, for: use)
        }
    }
}
