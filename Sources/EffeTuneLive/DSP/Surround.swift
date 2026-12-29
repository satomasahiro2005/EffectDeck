//  Surround.swift
//  鎖が 3 本目より先を使っているとき、何本で回し、どう出すかの決まり。**Foundation だけ。**
//  AVAudioSession にも CoreAudio にも触らない（SurroundTests）。使うのは AudioIO と SpatialOutput。
//
//  多チャンネルで出すのは次の 2 つ。
//  - 鎖が 3 本目より先へ音を送っている。鎖ごと多チャンネルで回す。
//  - AirPods Spatial Audio が入っている。鎖は 2 本のままで、出口の手前で広げる。
//    鎖が自分で広げているときは重ねない。
//
//  - AirPods など、iOS が空間オーディオで描ける出力へは、畳まずにそのまま渡す（SpatialOutput）。
//  - それ以外の 2ch の出力（スピーカーなど）では、前の 2 本へ畳む。捨てると、センターへ回した
//    歌や、横・後ろへ配った響きが消える。
//  - 出力そのものが 3ch 以上ある機器では何もしない（これまでどおり本数を合わせて素通しする）。

import Foundation

/// 多チャンネルの並び。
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

    /// 2 本へ畳むときの係数。チャンネルごとに L へ・R へ の順。
    ///
    /// 前の左右に対して、センターと周りを -3dB で足し、全体を -3dB 下げる（ITU-R BS.775 の
    /// 足し方）。真ん中の歌は元と同じ大きさになる。LFE も捨てずに足す。
    var fold: [Float] {
        let front: Float = 0.7071, other: Float = 0.5
        return places.flatMap { place -> [Float] in
            switch place {
            case "L": return [front, 0]
            case "R": return [0, front]
            case "C", "LFE": return [other, other]
            default: return place.hasPrefix("L") ? [other, 0] : [0, other]
            }
        }
    }
}

enum ETSurround {

    static let spatialMapper = "SpatialMapperPlugin"

    /// 鎖の並び。2ch で足りるなら nil。
    ///
    /// - Parameter current: いま回している並び。**いったん多チャンネルになったら、段を切っただけでは
    ///   戻さない。**戻すと出口を作り直すので、入切して聴き比べるたびに音が切れる。
    ///   段を消せば戻る。
    /// - Parameter scriptOutputs: JSFX が音を出すチャンネルの数（out_pin の数）。
    static func layout(of nodes: [ETChainNode], current: ETSurroundLayout?,
                       scriptOutputs: (ETChainNode) -> Int = { _ in 2 }) -> ETSurroundLayout? {
        func used(_ nodes: [ETChainNode]) -> Set<Int> {
            nodes.reduce(into: []) { $0.formUnion(channels(of: $1, scriptOutputs: scriptOutputs)) }
        }
        // 並びは入れてある段だけで決める。切ってある 7.1.4 のプリセットが残っていても、
        // 4ch のプリセットは 4.0 で鳴らす。
        let live = used(nodes.filter { $0.enabled && $0.sectionGate != 0 })
        if !live.isEmpty { return live == [2, 3] ? .quad : .height714 }
        return used(nodes).isEmpty ? nil : current
    }

    /// 保存してあるプリセットの並び。3 本目より先を使わないなら nil（AirPods Spatial Audio には並べない）。
    /// JSFX が何本へ出すかは、読み込むまで分からないので 2 本とみなす。
    static func layout(of items: [PipelineStore.Loaded]) -> ETSurroundLayout? {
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
        return layout(of: nodes, current: nil)
    }

    /// その段が音を送る、3 本目より先のチャンネル（0 始まり）。入切は見ない。
    static func channels(of node: ETChainNode,
                         scriptOutputs: (ETChainNode) -> Int = { _ in 2 }) -> Set<Int> {
        guard node.role == .effect,
              !ETChainEditing.isChannelBypassed(type: node.spec.type, channelSpec: node.channelSpec)
        else { return [] }
        switch node.channelSpec {
        case 2...11:
            return [Int(node.channelSpec)]
        case 17...21:
            let first = Int(node.channelSpec - 16) * 2
            return [first, first + 1]
        case -2:
            // All は「在るだけ全部」なので、それだけでは増えない。2 本から先へ配る段だけを見る。
            if node.isExternal {
                let count = node.externalID?.hasPrefix("jsfx:") == true ? scriptOutputs(node) : 2
                return Set(2..<min(12, max(2, count)))
            }
            switch node.spec.type {
            case ETMatrixRoutes.type:
                let outputs = ETMatrixRoutes.routes(node.design).keys.map { Int($0 & 0x0f) }
                return Set(outputs.filter { (2...11).contains($0) })
            case spatialMapper:
                return mapped(node)
            default:
                return []
            }
        default:
            return []
        }
    }

    /// 多チャンネルで回している間、Stereo の代わりに All で置く Ch。
    ///
    /// 出力補正と、新しく足した段に使う。Stereo のままだと前の 2 本にしか掛からず、AirPods の
    /// 補正なら前と横・後ろで音色が変わり、音量や EQ も前だけが動く。人が選んだ Ch
    /// （Left や 3+4）と、下の pairOnly の型は触らない。
    static func widened(type: String, channelSpec: Int8) -> Int8 {
        guard channelSpec == -1, !pairOnly.contains(type),
              !ETChainEditing.isChannelBypassed(type: type, channelSpec: -2) else { return channelSpec }
        return -2
    }

