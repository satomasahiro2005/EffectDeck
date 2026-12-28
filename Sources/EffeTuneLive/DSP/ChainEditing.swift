//  ChainEditing.swift
//  鎖をいじるときの決まりごと。**Foundationだけ。**
//
//  EffeTuneDSPから出した。あちらはosとet_*とAU/JSFXのhostに触るので、単体テストのバンドルに
//  入れられない。判断だけをここへ置き、EffeTuneDSPは並びを渡して答えを受け、Cやhostへ渡す
//  （PipelineAnalysis.swiftと同じ分け方）。試すのはTests/Unit/ChainEditingTests.swift。
//
//  持っているもの:
//    - 既定の鎖（Level Meter 1本）と、それを残さない決まり
//    - プリセットを足すときの組み立て（上流 preset-manager.js addPresetToPipeline）
//    - 外部の段（AU/JSFX）の身元がぶつかったときの付け直し
//    - 上流が受けないChに置かれた段（descriptorでは切で渡す）
//    - 選択肢の値の読み方と、資産を送り直さないと効かない値の位置
//    - descriptorの中身（Cの型へ写すのはEffeTuneDSPの1か所だけ）
//    - 鎖の段（ETChainNode）から渡す形（PipelineStore.Loaded）への写し

import Foundation

enum ETChainEditing {

    // MARK: - 既定の鎖

    /// 何も無いときに置く1本。restore()の既定とresetToDefault()が同じものを指すように、
    /// 型名はここだけに書く。
    static let defaultType = "LevelMeterPlugin"

    /// いま並んでいるのが既定そのもの（Level Meter 1本）か。
    static func isDefaultChain(types: [String]) -> Bool {
        types.count == 1 && types[0] == defaultType
    }

    /// 端末（pipeline.lastとiCloud）へ残してよいか。
    ///
    /// **restore()が置いた既定の1本は残さない。**「まだ何も残していない（hasSavedが偽）」かつ
    /// 「並んでいるのが既定そのもの」は、人が組んだ鎖ではなくrestore()の第二の枝が置いたものしか
    /// ありえない。これを書くと2つ壊れる:
    ///   - iCloud側の鎖がLevel Meter 1本で上書きされる（CloudMirror）
    ///   - "pipeline.last"が埋まるので、遅れて降りてくる鎖を受ける口
    ///     （CloudMirror.seedの「手元が空の鍵だけ」）が閉じる
    /// 人が消して既定に戻した場合はhasSavedが真なので残す。
    static func shouldPersist(types: [String], hasSaved: Bool) -> Bool {
        !(isDefaultChain(types: types) && !hasSaved)
    }

    // MARK: - 並べ替える

    /// 行を動かしたあとの並び。要素は元の添字で、nil は新しく挿す終端（rootReset）。
    ///
    /// **閉じた組には何も出入りしない。**鎖は平らな並びで、Section は次の Section か終端まで
    /// 続く。だから閉じた組の後ろへ段を動かすと、その組の一員と数えられて行ごと消える。前は
    /// 消えないように組を開いていたので、閉じたプリセットを越えて並べ替えるたびに開いて、中へ
    /// 入っていた。いまは組の終わりに終端を挿して外に置く。中へ入れたいときは先に開く。
    ///
    /// - Parameters:
    ///   - closed: その Section が閉じているか（Section 以外の値は見ない）。
    ///   - moving: 動かす段。閉じた組を動かすときは、隠れている配下も入れて渡す。
    ///   - destination: 動かす前の並びでの差し込み位置（Array.move(fromOffsets:toOffset:) と同じ）。
    static func reordered(roles: [ETItemRole], closed: [Bool], moving: IndexSet,
                          to destination: Int) -> [Int?] {
        precondition(roles.count == closed.count)
        // もともと閉じた組の中に居た段。これだけは中に居続けてよい。
        var inside = Set<Int>()
        var shut = false
        for i in roles.indices {
            switch roles[i] {
            case .section:   shut = closed[i]
            case .rootReset: shut = false
            case .effect:    if shut { inside.insert(i) }
            }
        }

        let moved = moving.filter { roles.indices.contains($0) }
        let before = roles.indices.filter { $0 < destination && !moving.contains($0) }
        let after = roles.indices.filter { $0 >= destination && !moving.contains($0) }

        var order: [Int?] = []
        shut = false
        for i in before + moved + after {
            switch roles[i] {
            case .section:   shut = closed[i]
            case .rootReset: shut = false
            case .effect:
                if shut && !inside.contains(i) {
                    order.append(nil)
                    shut = false
                }
            }
            order.append(i)
        }
        let keep = ETRootResetRule.keep(roles: order.map { $0.map { roles[$0] } ?? .rootReset })
        return order.indices.filter { keep[$0] }.map { order[$0] }
    }

