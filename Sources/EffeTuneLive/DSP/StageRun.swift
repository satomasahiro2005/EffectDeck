//  StageRun.swift
//  段が、いまの出力でどう回るか。**Foundation だけ**（StageRunTests）。
//
//  **決めるのはここだけ。**エンジンへ渡す形・カードの見た目・資産を作る幅・動いている数は、どれも
//  ETStageRun.resolve の答えを使う。前は、受けない Ch・無いチャンネル・処理する幅・全部に掛ける型を
//  別々の所で決めていて、カードは外れていると言うのに回っている段や、2ch で設計したまま 12ch で
//  回る段があった。
//
//  何本を回すかの式そのもの（engine.cpp の写し）は ETChannel.processedWidth。

import Foundation

/// 層の段から見える出力（ETOutputPlan.bus）。
struct ETLayerBus: Equatable {
    /// 段から見える本数。
    var channels: Int
    /// エンジンが回している本数。出口だけで広げている間、鎖から見える本数はこれより少ない。
    var engine: Int
    /// Stereo に置いた段を、全部のチャンネルへ掛けるか（多チャンネルで鳴らしている間の出力補正）。
    var widens = false
    /// 層ごと休むか。多チャンネル用に組んだ鎖は、AirPods Spatial Audio の行が入っている間、選んだものに
    /// 譲る（EffeTuneDSP.bus）。**段ごとには譲らない。**読み込んだプリセットの一部だけが掛かった音になる。
    var yields = false

    init(channels: Int, engine: Int? = nil, widens: Bool = false, yields: Bool = false) {
        self.channels = channels
        self.engine = engine ?? channels
        self.widens = widens
        self.yields = yields
    }
}

struct ETStageRun: Equatable {

    enum State: Equatable {
        case runs
        /// このエフェクトが受けない Ch に置いてある。上流も外す。
        case unsupported
        /// いまの出力に無いチャンネルを使う。
        case missing
        /// 鎖の下の行で選んだものに、鎖ごと譲っている。
        case yielded
    }

    var state = State.runs
    /// エンジンへ渡す Ch。
    var channelSpec: Int8 = -1
    /// 処理する本数。資産はこの幅で作る。エンジンが回さない Ch なら 0。
    var width = 2

    static func resolve(_ node: ETChainNode, on bus: ETLayerBus) -> ETStageRun {
        let type = node.spec.type
        let placed = bus.widens ? widened(type: type, channelSpec: node.channelSpec) : node.channelSpec
        // 見えている本数よりエンジンが広ければ、All のまま渡すと出口の全部に掛かる。前の 2 本だけにする。
        // カーネルが見るのは本数だけなので、All しか受けない型もこれで同じように回る。
        let spec: Int8 = placed == -2 && bus.channels < bus.engine ? -1 : placed
        var run = ETStageRun(state: .runs, channelSpec: spec,
                             width: ETChannel.processedWidth(spec: placed, engineChannels: bus.channels))
        guard node.role == .effect else { return run }
        // 測るだけの段は音を変えないので、休ませない（メーターが止まる）。
        if bus.yields, !node.spec.isAnalyzer {
            run.state = .yielded
        } else if isUnsupported(type: type, channelSpec: placed) {
            run.state = .unsupported
        } else if run.width == 0 || losesSound(node, channels: bus.channels) {
            run.state = .missing
        }
        return run
    }

    // MARK: - 上流が受けない Ch

    static let bassExtender = "BassExtenderPlugin"
    static let bassManagement = "BassManagementPlugin"
    static let adaptivePrediction = "AdaptivePredictionEffectPlugin"
    static let justIntonation = "JustIntonationPlugin"
    static let modeSwap = "ModeSwapPlugin"
    static let speakerVirtualizer = "SpeakerVirtualizerPlugin"
    static let spatialMapper = "SpatialMapperPlugin"

    /// 上流が受けないChに置かれた段。**descriptorではenabled 0で渡す**
    /// （カーネルを回さず、遅延もengineの合計に入らない）。
    ///
    /// 上流は plugin-execution-capabilities.js:37-89 でChをmodeに直し、
    /// supportedChannelModesに無ければbypassする（:91-110）。
    ///   Bass Extender   mono / stereo-pair（bass_extender.js:15-19）
    ///     → 既定（-1）と対（16以降）だけ。Allは幅によらず外す
    ///   Bass Management all（bass_management.js:15-19）→ All（-2）だけ
    ///   Adaptive Prediction mono / single / stereo-pair（adaptive_prediction_effect.js:21-24）
    ///     → All（-2）だけ外す。幅によらない（カーネルも 3ch 以上は素通し。kernel.cpp の process）
    ///   Just Intonation mono / stereo-pair（just_intonation.js:15-19）→ Bass Extender と同じ。
    ///     カーネルは 3ch 以上を素通しするのに遅延は申告したまま（kernel.cpp の process と
    ///     latencySamples）なので、外さないと他の経路だけが遅れる
    ///   Mode Swap       mono / stereo-pair（mode_swap.js:4-8）→ Just Intonation と同じ
    ///   Speaker Virtualizer stereo-pair（speaker_virtualizer.js の executionCapabilities）→ 同じ。
    ///     既定（-1）は出口がステレオなら対で、資産も 2 本の処理幅で組む
    /// 上流のbypassは入力をそのまま出力busへ渡す（offline-processor.js:878-879）。
    /// enabled 0はbusを移さないので、**入力と出力のbusが違う段だけ**音が食い違う。
    static func isUnsupported(type: String, channelSpec: Int8) -> Bool {
        switch type {
        case bassExtender, justIntonation, modeSwap, speakerVirtualizer:
            return !(channelSpec == -1 || channelSpec >= 16)
        case bassManagement:
            return channelSpec != -2
        case adaptivePrediction:
            return channelSpec == -2
        default:
            return false
        }
    }

