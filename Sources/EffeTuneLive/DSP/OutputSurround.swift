//  OutputSurround.swift
//  2ch の鎖を出口の手前で広げる層（AirPods Spatial Audio / Surround）の持ち主。選んだプリセットと入切、
//  いま入っているもの。
//
//  段そのものは EffeTuneDSP.surround に入っていて、鎖の後ろ・出力補正の前で回る。選び直しても、
//  入れ替わるのはこの層だけ。鎖・出力補正・その中の AU や JSFX には触らない。
//
//  **広げるかを決めるのはここではない。**選んだものを知らせると、AudioIO が出し方を決めて組み直し
//  （ETOutputPlan.decide）、その形に合うときだけここが中身を入れる。
//
//  **ここから AudioIO.shared に触らない。**最初に作られるのは AudioIO の初期化の中
//  （prepare → dspPrepared）で、触ると static の初期化が自分を待って止まる。

import Foundation
import os

@MainActor
final class OutputSurround: ObservableObject {

    static let shared = OutputSurround()

    /// いまの出力（use）で選んであるもの。行・選ぶ画面・左の一覧が見る。
    @Published private(set) var choice: ETSurroundChoice
    /// AirPods をつないだときの案内を、もう出さないか。
    @Published private(set) var isOffered: Bool

    var isOn: Bool { choice.isOn }
    var pick: ETSurroundPick? { choice.pick }

    private var choices: [ETSurroundUse: ETSurroundChoice] = [:]
    private var use = ETSurroundUse.airPods

    /// 選んだものか入切が変わった。AudioIO が出口を組み直すのに使う。
    var onChange: (() -> Void)?

    private let slot = ETLayerSlot(.surround)
    /// PC の鎖を編集している間（RemoteMirror が知らせる）は外す。
    private var remote = false

    private let core: ETSurroundStoreCore
    /// 読むだけ。PresetStore.shared を使わない理由は OutputCorrection.presets。
    private let presets: PresetStoreCore

    private init() {
        core = ETSurroundStoreCore(storage: UserDefaults.standard)
        presets = PresetStoreCore(storage: UserDefaults.standard, patch: { _, _ in })
        isOffered = core.isOffered
        choice = ETSurroundChoice()
        for use in ETSurroundUse.allCases { choices[use] = stored(use) }
        choice = choices[use]!
    }

    /// その出力のために選んであって、入っているものの並び。
    func active(for use: ETSurroundUse) -> ETSurroundLayout? { choices[use]?.active }

    // MARK: - 起きたこと

    /// 選ぶ。切ってあれば入れる。
    func select(_ pick: ETSurroundPick) { change(to: pick, on: true) }

    /// 入切。まだ選んでいなければ、同梱の先頭（Upmix）で入れる。
    func setOn(_ on: Bool) {
        change(to: pick ?? (on ? .system(ETSpatialPresets.all[0].name) : nil), on: on)
    }

    /// 出力先が落ち着いた（AudioIO）。画面に見せて、直すほうを替える。
    func show(_ use: ETSurroundUse) {
        guard use != self.use else { return }
        self.use = use
        choice = choices[use]!
    }

    /// AirPods の案内を閉じた。もう出さない。
    func dismissOffer() {
        guard !isOffered else { return }
        core.setOffered()
        isOffered = true
    }

    /// そのプリセットの並び。3 本目より先を使わないなら nil（ここでは選べない）。
    func layout(of pick: ETSurroundPick) -> ETSurroundLayout? {
        ETChainReach(items: items(of: pick)).layout()
    }

    /// ユーザープリセットが変わった（PresetStore の書き替えのたび）。
    func presetsChanged() {
        for use in ETSurroundUse.allCases {
            let next = stored(use).checked()
            core.set(next.pick, on: next.isOn, for: use)
            choices[use] = next
        }
        if choice != choices[use]! { choice = choices[use]! }
        reconcile(cause: "preset")
        onChange?()
    }

    /// PC の鎖の編集に入った・出た（RemoteMirror）。
    func setRemote(_ on: Bool) {
        guard on != remote else { return }
        remote = on
        reconcile(cause: on ? "remote" : "local")
    }

    /// 全部消した（ETFactoryReset）。
    func reloadAfterReset() {
        isOffered = core.isOffered
        for use in ETSurroundUse.allCases { choices[use] = stored(use) }
        choice = choices[use]!
        reconcile(cause: "reset")
        onChange?()
    }

    /// DSP を用意した（EffeTuneDSP.prepare）。出し方が決まったあとなので、合う形ならここで中身が入る。
    func dspPrepared() {
        reconcile(cause: "prepared")
    }

    // MARK: - 中身

