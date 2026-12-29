//  OutputPlan.swift
//  何本で、どう出すか。**値だけで決まる判断の全部。**AVAudioSession にも画面にも触らない（OutputPlanTests）。
//  AudioIO は ETOutputSituation に事実を詰めて decide を呼び、答えのとおりに組むだけ。
//
//  **出力先の本数に合わせる。**
//  - 本物の多チャンネル出力（USB・HDMI など、3 本以上）には、その本数で出す。これが本筋。
//  - AirPods の空間オーディオは、多チャンネル出力を似せるもの。広げるプリセットを選んであるか、
//    鎖が 3 本目より先を使っているときだけ、多チャンネルで iOS へ渡す（SpatialOutput）。
//  - 2ch の出力には 2ch で出す。12 本を作って畳むことはしない。無いチャンネルを使う段は外れる。
//
//  広げるプリセット（鎖の下の行）と、多チャンネル用に組んだ鎖は重ねない。
//  - **AirPods では、行が入っていれば必ず選んだものが鳴る。**鎖は丸ごと休む（ETStageRun.State.yielded）。
//    前は鎖が勝っていて、プリセットを鎖で直して保存し、それを選んでも何も変わらなかった。
//  - 本物の多チャンネル出力では、鎖が勝つ。鎖はその機器の配線そのもの（帯域の分け方や、スピーカーごとの
//    補正）なので、行を入れただけで外すわけにいかない。

import Foundation

// MARK: - 出力

/// 空間オーディオに対応した出力か。**答える公開 API は無い。**isSpatialAudioEnabled は「対応していて、
/// 入になっている」ときだけ true で、false のときは対応していないのか、切ってあるだけなのかが分からない。
enum ETSpatialSupport: Equatable {
    /// 入になっているのを見た。**覚えておくのはこれだけ。**
    case confirmed
    /// 名前からそう見える。推測なので残さない。
    case guessed
    case unknown

    var isLikely: Bool { self != .unknown }

    /// - Parameter seen: この出力先で入になっているのを、前に見たか。
    init(seen: Bool, name: String) {
        self = seen ? .confirmed : ETOutputDevice.namesAirPods(name) ? .guessed : .unknown
    }
}

/// いまの出力の事実（AudioIO が AVAudioSession から読む）。
struct ETOutputPort: Equatable {
    /// 出力が名乗る本数。
    var channels: Int
    var support: ETSpatialSupport
    /// iOS が、いま空間オーディオで鳴らせると言っているか。
    var spatialOn: Bool

    init(channels: Int, support: ETSpatialSupport = .unknown, spatialOn: Bool = false) {
        self.channels = channels
        self.support = support
        self.spatialOn = spatialOn
    }

    /// - Parameters:
    ///   - device: 出力がその 1 つだけのとき。2 つ以上へ同時に出しているときや、決められない口は nil。
    ///   - enabled: isSpatialAudioEnabled。**耳に着けるもの以外では信じない。**本体のスピーカーも true を
    ///     返すが、この出口からは鳴らない。
    init(channels: Int, device: ETOutputDevice?, enabled: Bool, seen: Bool) {
        self.channels = channels
        guard let device, device.kind.isWorn else {
            support = .unknown
            spatialOn = false
            return
        }
        support = ETSpatialSupport(seen: seen || enabled, name: device.name)
        spatialOn = enabled
    }

    var state: ETSpatialState {
        if channels > 2 { return .speakers }
        guard support.isLikely else { return .away }
        return spatialOn ? .on : .off
    }
}

/// いまの出力が、多チャンネルをどう鳴らせるか。行・選ぶ画面・案内・数字が見る。
enum ETSpatialState: Equatable {
    /// 本物の多チャンネル出力（3 本以上）。
    case speakers
    /// 2ch の出力。空間オーディオにも対応していない。
    case away
    /// 対応しているが、コントロールセンターで切ってある。
    case off
    case on
}

// MARK: - 出し方

/// 出し方を決める材料。**ここに判断は入れない。**
struct ETOutputSituation: Equatable {
    var port: ETOutputPort
    /// 鎖が 3 本目より先をどう使っているか。
    var chain = ETChainReach()
    /// 鎖の下の行で選んであって、入っているプリセットの並び。AirPods と、本物の多チャンネル出力で別々に持つ。
    var airPods: ETSurroundLayout?
    var speakers: ETSurroundLayout?
    /// いまの出し方と、鳴らしているか。
    var plan = ETOutputPlan.stereo
    var running = false
    /// PC の鎖を編集しているか。
    var remote = false
    /// 空間オーディオを選ぶ画面（SurroundView）を開いているか。
    var choosing = false
    /// 画面の上に何か（コントロールセンターなど）がかぶさっているか。
    var covered = false
    var background = false

