//  Surround.swift
//  多チャンネルの並びと、鎖やプリセットが 3 本目より先をどう使っているか。**Foundation だけ**
//  （SurroundTests）。何本で出すかは Audio/OutputPlan.swift、段がどう回るかは StageRun.swift。

import Foundation

/// 空間オーディオで似せるときの並び。
enum ETSurroundLayout: String, CaseIterable {
    /// 前左右と後ろ左右。同梱の「4 Channel」と、4 本のスピーカー向けに作った鎖。
    /// 7.1.4 として回すと、後ろのつもりの 3・4 本目がセンターと LFE になる。
    case quad
    /// L R C LFE Ls Rs Rls Rrs と、高い所の前左右・後ろ左右。**4ch 以外はこれだけ。**
    /// 先頭の 6 本は 5.1 と同じ並びなので、5.1 や 7.1 の鎖もそのまま合う。使わない所は無音。
    case height714

    var channels: Int { self == .quad ? 4 : 12 }
    /// 画面に出す名前。
    var name: String { self == .quad ? "4.0" : "7.1.4" }

    /// 各チャンネルの場所（1 本目から）。
    var places: [String] {
        switch self {
        case .quad:      return ["L", "R", "Ls", "Rs"]
        case .height714: return ["L", "R", "C", "LFE", "Ls", "Rs", "Lrs", "Rrs", "Ltf", "Rtf", "Ltr", "Rtr"]
        }
    }

    /// その本数の出力で、この並びのプリセットを掛けられるか。4 本の並びは 4・5 本の機器だけ、7.1.4 は
    /// 5.1 が収まる 6 本から。合わないものを掛けると、後ろのつもりの音がセンターから鳴る。
    func fits(_ outputs: Int) -> Bool {
        self == .quad ? (4...5).contains(outputs) : outputs >= 6
    }

    /// 掛けられない出力につないでいるときに出す字。
    var requirement: String {
        self == .quad ? "Needs 4 or 5 channels" : "Needs 6 or more channels"
    }
}

/// 鎖が自分で、3 本目より先へ音を送っているか。
struct ETChainReach: Equatable {
    /// 入れてある段が送る、3 本目より先のチャンネル（0 始まり）。
    private(set) var live: Set<Int> = []
    /// 切ってある段も数えたもの。
    private(set) var placed: Set<Int> = []

    init() {}

    /// - Parameter scriptOutputs: JSFX が音を出すチャンネルの数（out_pin の数）。
    init(_ nodes: [ETChainNode], scriptOutputs: (ETChainNode) -> Int = { _ in 2 }) {
        for node in nodes {
            let out = ETStageRun.reach(of: node, scriptOutputs: scriptOutputs)
            placed.formUnion(out)
            if node.enabled && node.sectionGate != 0 { live.formUnion(out) }
        }
    }

    /// 保存してあるプリセットのもの。JSFX が何本へ出すかは、読み込むまで分からないので 2 本とみなす。
    init(items: [PipelineStore.Loaded]) {
        var nodes = items.map { item in
            var n = ETChainNode(spec: item.spec, values: item.values)
            n.enabled = item.enabled
            n.channelSpec = item.channelSpec
            n.design = item.design
            n.isRootReset = item.isRootReset
            if !item.externalID.isEmpty { n.externalID = item.externalID }
            return n
        }
        let gates = ETPipelineAnalysis.analyze(roles: nodes.map(\.role), ids: nodes.map(\.id),
                                               enabled: nodes.map(\.enabled))
        for i in nodes.indices where nodes[i].role == .effect {
            nodes[i].sectionGate = gates.gate(of: nodes[i].id)
        }
        self.init(nodes)
    }

    /// 本物の多チャンネル出力では、7.1.4 に無い 13 本目から先も数える。
    var isLive: Bool { !live.isEmpty }

    /// 空間オーディオで似せるときの並び。2ch で足りるなら nil。似せる並びに無い 13 本目から先は数えない。
    ///
    /// 並びは入れてある段だけで決める。切ってある 7.1.4 のプリセットが残っていても、4ch のプリセットは
    /// 4.0 で鳴らす。
    ///
    /// - Parameter current: いま回している並び。**いったん多チャンネルになったら、段を切っただけでは
    ///   戻さない。**戻すと出口を作り直すので、入切して聴き比べるたびに音が切れる。段を消せば戻る。
    func layout(keeping current: ETSurroundLayout? = nil) -> ETSurroundLayout? {
        func inside(_ set: Set<Int>) -> Set<Int> { set.filter { $0 < ETSurroundLayout.height714.channels } }
        let now = inside(live)
        if !now.isEmpty { return now == [2, 3] ? .quad : .height714 }
        return inside(placed).isEmpty ? nil : current
    }

    /// 鎖の下の行で選んだものではなく、鎖が自分で広げているとき、行と選ぶ画面に出す字。そうでなければ nil。
    /// - Parameter pick: AirPods Spatial Audio で選んであって、入っているものの並び。
    func title(on state: ETSpatialState, keeping current: ETSurroundLayout?, pick: ETSurroundLayout?) -> String? {
        switch state {
        case .away: return nil
        case .speakers: return isLive ? "From Chain" : nil
        case .on, .off: return pick == nil ? layout(keeping: current).map { "From Chain · \($0.name)" } : nil
        }
    }
}