    // MARK: - プリセットを足す

    /// プリセットを足すときに、どこへ何を差し込むか。
    struct PresetInsertion {
        /// 差し込む位置（鎖の添字）。
        let target: Int
        /// 差し込むもの。先頭のSection・中身・要るときだけ閉じる名前の無いSection。
        let items: [PipelineStore.Loaded]
    }

    /// プリセットを**いまの鎖へ足す**ときの組み立て。置き換えない。
    ///
    /// 上流 preset-manager.js:78 addPresetToPipeline と同じ:
    ///   1. 先頭にSectionを1本。名前（cm）はプリセット名（:95-105）
    ///   2. その後ろにプリセットの中身（:165）
    ///   3. **挿入先の次がSectionでなく、末尾でもないなら**、終端用の名前の無いSectionを
    ///      もう1本（:149-160, :166-168）。後ろにあった鎖がこのプリセットの組に巻き込まれない
    ///      ように切る
    ///
    /// - Parameters:
    ///   - roles: いまの鎖の役目（ETChainNode.role）。
    ///   - index: 差し込む位置。nilなら末尾（上流のinsertionIndex = nullと同じ）。範囲の外は寄せる。
    ///   - makeID: 外部の段に付ける新しい身元。
    static func presetInsertion(named name: String,
                                items: [PipelineStore.Loaded],
                                at index: Int?,
                                roles: [ETItemRole],
                                makeID: () -> String = { UUID().uuidString }) -> PresetInsertion {
        let target = min(max(index ?? roles.count, 0), roles.count)

        // **channelSpecは-1（Stereo）。**0はLeftで、ここに0を入れていたせいでプリセットを
        // 読むだけでRoutingが既定から外れ、触っていないのに「Reset routing」が生えていた。
        var out: [PipelineStore.Loaded] = [section("")]
        out[0].sectionName = name

        for var item in items {
            if !item.externalID.isEmpty {
                // プリセットを足すと新しいprocessorを作る。プリセットに入っていた身元を使い回すと、
                // 2枚のカードが1つのAU・1つのパラメータの木・1つの外部の席を取り合う。
                item.externalInstanceID = makeID()
            }
            out.append(item)
        }

        // 末尾に足すなら閉じる必要が無い（その先に何も無い）。
        // 次が既にSectionならそれが区切りになるので、重ねない。
        // **終端（rootReset）も区切り。**見ないと名前の無いSectionが配下を持たないまま終端の前に
        // 残り、終端を保存するようになってからは再起動しても消えない。上流の終端は名前の無い
        // Sectionそのものなので、上流の「次がSectionなら」に当たる。
        if target < roles.count && roles[target] == .effect {
            out.append(section(""))
        }
        return PresetInsertion(target: target, items: out)
    }

    /// 素のSection。入っていて、鎖の形は既定（0→0、Stereo）。
    private static func section(_ name: String) -> PipelineStore.Loaded {
        PipelineStore.Loaded(spec: ETSection.spec, values: [], enabled: true,
                             inputBus: 0, outputBus: 0, channelSpec: -1,
                             sectionName: name)
    }

    // MARK: - 1段を足す

    /// 足したものを落とした先。位置は鎖の添字（行番号ではない）。
    enum AddTarget: Equatable {
        case end          // ピッカー・末尾の帯・出力補正の行・背面・空の鎖・左の一覧の末尾/出力補正
        case card(Int)    // その段のカードの上（右の鎖。1列も2列も）
        case gap(Int)     // その段の手前の隙間（左の一覧の onInsert）
        /// Section の見出しの行の真下の隙間（左の一覧の onInsert）。`next` はその下の行の添字（無ければ末尾）。
        /// 段はその Section のカードに落としたのと同じ（空の組にも入る。下の行が組の中の段なら `.gap(next)` と同じ）。プリセットは `.gap(next)` と同じ。
        case head(section: Int, next: Int?)

        /// プリセットはどこへ落としても組を作るので位置だけ使う（今までと同じ）。
        var presetIndex: Int? {
            switch self {
            case .end: return nil
            case .card(let i), .gap(let i): return i
            case .head(_, let next): return next
            }
        }
    }

