//  OutputCorrection.swift
//  出力補正（Output Correction）の持ち主。入切・落ち着いた出力先・出力先ごとの紐付け・いま入っているもの。
//
//  出力補正は、使う人の鎖（EffeTuneDSP.chain）の後ろに付く固定の層。出力先ごとにユーザープリセットを
//  1 つ紐付け（名前で指すだけで、写しは持たない）、入れるときにそのプリセットの中身をその場で読む。
//  出力先が替わる・紐付けを替える・紐付けたプリセットを上書きすると読み直す。main には触らない。
//  段そのものは EffeTuneDSP.correction に入っていて、入れ替えは EffeTuneDSP.load が行う。
//
//  何をやるか（読む・外す・名前だけ直す）は ETLayerPolicy.step が決める（ChainLayer.swift）。入切・
//  出力先の確定・紐付けの変更・プリセットの変更・リモートの出入り・DSP の用意のどれが起きても、
//  ここは状態を直して reconcile() を 1 回呼ぶだけ。
//
//  AirPods Spatial Audio で広げる層は別の持ち主（OutputSurround）。あちらを替えてもここは読み直さない。
//  多チャンネルで鳴らしている間、補正を全部のチャンネルに掛けるのは、段の回し方の話（ETStageRun）で、
//  読んだ中身は変えない。
//
//  紐付けは端末の UserDefaults にだけ持つ（ETOutputCorrectionStoreCore）。iCloud とバックアップへは出さない。
//  プリセットの名前の付け替え・削除には PresetStoreCore が紐付けを付いていかせる。
//
//  **ここから AudioIO.shared に触らない。**最初に作られるのは AudioIO の初期化の中
//  （prepare → dspPrepared）で、触ると static の初期化が自分を待って止まる。

import Foundation

@MainActor
final class OutputCorrection: ObservableObject {

    static let shared = OutputCorrection()

    /// 層の入切。既定は切。端末にだけ残す。
    @Published private(set) var isOn: Bool
    /// 落ち着いた出力先。鎖の下の行に名前を出す。
    @Published private(set) var device: ETOutputCorrectionDevice?
    /// 出力先ごとの紐付け（在るプリセットのものだけ）。鎖の下の行と出力補正のシート（OutputCorrectionView）が読む。
    /// プリセットの中身はここでは持たない。シートが出力先ごとに PresetStore から読む（全部の出力先の分が要るので）。
    @Published private(set) var bindings: [ETOutputCorrectionBinding] = []

    /// つないだことのある出力先。外しても残る。
    @Published private(set) var known: [ETKnownOutput] = []

    /// PC の鎖を編集している間（RemoteMirror が知らせる）。補正は外す。
    private var remote = false

    /// dsp.correction に入っているもの。
    private let slot = ETLayerSlot(.correction)

    private let core: ETOutputCorrectionStoreCore

    /// プリセットを読むだけ（patch は空で、書かない）。PresetStore.shared は使わない：
    /// 最初の読み込みは AudioIO の初期化の中（prepare → dspPrepared）で走る。
    private let presets: PresetStoreCore

    private init() {
        // 入れ物だけを読む。AudioIO にも EffeTuneDSP にもここでは触らない。
        core = ETOutputCorrectionStoreCore(storage: UserDefaults.standard)
        presets = PresetStoreCore(storage: UserDefaults.standard, patch: { _, _ in })
        isOn = core.isOn
        device = core.currentDevice
        // 前の版は、紐付けていない出力先を最後の 1 台しか覚えていなかった。
        if let last = core.currentDevice { core.remember(last) }
        known = core.known()
        bindings = core.bindings(existing: Set(presets.names))
    }

    /// その出力先が空間オーディオに対応しているか。外れている間も同じ。
    func support(for key: String) -> ETSpatialSupport { known.first { $0.device.key == key }?.support ?? .unknown }

    /// その出力先に紐付けたプリセットの名前（保存してあるまま。`フォルダ/名前`）。無ければ nil。
    func preset(for key: String) -> String? { bindings.first { $0.key == key }?.preset }

    // MARK: - 起きたこと

    /// 層の入切。鎖の下の行の電源から。
    func setOn(_ on: Bool) {
        guard on != isOn else { return }
        core.setOn(on)
        isOn = on
        reconcile(cause: on ? "on" : "off")
    }

    /// いまの出力先で空間オーディオが入になっているのを見た（AudioIO）。名前からの推測では呼ばない。
    func noteSpatial() {
        guard let device, support(for: device.key) != .confirmed else { return }
        core.remember(device, spatial: true)
        refreshBindings()
    }

