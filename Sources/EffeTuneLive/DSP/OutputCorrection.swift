//  OutputCorrection.swift
//  出力補正（Output Correction）の持ち主。入切・落ち着いた出力先・出力先ごとの紐付け・いま入っているもの。
//
//  出力補正は、使う人の鎖（EffeTuneDSP.chain）の後ろに付く固定の層。出力先ごとにユーザープリセットを
//  1 つ紐付け（名前で指すだけで、写しは持たない）、入れるときにそのプリセットの中身をその場で読む。
//  出力先が替わる・紐付けを替える・紐付けたプリセットを上書きすると読み直す。main には触らない。
//  段そのものは EffeTuneDSP.correction に入っていて、入れ替えは EffeTuneDSP.loadCorrection が行う。
//
//  何をやるか（読む・外す・名前だけ直す）は ETOutputCorrectionPolicy.steps が決める
//  （OutputCorrectionCore.swift、OutputCorrectionTests）。入切・出力先の確定・紐付けの変更・
//  プリセットの変更・リモートの出入り・DSP の用意のどれが起きても、ここは状態を直して reconcile() を 1 回呼ぶだけ。
//
//  AirPods Spatial Audio（ETSurroundPick）もここが持ち、補正の前に付ける。こちらは出力先ごとではなく 1 つで、
//  空間オーディオが効く出力でだけ掛かる。出口の形が変わるので、いつ付けるかは AudioIO が組み直すときに
//  決める（willStart）。
//
//  紐付けは端末の UserDefaults にだけ持つ（ETOutputCorrectionStoreCore）。iCloud とバックアップへは出さない。
//  プリセットの名前の付け替え・削除には PresetStoreCore が紐付けを付いていかせる。
//
//  **ここから AudioIO.shared に触らない。**最初に作られるのは AudioIO の初期化の中
//  （prepare → dspPrepared）で、触ると static の初期化が自分を待って止まる。

import Foundation
import os

@MainActor
final class OutputCorrection: ObservableObject {

    static let shared = OutputCorrection()

    private let log = Logger(subsystem: "ai.nemut.effetune", category: "correction")

    /// 層の入切。既定は切。端末にだけ残す。
    @Published private(set) var isOn: Bool
    /// 落ち着いた出力先。鎖の下の行に名前を出す。
    @Published private(set) var device: ETOutputCorrectionDevice?
    /// 出力先ごとの紐付け（在るプリセットのものだけ）。鎖の下の行と出力補正のシート（OutputCorrectionView）が読む。
    /// プリセットの中身はここでは持たない。シートが出力先ごとに PresetStore から読む（全部の出力先の分が要るので）。
    @Published private(set) var bindings: [ETOutputCorrectionBinding] = []

    /// AirPods Spatial Audio の入切と、掛けるプリセット。
    @Published private(set) var surroundOn: Bool
    @Published private(set) var surround: ETSurroundPick?
    /// 掛けるなら、その並び。切・未選択・3 本目より先を使わないプリセットなら nil。AudioIO が出口の形を決めるのに読む。
    private(set) var surroundLayout: ETSurroundLayout?
    /// AirPods をつないだときの案内を、もう出さないか。
    @Published private(set) var surroundOffered: Bool
    /// つないだことのある出力先。外しても残る。
    @Published private(set) var known: [ETKnownOutput] = []
    /// AirPods Spatial Audio が変わった。AudioIO が出口を組み直すのに使う。
    var onSurroundChange: (() -> Void)?
    /// いまの出口が AirPods Spatial Audio の形か（AudioIO が組み直すときに知らせる）。
    private var spreading = false

    /// PC の鎖を編集している間（RemoteMirror が知らせる）。補正は外す。
    private var remote = false