    struct Addition: Equatable {
        /// 差し込む位置（今の並びの添字）。印を挿すなら印がここ、段はその次。
        let index: Int
        /// 段の直前に rootReset を挿すか。
        let leavesSection: Bool
    }

    /// **足したものは組に入れない。**例外は組のカード（見出しか配下）に落としたときだけ。
    ///
    /// - 末尾・組でない段の手前: 末尾の組が開いたままなら rootReset を挟んで組の外へ
    /// - 配下の段の上・手前: その段の手前へ。組に入ったまま（root の段なら root のまま）
    /// - Section の札の上: その組の頭へ（空の Section にも足せるように）
    /// - Section の手前（隙間）: 前の組に入らないよう組の外へ
    /// - Section の見出しの真下（`.head`）: Section の札に落としたのと同じ（段だけ。左の一覧）
    /// - 足すのが Section 自身なら位置を寄せるだけ（Section は組の配下にならない）
    ///
    /// 印が指されたら（UIからは来ない）、並べて置かないよう後ろへ送る。
    static func addition(roles: [ETItemRole], adding role: ETItemRole,
                         to target: AddTarget) -> Addition {
        let n = roles.count
        func clamp(_ i: Int) -> Int { min(max(i, 0), n) }
        var index: Int
        switch target {
        case .end:
            index = n
        case .card(let i):
            index = clamp(i)
            if role == .effect, index < n, roles[index] == .section {
                return Addition(index: index + 1, leavesSection: false)
            }
            if index < n, roles[index] == .effect { return Addition(index: index, leavesSection: false) }
        case .gap(let i):
            index = clamp(i)
            if index < n, roles[index] == .effect { return Addition(index: index, leavesSection: false) }
        case .head(let s, let next):
            if role == .effect, roles.indices.contains(s), roles[s] == .section {
                return Addition(index: s + 1, leavesSection: false)
            }
            return addition(roles: roles, adding: role, to: next.map { AddTarget.gap($0) } ?? .end)
        }
        guard role == .effect else { return Addition(index: index, leavesSection: false) }

        while index < n, roles[index] == .rootReset { index += 1 }
        // 印の後ろの段の手前は、もう root。
        if index < n, roles[index] == .effect { return Addition(index: index, leavesSection: false) }
        var after = roles
        after.insert(.effect, at: index)
        let leaves = ETRootResetRule.insertion(roles: after,
                                               enabled: Array(repeating: true, count: after.count),
                                               at: index) != nil
        return Addition(index: index, leavesSection: leaves)
    }

    // MARK: - 外部の段の身元

    /// 保存した鎖・共有リンクから外部の段を戻すときの身元。
    ///
    /// 入っていた身元をそのまま使う（host側の状態と結び付いている）。ただし空か、
    /// **既に鎖に居る外部の段と同じなら新しく作る。**同じ身元の段が2つあると、
    /// 1つのAU・1つの外部の席を2枚のカードが取り合う。
    static func externalInstanceID(requested: String,
                                   taken: Set<String>,
                                   makeID: () -> String = { UUID().uuidString }) -> String {
        guard !requested.isEmpty, !taken.contains(requested) else { return makeID() }
        return requested
    }

    // MARK: - 上流が受けないCh

    static let bassExtenderType = "BassExtenderPlugin"
    /// BassManagementDesigners.typeと同じ字（あちらはSwiftUIを連れてくるのでここからは引けない）。
    static let bassManagementType = "BassManagementPlugin"
    static let adaptivePredictionType = "AdaptivePredictionEffectPlugin"
    static let justIntonationType = "JustIntonationPlugin"
    static let modeSwapType = "ModeSwapPlugin"
    static let speakerVirtualizerType = "SpeakerVirtualizerPlugin"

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
    static func isChannelBypassed(type: String, channelSpec: Int8) -> Bool {
        switch type {
        case bassExtenderType, justIntonationType, modeSwapType, speakerVirtualizerType:
            return !(channelSpec == -1 || channelSpec >= 16)
        case bassManagementType:
            return channelSpec != -2
        case adaptivePredictionType:
            return channelSpec == -2
        default:
            return false
        }
    }

    /// 無音を入れても音を出し続ける段か（上流の temporalCapability 'must-process'）。
    /// いまは Adaptive Prediction だけ。Autonomy が高いか Hold のとき、入力が無くても鳴り続ける。
    static func mustProcessWhileSilent(type: String) -> Bool {
        type == adaptivePredictionType
    }