    /// つないだことのある出力先を一覧から外す。割り当ても消える。いまの出力先は外さない。
    func forget(_ d: ETOutputCorrectionDevice) {
        guard d.key != device?.key else { return }
        core.forget(d.key)
        refreshBindings()
    }

    /// 出力先が落ち着いた（AudioIO の .switched）。覚えて、入っていれば紐付けたプリセットを読み直す。
    /// 前の出力先と同じプリセットでも読み直す。
    func deviceSettled(_ d: ETOutputDevice) {
        guard let next = Self.entryDevice(d) else { return }
        core.setCurrentDevice(next)
        core.remember(next)
        if device != next { device = next }
        refreshBindings()
        // 切り替えは入れ替えが無くても（切・リモート中・紐付け無し）1 行残す。
        reconcile(cause: "switch", always: true)
    }

    /// 落ち着いている出力先の名前が変わった（設定で付け直したなど）。名前だけ出し直す。読み直さない。
    func deviceSeen(_ d: ETOutputDevice) {
        guard let next = Self.entryDevice(d), device?.key == next.key, device != next else { return }
        core.setCurrentDevice(next)
        core.remember(next)
        device = next
        refreshBindings()
    }

    /// 出力先にプリセットを紐付ける。nil なら外す。出力補正のシート（OutputCorrectionView）の選ぶ画面から。
    /// 切のときは書くだけ（鳴らすのは入のときだけ）。
    func bind(_ d: ETOutputCorrectionDevice, preset: String?) {
        core.bind(d, preset: preset)
        refreshBindings()
        reconcile(cause: "bind")
    }

    /// ユーザープリセットが変わった（PresetStore の書き替えのたび）。
    /// 紐付けたプリセットの上書き・付け替え・削除なら、reconcile が中身の印で読み直すかを決める。
    func presetsChanged() {
        refreshBindings()
        reconcile(cause: "preset")
    }

    /// PC の鎖の編集に入った・出た（RemoteMirror）。
    func setRemote(_ on: Bool) {
        guard on != remote else { return }
        remote = on
        reconcile(cause: on ? "remote" : "local")
    }

    /// 全部消した（ETFactoryReset）。入切と紐付けを入れ物から読み直す。
    /// 落ち着いている出力先はいまの事実なので、覚え直す。
    func reloadAfterReset() {
        isOn = core.isOn
        if let device {
            core.setCurrentDevice(device)
            core.remember(device, spatial: support(for: device.key) == .confirmed)
        }
        refreshBindings()
        reconcile(cause: "reset", always: true)
    }

    /// DSP を用意した（EffeTuneDSP.prepare の restore() の後）。
    /// 組み直し（レートの変更など）では、入っているものはそのまま残る（段は rebuildAll が作り直してある）。
    func dspPrepared() {
        reconcile(cause: "prepared")
    }

    // MARK: - 段取り

    /// 覚えている出力先と紐付けを読み直す。変わったときだけ出し直す。
    private func refreshBindings() {
        let all = core.known()
        if all != known { known = all }
        let next = core.bindings(existing: Set(presets.names))
        if next != bindings { bindings = next }
    }

    private func reconcile(cause: String, always: Bool = false) {
        let step = slot.reconcile(isOn: isOn, isRemote: remote, wanted: wanted) { target in
            presets.form(named: target.preset).map { PipelineStore.parse($0, catalog: ETCatalog) } ?? []
        }
        guard step != nil || always else { return }
        // **uid は出さない**（鍵にも入っているので鍵も出さない）。
        slot.record(step, cause: cause, detail: "kind=\(device?.kind ?? "-") name=\(device?.name ?? "-")"
            + " oc=\(isOn ? "on" : "off")")
    }

    /// 落ち着いた出力先に紐付いた、在るプリセット。無ければ nil。
    private func wanted() -> ETLayerTarget? {
        guard let device, let name = preset(for: device.key), let form = presets.form(named: name) else { return nil }
        return ETLayerTarget(device: device.key, preset: name, stamp: ETLayerTarget.stamp(form))
    }

    /// 出力先を入れ物の形へ。鍵の無い口（HFP など）は nil。
    private static func entryDevice(_ d: ETOutputDevice) -> ETOutputCorrectionDevice? {
        guard let key = d.key else { return nil }
        return ETOutputCorrectionDevice(key: key, name: d.name, kind: d.kind.rawValue)
    }
}