    /// dsp.correction に入っているもの。
    private var loaded: ETOutputCorrectionTarget?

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
        surroundOffered = core.surroundOffered
        surroundOn = core.surroundOn
        surround = core.surround
        refreshSurroundLayout()
    }

    /// 空間オーディオで鳴らせた出力先か。外れている間も同じ。
    func canSurround(_ key: String) -> Bool { known.first { $0.device.key == key }?.canSurround ?? false }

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

    /// AirPods Spatial Audio に掛けるプリセットを選ぶ。切ってあれば入れる。
    func setSurround(_ pick: ETSurroundPick) { changeSurround(to: pick, on: true) }

    /// AirPods Spatial Audio の入切。まだ選んでいなければ、同梱の先頭（Upmix）で入れる。
    func setSurroundOn(_ on: Bool) {
        changeSurround(to: surround ?? (on ? .system(ETSpatialPresets.all[0].name) : nil), on: on)
    }

    /// プリセットどうしの選び替えは、段を差し替えるだけで音は切れない。入切と、4.0 と 7.1.4 の行き来は
    /// 出口ごと組み直す（onSurroundChange）。
    private func changeSurround(to pick: ETSurroundPick?, on: Bool) {
        guard pick != surround || on != surroundOn else { return }
        core.setSurround(pick, on: on)
        surround = pick
        surroundOn = on
        refreshSurroundLayout()
        dismissSurroundOffer()
        reconcile(cause: "surround")
        onSurroundChange?()
    }

    /// 自分のプリセットが、AirPods Spatial Audio で使えるもの（3 本目より先を使う）か。
    func canSurround(preset name: String) -> Bool {
        ETSurround.layout(of: items(of: .user(name))) != nil
    }

    private func refreshSurroundLayout() {
        surroundLayout = surroundOn ? surround.flatMap { ETSurround.layout(of: items(of: $0)) } : nil
    }

    private func items(of pick: ETSurroundPick) -> [PipelineStore.Loaded] {
        switch pick {
        case .system(let name):
            return ETSpatialPresets.all.first { $0.name == name }
                .map { ETShareLink.parse($0.json, catalog: ETCatalog) } ?? []
        case .user(let name):
            return presets.form(named: name).map { PipelineStore.parse($0, catalog: ETCatalog) } ?? []
        }
    }

    /// いまの出力先で空間オーディオが効いた（AudioIO）。
    func noteCanSurround() {
        guard let device, !canSurround(device.key) else { return }
        core.remember(device, canSurround: true)
        refreshBindings()
    }

    /// つないだことのある出力先を一覧から外す。割り当ても消える。いまの出力先は外さない。
    func forget(_ d: ETOutputCorrectionDevice) {
        guard d.key != device?.key else { return }
        core.forget(d.key)
        refreshBindings()
    }

    /// AirPods の案内を閉じた。もう出さない。
    func dismissSurroundOffer() {
        guard !surroundOffered else { return }
        core.setSurroundOffered()
        surroundOffered = true
    }

    /// AudioIO が出口を組み直す。DSP の用意（dspPrepared）の前に、広げる形で組んだかを受け取る。
    func willStart(spreads: Bool) {
        spreading = spreads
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
        if surround != core.surround { surround = core.surround }
        if surroundOn != core.surroundOn { surroundOn = core.surroundOn }
        refreshSurroundLayout()
        reconcile(cause: "preset")
        onSurroundChange?()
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
        surroundOffered = core.surroundOffered
        surround = core.surround
        surroundOn = core.surroundOn
        refreshSurroundLayout()
        spreading = false
        if let device {
            core.setCurrentDevice(device)
            core.remember(device, canSurround: canSurround(device.key))
        }
        refreshBindings()
        reconcile(cause: "reset", always: true)
        onSurroundChange?()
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
        let dsp = EffeTuneDSP.shared
        // 使えるときだけ作る（印のためにプリセットを JSON にするので）。
        let wanted = remote ? nil : wantedTarget()
        let steps = ETOutputCorrectionPolicy.steps(ETOutputCorrectionState(
            isOn: isOn, isRemote: remote, ready: dsp.ready, wanted: wanted, loaded: loaded))
        guard !steps.isEmpty else {
            if always { record(cause: cause, steps: []) }
            return
        }
        for step in steps {
            switch step {
            case .unload:
                loaded = nil
                dsp.unloadCorrection()
            case .relabel(let t):
                loaded = t
            case .load(let t):
                load(t)
            }
        }
        record(cause: cause, steps: steps)
    }

    /// AirPods Spatial Audio と、落ち着いた出力先に紐付いた、在るプリセット。どちらも無ければ nil。
    private func wantedTarget() -> ETOutputCorrectionTarget? {
        var t = ETOutputCorrectionTarget(device: "", preset: "", stamp: Data())
        if spreading, surroundLayout != nil, let pick = surround {
            t.spread = pick.raw
            // 同梱のものは中身が変わらないので、名前が印。
            if case .user(let name) = pick, let form = presets.form(named: name) {
                t.spreadStamp = ETOutputCorrectionTarget.stamp(form)
            } else {
                t.spreadStamp = Data(pick.raw.utf8)
            }
        }
        if isOn, let d = device, let name = preset(for: d.key), let form = presets.form(named: name) {
            t.device = d.key
            t.preset = name
            t.stamp = ETOutputCorrectionTarget.stamp(form)
            t.wide = EffeTuneDSP.shared.plan.layout != nil || EffeTuneDSP.shared.plan.spreads
        }
        return t.isEmpty ? nil : t
    }

    /// そのプリセットの中身を読んで入れる。読めない段（知らないエフェクト）しか無ければ空の補正になる。
    private func load(_ t: ETOutputCorrectionTarget) {
        // 外の段には新しい身元を付ける。プリセットの身元のままだと、同じプリセットを読んだ main の段と
        // 1 つの AU・1 つの外部の席を取り合う（ETChainEditing.presetInsertion と同じ）。
        func fresh(_ items: [PipelineStore.Loaded]) -> [PipelineStore.Loaded] {
            items.map { item in
                var item = item
                if !item.externalID.isEmpty { item.externalInstanceID = UUID().uuidString }
                return item
            }
        }
        let spread = fresh(ETSurroundPick(raw: t.spread).map(items(of:)) ?? [])
        let correction = fresh(t.preset.isEmpty ? [] : items(of: .user(t.preset))).map { item in
            var item = item
            if t.wide {
                item.channelSpec = ETSurround.widened(type: item.spec.type, channelSpec: item.channelSpec)
            }
            return item
        }
        // 自分のプリセットが Section で終わっていても、補正までその組に入れない（共有と同じ終端を挟む）。
        let all = ETOutputCorrectionForm.flatten(main: spread, correction: correction)
        EffeTuneDSP.shared.loadCorrection(all, spread: all.count - correction.count)
        // 空でも入れたことにする。同じものを何度も読み直さないように。
        loaded = t
    }

    // MARK: - 記録

    /// 1 行残す。**uid は出さない**（鍵にも入っているので鍵も出さない）。
    private func record(cause: String, steps: [ETOutputCorrectionStep]) {
        let names = steps.map { step -> String in
            switch step {
            case .unload: return "unload"
            case .load: return "load"
            case .relabel: return "relabel"
            }
        }
        // 自分のプリセットの名前は記録に出さない。
        let spread: String
        switch spreading ? surround : nil {
        case .system(let name)?: spread = name
        case .user?: spread = "user"
        case nil: spread = "-"
        }
        let line = String(format: "device t=%.3f kind=%@ name=%@ cause=%@ oc=%@ spread=%@ steps=%@ nodes=%ld",
                          ProcessInfo.processInfo.systemUptime,
                          device?.kind ?? "-", device?.name ?? "-", cause,
                          isOn ? "on" : "off", spread,
                          names.isEmpty ? "-" : names.joined(separator: ","),
                          EffeTuneDSP.shared.correction.count)
        log.notice("\(line, privacy: .public)")
        ETLogTap.record(line)
        if ETConsoleLog.on { print(line) }
    }

    /// 出力先を入れ物の形へ。鍵の無い口（HFP など）は nil。
    private static func entryDevice(_ d: ETOutputDevice) -> ETOutputCorrectionDevice? {
        guard let key = d.key else { return nil }
        return ETOutputCorrectionDevice(key: key, name: d.name, kind: d.kind.rawValue)
    }
}