    /// 鎖に、無音でも回し続けなければならない段があるか。入れていて、受けるチャンネルに居る段だけ。
    /// PowerGate.idleSeconds(mustProcess:) へ渡す。
    static func chainMustProcess(_ nodes: [ETChainNode]) -> Bool {
        nodes.contains {
            $0.enabled && mustProcessWhileSilent(type: $0.spec.type)
                && !isChannelBypassed(type: $0.spec.type, channelSpec: $0.channelSpec)
        }
    }

    // MARK: - 選択肢と資産

    /// 選択肢のparamから、いま選ばれている綴りを引く。読めなければ"auto"。
    ///
    /// **値は`param.offset`の位置から読む。**並びの何番目か（paramsの添字）ではない。
    /// 配列のparamが前にあると、並びの位置とfloatの並びの位置はずれる。
    /// enumerationの値は選択肢の添字なので、そこから戻す。
    static func choice(_ key: String, params: [ETParam], values: [Float]) -> String {
        guard let p = params.first(where: { $0.key == key }),
              case .enumeration(let options) = p.kind,
              values.indices.contains(p.offset) else { return "auto" }
        let v = values[p.offset]
        // Int(_:) は NaN と無限で落ちる。
        guard v.isFinite else { return "auto" }
        let n = Int(v.rounded())
        return options.indices.contains(n) ? options[n] : "auto"
    }

    /// 資産を送り直さないと効かない値の鍵（IR Reverb）。
    ///
    /// カーネルはこの3つを読まない（ir_reverb/kernel.cppがparams_から読むのはpreDelayと
    /// wetLevelとdryだけ）。畳み込みの形はbeginAssetに渡すAssetBeginInfoで決まるので、
    /// 選び直したら送り直す。
    static let assetConfigKeys: Set<String> = ["cm", "lt", "cr"]

    /// その段で、資産を送り直さないと効かない値の位置。素材を持っていない段は空。
    static func assetConfigOffsets(params: [ETParam], irId: String) -> Set<Int> {
        guard !irId.isEmpty else { return [] }
        return Set(params.filter { assetConfigKeys.contains($0.key) }.map(\.offset))
    }

    /// engineが回さない段（processedWidthが0）へIRを送ろうとしたときに出す1行。
    /// ETIRPreparation.resolveが幅0を断る文と同じ（カードから入れたときに赤字で出るもの）。
    static let unroutedAssetLine = "The selected audio channels are not available."

    /// 送り直した（EffeTuneDSP.reloadAsset）あと、カードに残す1行（assetInfo）。
    ///
    /// - 送れた: その1行
    /// - **engineが回さない段（幅0）: 理由の1行。前の行は残さない。**入れ直しはinstanceを作り直した後
    ///   （出力先の切り替え）に走り、資産はinstanceと一緒に消えている。nilにするとカードは「Loaded」と出す
    /// - 幅はあるのに送れなかった: 前のまま（選び直しをresolveが断った回は、送る前に止まるので
    ///   前の資産がカーネルに残って鳴っている）
    static func assetLineAfterReload(sent: String?, previous: String?, processedWidth: Int) -> String? {
        if let sent { return sent }
        if processedWidth < 1 { return unroutedAssetLine }
        return previous
    }

    // MARK: - descriptor

    /// 音のスレッドへ渡す1段。ETPipeline.hのETPipeNodeと同じ並び。
    /// **Cの型へ写すのはEffeTuneDSP.pipeNodesの1か所だけ。**
    struct Descriptor: Equatable {
        enum Kind: Equatable {
            case native
            case external
        }
        var instance: UInt32
        /// 0 = 切、1 = 入、**2 = 入だが数に入れない**（図に重ねるための探り）。
        var enabled: UInt8
        var inputBus: UInt8
        var outputBus: UInt8
        var channelSpec: Int8
        var sectionGate: UInt8
        var kind: Kind
        var externalIndex: UInt8
    }