    /// コントロールセンターで空間オーディオが切ってあっても、多チャンネルで出すか。
    ///
    /// あの切り替えは、アプリが多チャンネルを出している間しか選べない。切られたらすぐステレオへ戻していた
    /// ころは、入れ直す場所ごと無くなって二度と戻せなかった（2026-12-29、実機）。だからといって
    /// 出し続けると、iOS が 2 本へ畳むだけなのに遅れが増える。**選ぶ画面を開いている間だけ出して、
    /// 入れ直せるようにする。**
    ///
    /// コントロールセンターを開いている間は、いま出している形を変えない。切った直後にその場で戻せる。
    var unlocks: Bool { !background && (choosing || covered && plan.spatial) }

    /// 多チャンネルのまま iOS へ渡すか。
    var simulates: Bool { port.support.isLikely && (port.spatialOn || unlocks) }
}

/// 何本で、どう出すか。
struct ETOutputPlan: Equatable {
    /// エンジンを回し、出口へ書く本数。
    let channels: Int
    /// 空間オーディオで似せている並び。多チャンネルのまま iOS へ渡す。nil は、出力の本数のまま。
    let layout: ETSurroundLayout?
    /// 出口の手前で広げている並び。鎖は 2 本のまま。
    let spread: ETSurroundLayout?

    static let stereo = ETOutputPlan(channels: 2)

    /// 出力の本数のまま。
    private init(channels: Int, spread: ETSurroundLayout? = nil) {
        self.channels = channels
        self.layout = nil
        self.spread = spread
    }

    /// 空間オーディオで似せる。
    private init(simulating layout: ETSurroundLayout, spreads: Bool) {
        channels = layout.channels
        self.layout = layout
        spread = spreads ? layout : nil
    }

    var spatial: Bool { layout != nil }
    var spreads: Bool { spread != nil }
    /// 鎖の段が使う並び。出口だけで広げているなら、鎖はステレオのつもりで動く。
    var chainLayout: ETSurroundLayout? { spreads ? nil : layout }

    /// その層の段から見える出力。
    func bus(for layer: ETChainLayer) -> ETLayerBus {
        switch layer {
        case .main:       return ETLayerBus(channels: spreads ? 2 : channels, engine: channels)
        case .surround:   return ETLayerBus(channels: channels)
        case .correction: return ETLayerBus(channels: channels, widens: spatial || spreads)
        }
    }

    /// **同じ状況なら、何度聞いても同じ答えになる。**組み直したあとに違う答えが出ると、組み直しが止まらない。
    static func decide(_ s: ETOutputSituation) -> ETOutputPlan {
        // PC の鎖を編集している間、鳴っているのは PC。こちらは、いまの形のまま動かさない。
        let held = s.remote

        // 1. 本物の多チャンネル出力。空間オーディオの入切は見ない。
        let hardware = ETAudioSessionRules.processingChannels(forOutputChannels: s.port.channels)
        if hardware > 2 {
            let pick = held ? s.plan.spread : s.chain.isLive ? nil : s.speakers
            return ETOutputPlan(channels: hardware, spread: pick.flatMap { $0.fits(hardware) ? $0 : nil })
        }

        // 2. AirPods で似せる。
        guard s.simulates else { return .stereo }
        if let pick = held ? s.plan.spread : s.airPods {
            return ETOutputPlan(simulating: pick, spreads: true)
        }
        if let own = held ? s.plan.chainLayout : s.chain.layout(keeping: s.running ? s.plan.chainLayout : nil) {
            return ETOutputPlan(simulating: own, spreads: false)
        }
        // 何も選んでいなくても、画面を開けばコントロールセンターで入れられるようにする。前の 2 本にだけ
        // 音を入れるので、切ってある間はステレオのまま聞こえ、入ったらステレオの口へ戻る。
        return !held && s.choosing && !s.port.spatialOn ? ETOutputPlan(simulating: .height714, spreads: true) : .stereo
    }
}