    /// All で多チャンネルを回すと、1 組ずつ回したときと同じにならない型。
    ///
    /// 全部の型を 2ch と 12ch で回して比べた（2026-12-28、EffeTune 2.23.0。値は既定と、
    /// 範囲の中で動かしたものの 2 通り）。前の 2 本しか処理しない（響きやラジオの類）、
    /// 組の間で混ぜる、3ch 以上で素通しになる、チャンネルごとに乱れ方が変わる、のどれか。
    /// ここに無い型は、どのチャンネルにも 2ch のときと同じ処理が掛かった。
    static let pairOnly: Set<String> = [
        "AMRadioSimulatorPlugin", "AdaptivePredictionEffectPlugin", "BandwidthExtenderPlugin",
        "BassExtenderPlugin", "BluetoothSBCSimulatorPlugin", "CassetteArtifactsPlugin",
        "ChannelDividerPlugin", "CrossfeedFilterPlugin", "DattorroPlateReverbPlugin",
        "FDNReverbPlugin", "FIRCrossoverPlugin", "FMRadioSimulatorPlugin",
        "G726ADPCMSimulatorPlugin", "GSMFullRateSimulatorPlugin", "JustIntonationPlugin",
        "MDSimulatorPlugin", "MP3CodecSimulatorPlugin", "MSMatrixPlugin", "MatrixPlugin",
        "ModeSwapPlugin", "MultiChannelPanelPlugin", "NoiseBlenderPlugin", "OscillatorPlugin",
        "PhaseSelectEqPlugin", "RSReverbPlugin", "SWRadioSimulatorPlugin", "SpatialMapperPlugin",
        "StereoBlendPlugin", "TVAudioSimulatorPlugin", "TapeArtifactsPlugin", "TremoloPlugin",
        "TubeSimulatorPlugin", "VinylArtifactsPlugin", "VinylSimulatorPlugin", "WowFlutterPlugin",
    ]

    /// Spatial Mapper が実際に音を配る先。行が出力、列が入力の 16×16 が 3 枚（dm / fm / rm）。
    /// 列は入力の本数（ic）までしか使われない。既定は対角なので、ic が 2 なら 2 本のまま。
    private static func mapped(_ node: ETChainNode) -> Set<Int> {
        func param(_ key: String) -> ETParam? { node.spec.params.first { $0.key == key } }
        guard let ic = param("ic"), node.values.indices.contains(ic.offset) else { return [] }
        let inputs = min(16, max(1, Int(node.values[ic.offset])))
        var out: Set<Int> = []
        for key in ["dm", "fm", "rm"] {
            guard let matrix = param(key), matrix.count == 256,
                  node.values.count >= matrix.offset + 256 else { continue }
            for row in 2...11 where !out.contains(row) {
                let at = matrix.offset + row * 16
                if node.values[at..<(at + inputs)].contains(where: { $0 != 0 }) { out.insert(row) }
            }
        }
        return out
    }
}

/// 鎖を何本で回し、何本で出すか。
struct ETOutputPlan: Equatable {
    /// 多チャンネルの並び。nil は、これまでどおり出力の本数で回す。
    let layout: ETSurroundLayout?
    /// 畳まずに iOS へ渡し、空間オーディオで描かせる。
    let spatial: Bool
    /// 鎖は 2 本のままで、出口の手前で広げる（AirPods Spatial Audio）。
    let spreads: Bool
    /// エンジンを回す本数と、出口へ書く本数。
    let channels: Int
    let outputs: Int

    /// 2 本へ畳むか。
    var folds: Bool { layout != nil && !spatial }
    /// 鎖の段が使う並び。出口だけで広げているなら、鎖はステレオのつもりで動く。
    var chainLayout: ETSurroundLayout? { spreads ? nil : layout }

    /// - Parameters:
    ///   - layout: 鎖が使う並び（ETSurround.layout）
    ///   - hardware: 出力が名乗る本数
    ///   - canSpatialize: その出力で空間オーディオが効くか（AudioIO.canSpatialize）
    ///   - spread: AirPods Spatial Audio が入っていれば、そのプリセットの並び
    static func make(layout: ETSurroundLayout?, hardware: Int, canSpatialize: Bool,
                     spread: ETSurroundLayout? = nil) -> ETOutputPlan {
        let plain = ETAudioSessionRules.processingChannels(forOutputChannels: hardware)
        if plain <= 2, let layout {
            return ETOutputPlan(layout: layout, spatial: canSpatialize, spreads: false,
                                channels: layout.channels, outputs: canSpatialize ? layout.channels : 2)
        }
        if plain <= 2, canSpatialize, let spread {
            return ETOutputPlan(layout: spread, spatial: true, spreads: true,
                                channels: spread.channels, outputs: spread.channels)
        }
        return ETOutputPlan(layout: nil, spatial: false, spreads: false, channels: plain, outputs: plain)
    }
}