    /// プリセットどうしの選び替えは、段を差し替えるだけで音は切れない。入切と、4.0 と 7.1.4 の行き来は
    /// 出口ごと組み直す（onChange）。
    private func change(to pick: ETSurroundPick?, on: Bool) {
        let next = ETSurroundChoice(pick: pick, isOn: on, layout: pick.flatMap(layout(of:)))
        guard next != choice else { return }
        core.set(pick, on: on, for: use)
        choices[use] = next
        choice = next
        dismissOffer()
        reconcile(cause: "pick")
        onChange?()
    }

    private func stored(_ use: ETSurroundUse) -> ETSurroundChoice {
        let pick = core.pick(use)
        return ETSurroundChoice(pick: pick, isOn: core.isOn(use), layout: pick.flatMap(layout(of:)))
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

    /// いま鳴らしている出し方のために選んだもの。画面に見せているもの（choice）とは、出力先が落ち着くまで
    /// 違うことがある。
    private var sounding: ETSurroundChoice {
        choices[EffeTuneDSP.shared.plan.spatial ? .airPods : .speakers]!
    }

    /// 入れるのは、いまの出し方が、選んだものの並びで広げているときだけ。
    private func wanted() -> ETLayerTarget? {
        guard let pick = sounding.pick, let spread = EffeTuneDSP.shared.plan.spread,
              spread == sounding.active else { return nil }
        switch pick {
        case .system:
            // 中身が変わらないので、名前が印。
            return ETLayerTarget(preset: pick.raw, stamp: Data(pick.raw.utf8))
        case .user(let name):
            return presets.form(named: name).map {
                ETLayerTarget(preset: pick.raw, stamp: ETLayerTarget.stamp($0))
            }
        }
    }

    private func reconcile(cause: String) {
        let now = sounding
        let step = slot.reconcile(isOn: now.isOn, isRemote: remote, wanted: wanted) { target in
            ETSurroundPick(raw: target.preset).map(items(of:)) ?? []
        }
        // 自分のプリセットの名前は記録に出さない。
        let name: String
        switch now.isOn ? now.pick : nil {
        case .system(let system)?: name = system
        case .user?: name = "user"
        case nil: name = "-"
        }
        if let step { slot.record(step, cause: cause, detail: "pick=\(name)") }
    }
}

/// 鎖の後ろの 1 つの層に、いま入っているもの。入れる・外す・名前だけ直すを決めて行う。
/// **決めるのは ETLayerPolicy、入れ替えるのは EffeTuneDSP.load。**持ち主（OutputSurround・OutputCorrection）は
/// 入れたいものを答えるだけ。
@MainActor
final class ETLayerSlot {
    private let layer: ETChainLayer
    private var loaded: ETLayerTarget?
    private let log = Logger(subsystem: "ai.nemut.effetune", category: "layer")

    init(_ layer: ETChainLayer) {
        self.layer = layer
    }

    /// - Parameters:
    ///   - wanted: 入れたいもの。印のためにプリセットを JSON にするので、使えるときだけ聞く。
    ///   - items: その中身。読めない段（知らないエフェクト）しか無ければ空になる。
    /// - Returns: やったこと。何もしなければ nil。
    func reconcile(isOn: Bool, isRemote: Bool, wanted: () -> ETLayerTarget?,
                   items: (ETLayerTarget) -> [PipelineStore.Loaded]) -> ETLayerStep? {
        let dsp = EffeTuneDSP.shared
        guard let step = ETLayerPolicy.step(ETLayerState(
            isOn: isOn, isRemote: isRemote, ready: dsp.ready,
            wanted: isOn && !isRemote ? wanted() : nil, loaded: loaded)) else { return nil }
        switch step {
        case .unload:
            loaded = nil
            dsp.load([], into: layer)
        case .relabel(let target):
            loaded = target
        case .load(let target):
            // 外の段には新しい身元を付ける。プリセットの身元のままだと、同じプリセットを読んだほかの層の段と
            // 1 つの AU・1 つの外部の席を取り合う（ETChainEditing.presetInsertion と同じ）。
            dsp.load(items(target).map { item in
                var item = item
                if !item.externalID.isEmpty { item.externalInstanceID = UUID().uuidString }
                return item
            }, into: layer)
            // 空でも入れたことにする。同じものを何度も読み直さないように。
            loaded = target
        }
        return step
    }

    func record(_ step: ETLayerStep?, cause: String, detail: String) {
        let what: String
        switch step {
        case .unload?: what = "unload"
        case .load?: what = "load"
        case .relabel?: what = "relabel"
        case nil: what = "-"
        }
        let line = String(format: "layer t=%.3f %@ cause=%@ step=%@ nodes=%ld %@",
                          ProcessInfo.processInfo.systemUptime, String(describing: layer), cause, what,
                          EffeTuneDSP.shared.count(in: layer), detail)
        log.notice("\(line, privacy: .public)")
        ETLogTap.record(line)
        if ETConsoleLog.on { print(line) }
    }
}