    /// 鎖を、音のスレッドへ渡す並びにする。publish()とrepublish()が同じものを出す。
    ///
    /// - instanceを持たない段（Section・rootReset・作れなかった段）は落ちる。外部の段は
    ///   instanceを持たないが落とさない（external callback nodeになる）。上流もSectionを
    ///   descriptorに入れない（dsp-pipeline-descriptor.js:194-198）
    /// - 探り（`probes`、段のid → 探りのinstance）は相手の**直前**に置く。engine.cpp:917は
    ///   descriptorの順に回すので、直前の段が見ている音 = その段に入る音。入口のbusに置き、
    ///   enabled 2（人が置いた段ではないので「動いている数」に入れない）
    /// - 出口の探り（`afterProbes`）は相手の**直後**に置く。直後の段が見ている音 = その段から
    ///   出た音。上流のオーバーレイが段の前後で横取りするのと同じ位置
    ///   （plugins/audio-processor.js:5142-5157 が入口、:5275-5307 が出口）。出口のbusに置き、
    ///   enabled 2。探りを付けるのは入口と出口が同じbusの段だけ（EffeTuneDSP.syncProbes）
    /// - PEQ の相方（`companions`、段のid → 相方のinstance）は本体の**直後**・出口の探りの前。
    ///   enabled 2、本体と同じbus・channelSpec・sectionGate。本体が切・Chで外れているときは載せない
    /// - 上流が受けないChの段は切で渡す（isChannelBypassed）
    static func descriptors(chain: [ETChainNode], probes: [UUID: UInt32],
                            afterProbes: [UUID: UInt32] = [:],
                            companions: [UUID: UInt32] = [:]) -> [Descriptor] {
        var out: [Descriptor] = []
        out.reserveCapacity(chain.count * 3)
        for n in chain where n.instance != 0 || n.isExternal {
            if let probe = probes[n.id] {
                out.append(Descriptor(instance: probe,
                                      enabled: 2,
                                      inputBus: n.inputBus,
                                      outputBus: n.inputBus,
                                      channelSpec: n.channelSpec,
                                      sectionGate: n.sectionGate,
                                      kind: .native,
                                      externalIndex: 0))
            }
            let bypassed = isChannelBypassed(type: n.spec.type, channelSpec: n.channelSpec)
            out.append(Descriptor(instance: n.isExternal ? 0 : n.instance,
                                  enabled: n.enabled && !bypassed ? 1 : 0,
                                  inputBus: n.inputBus,
                                  outputBus: n.outputBus,
                                  channelSpec: n.channelSpec,
                                  sectionGate: n.sectionGate,
                                  kind: n.isExternal ? .external : .native,
                                  externalIndex: n.externalIndex))
            // PEQ の相方（音量に追従する PEQ の2台目。ETPEQBlend）。本体の直後・出口の探りの前
            // （出口の探りに2台を通った音を見せる）。enabled 2 で、本体と同じ bus・Section の gate。
            // 本体が切・Ch で外されているときは載せない（切で渡すと publish の数え方が狂う）。
            if let companion = companions[n.id], n.instance != 0, !n.isExternal, n.enabled, !bypassed {
                out.append(Descriptor(instance: companion,
                                      enabled: 2,
                                      inputBus: n.outputBus,
                                      outputBus: n.outputBus,
                                      channelSpec: n.channelSpec,
                                      sectionGate: n.sectionGate,
                                      kind: .native,
                                      externalIndex: 0))
            }
            if let probe = afterProbes[n.id] {
                out.append(Descriptor(instance: probe,
                                      enabled: 2,
                                      inputBus: n.outputBus,
                                      outputBus: n.outputBus,
                                      channelSpec: n.channelSpec,
                                      sectionGate: n.sectionGate,
                                      kind: .native,
                                      externalIndex: 0))
            }
        }
        return out
    }
}

// MARK: - 鎖の段から渡す形へ

extension PipelineStore.Loaded {
    /// 鎖の1段を、書く手前の形へ写す。**書くのはLoadedの側だけ**（PipelineForm.swift）。
    init(_ node: ETChainNode) {
        self.init(spec: node.spec,
                  values: node.values,
                  enabled: node.enabled,
                  inputBus: node.inputBus,
                  outputBus: node.outputBus,
                  channelSpec: node.channelSpec,
                  sectionName: node.sectionName,
                  irId: node.irId,
                  display: node.display,
                  design: node.design,
                  externalID: node.externalID ?? "",
                  externalInstanceID: node.externalInstanceID,
                  externalState: node.externalState,
                  isRootReset: node.isRootReset,
                  automation: node.automation)
    }
}

extension PipelineStore {
    /// ショート形式。共有リンクとプリセットに使う。中身はPipelineForm.swiftのLoaded版が書く。
    static func shortForm(_ chain: [ETChainNode]) -> [[String: Any]] {
        shortForm(chain.map { Loaded($0) })
    }

    /// ロング形式。ファイルに書き出すときに使う。
    static func longForm(_ chain: [ETChainNode]) -> [String: Any] {
        longForm(chain.map { Loaded($0) })
    }
}