    // MARK: - 音を送る先

    /// JSFX を足したときの Ch。3 本以上を出すスクリプトは行き先を自分で決めるので、All に置く。
    /// Stereo だと前の 2 本しか渡らず、分けて出したはずの音が、わけも出ないまま前の 2 本に戻る。
    static func initialChannel(scriptOutputs: Int) -> Int8 { scriptOutputs > 2 ? -2 : -1 }

    /// 行き先を自分で決める段（Matrix・Spatial Mapper・JSFX）が音を送るチャンネル（0 始まり）。
    /// 置いた Ch の中で処理するだけの段は nil。効くのは All に置いたときだけ。
    /// - Parameter scriptOutputs: JSFX が音を出すチャンネルの数（out_pin の数）。
    static func destinations(of node: ETChainNode,
                             scriptOutputs: (ETChainNode) -> Int = { _ in 2 }) -> Set<Int>? {
        guard node.role == .effect, node.channelSpec == -2 else { return nil }
        if node.isExternal {
            let count = node.externalID?.hasPrefix("jsfx:") == true ? scriptOutputs(node) : 2
            return Set(0..<min(ETAudioSessionRules.maxChannels, max(2, count)))
        }
        switch node.spec.type {
        case ETMatrixRoutes.type:
            return Set(ETMatrixRoutes.routes(node.design).keys.map { Int($0 & 0x0f) })
        case spatialMapper:
            return mapped(node)
        default:
            // All は「在るだけ全部」なので、それだけでは 3 本目より先を使ったことにならない。
            return nil
        }
    }

    /// その段が音を送る、3 本目より先のチャンネル（0 始まり）。入切は見ない。
    static func reach(of node: ETChainNode,
                      scriptOutputs: (ETChainNode) -> Int = { _ in 2 }) -> Set<Int> {
        guard node.role == .effect,
              !isUnsupported(type: node.spec.type, channelSpec: node.channelSpec) else { return [] }
        switch node.channelSpec {
        case 2...15:
            return [Int(node.channelSpec)]
        case 17...23:
            let first = Int(node.channelSpec - 16) * 2
            return [first, first + 1]
        default:
            return (destinations(of: node, scriptOutputs: scriptOutputs) ?? []).filter { $0 >= 2 }
        }
    }

    /// 行き先を自分で決める段が、その本数の出力では音を失うか。
    private static func losesSound(_ node: ETChainNode, channels: Int) -> Bool {
        guard let out = destinations(of: node), !out.isEmpty else { return false }
        // 行き先が 1 つも無い。回すと無音になる。
        if out.allSatisfy({ $0 >= channels }) { return true }
        // 3 本目より先へ配る Spatial Mapper を前の 2 本だけで鳴らすと、真ん中の音が小さくなり、響きが抜ける。
        return channels <= 2 && node.spec.type == spatialMapper && out.contains { $0 >= 2 }
    }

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
            for row in 0..<16 where !out.contains(row) {
                let at = matrix.offset + row * 16
                if node.values[at..<(at + inputs)].contains(where: { $0 != 0 }) { out.insert(row) }
            }
        }
        return out
    }

    // MARK: - 全部のチャンネルに掛ける

    /// 多チャンネルで回している間、Stereo の代わりに All で回す Ch。
    ///
    /// 出力補正と、新しく足した段に使う。Stereo のままだと前の 2 本にしか掛からず、AirPods の
    /// 補正なら前と横・後ろで音色が変わり、音量や EQ も前だけが動く。人が選んだ Ch
    /// （Left や 3+4）と、下の pairOnly の型は触らない。
    static func widened(type: String, channelSpec: Int8) -> Int8 {
        guard channelSpec == -1, !pairOnly.contains(type),
              !isUnsupported(type: type, channelSpec: -2) else { return channelSpec }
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
}

/// Section の札に出すこと。配下で入れてあるのに、いま掛かっていない段の数とわけ。
///
/// 段のカードはそれぞれがわけを出すが、Section を閉じると行ごと隠れる。
struct ETSectionRest: Equatable {
    let state: ETStageRun.State
    let count: Int
    let total: Int

    /// 入れてある段が全部外れている。
    var isWhole: Bool { count == total }

    /// 全部掛かっていれば nil。測るだけの段は音を変えないので数えない。
    init?(_ members: [ETChainNode]) {
        let on = members.filter { $0.role == .effect && $0.enabled && !$0.spec.isAnalyzer }
        let resting = on.filter { $0.run.state == .missing || $0.run.state == .yielded }
        guard let first = resting.first else { return nil }
        state = first.run.state
        count = resting.count
        total = on.count
    }
}
