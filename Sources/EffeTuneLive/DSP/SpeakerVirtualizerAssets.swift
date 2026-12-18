//  SpeakerVirtualizerAssets.swift
//  Speaker Virtualizer（2.23.0）の 4 本の FIR を設計して段へ送る係。
//
//  材料はカードの 6 つ（Head・Speaker Angle・Head Size・Tone Correction・Room・Room Decay）で、
//  上流と同じ綴り（hd / sa / hs / tc / rm / rd）で Node.design に持つ（DSP/DesignParams.swift）。
//  カーネルのパラメータは Strength・Output Gain・Latency と、ここが書く fd だけ。
//
//  ETCorrectionAssets（Headphone EQ など）と同じ形で、資産の持ち主は DSP の側。畳んだカード・
//  取り消し・出力先やレートの切り替え（instance の作り直し）でも ETAssetReattach から戻る。
//  同じ材料・レート・Latency・instance なら何もしない（signature）。
//
//  上流（speaker_virtualizer.js）との対応:
//    _scheduleDesign       150 ms 待ってから設計（つまみを引きずる間は最後の 1 回だけ）
//    _assetDescriptor      trueStereo・4 本・processingChannels 2・headBlock は Latency の値
//    fd                    fdFor(レート)＝160 × レート / 48000（設計が立ち上がりを置く位置）
//    状態の文              SPEAKER_VIRTUALIZER_STATUS と、出来たら「N samples / X ms」

import Foundation
import Combine

@MainActor
final class ETSpeakerVirtualizerAssets: ObservableObject {
    static let type = "SpeakerVirtualizerPlugin"
    static let shared = ETSpeakerVirtualizerAssets()

    enum Phase: Equatable {
        case preparing
        /// 遅延（Latency の headBlock ＋ fd）。
        case ready(samples: Int, milliseconds: Double)
        case failed(String)

        var message: String {
            switch self {
            case .preparing: return "Preparing the virtual speakers…"
            case .ready: return "The virtual speakers are ready."
            case .failed(let text): return text
            }
        }
    }

    @Published private(set) var phase: [UUID: Phase] = [:]
    private var signatures: [UUID: String] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]

    private init() {}

    /// 材料から設計の設定を組む。無い鍵は上流の既定（config.js の SPEAKER_VIRTUALIZER_DEFAULTS）。
    /// 範囲への寄せは SpeakerVirtualizerDesign.normalize がする（上流も setParameters と設計の 2 か所）。
    static func config(_ design: [String: String], sampleRate: Int) -> SpeakerVirtualizerDesign.Config {
        var config = SpeakerVirtualizerDesign.Config()
        config.sampleRate = sampleRate
        if let head = design["hd"], !head.isEmpty { config.head = head }
        if let angle = ETDesignParam.number(design, "sa"), angle.isFinite,
           let whole = Int(exactly: angle) { config.angle = whole }
        if let v = ETDesignParam.number(design, "hs") { config.headSize = v }
        if let v = ETDesignParam.number(design, "tc") { config.toneCorrection = v }
        if let v = ETDesignParam.number(design, "rm") { config.room = v }
        if let v = ETDesignParam.number(design, "rd") { config.roomDecay = v }
        return config
    }

    /// 走っている 1 本がまだ今の注文か（材料・レート・instance が変わっていないか）。
    private func isCurrent(_ node: ETChainNode, signature: String, generation: Int) -> Bool {
        let dsp = EffeTuneDSP.shared
        guard !Task.isCancelled, signatures[node.id] == signature,
              dsp.prepareGeneration == generation, !RemoteMirror.shared.isRemote,
              let slot = dsp.slot(of: node.id) else { return false }
        return dsp.node(at: slot)?.instance == node.instance
    }

    func sync(_ node: ETChainNode) {
        guard node.spec.type == Self.type, node.instance != 0, !RemoteMirror.shared.isRemote else { return }
        let dsp = EffeTuneDSP.shared
        let lt = node.spec.params.first(where: { $0.key == "lt" }).map { node.values[$0.offset] } ?? 1
        let sampleRate = Int(dsp.sampleRate.rounded())
        let config = Self.config(node.design, sampleRate: sampleRate)
        let signature = "\(dsp.prepareGeneration):\(node.instance):\(sampleRate):\(lt):\(config)"
        guard signatures[node.id] != signature else { return }
        signatures[node.id] = signature
        tasks[node.id]?.cancel()
        tasks = tasks.filter { dsp.slot(of: $0.key) != nil }
        signatures = signatures.filter { dsp.slot(of: $0.key) != nil }
        phase = phase.filter { dsp.slot(of: $0.key) != nil }
        phase[node.id] = .preparing
        let generation = dsp.prepareGeneration
        let headBlock = CrosstalkCancellationDesigner.headBlock(forLatencyMode: lt)
        tasks[node.id] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard let self else { return }
            let current = { self.isCurrent(node, signature: signature, generation: generation) }
            guard current() else { return }
            do {
                guard let data = SpeakerVirtualizerDesign.HRIRData.bundled else {
                    throw SpeakerVirtualizerDesign.DesignError(code: "hrir-unavailable", message: "")
                }
                let design = try await Task.detached(priority: .userInitiated) {
                    try SpeakerVirtualizerDesign.design(config, data: data)
                }.value
                guard current(), let slot = dsp.slot(of: node.id) else { return }
                let fd = SpeakerVirtualizerDesign.filterDelay(sampleRate: sampleRate)
                // beginAsset は送り込みの前に params を当てる。fd を先に入れておけば同じ begin で効く。
                if let param = node.spec.params.first(where: { $0.key == "fd" }) {
                    dsp.setValue(Float(fd), at: slot, offset: param.offset)
                }
                try AssetUpload.send(engine: dsp.engine, instance: node.instance, channels: design.channels,
                                     sampleRate: sampleRate, topology: .trueStereo, headBlock: headBlock,
                                     rateDivider: 1, processingChannels: 2)
                // 遅延が変わるので組み直す（上流は refreshDspPipelineForLatencyChange）。
                if let slot = dsp.slot(of: node.id) { dsp.setRouting(at: slot) }
                let active = await AssetUpload.waitForActive(engine: dsp.engine, instance: node.instance)
                guard current() else { return }
                if active.state == .error { throw ETAssetUploadError.commitFailed(status: Int32(active.raw)) }
                let samples = Int(headBlock) + fd
                self.phase[node.id] = .ready(samples: samples,
                                             milliseconds: Double(samples) * 1000 / Double(sampleRate))
            } catch {
                guard current() else { return }
                let code = (error as? SpeakerVirtualizerDesign.DesignError)?.code
                // 上流の文（speaker_virtualizer.js の SPEAKER_VIRTUALIZER_STATUS と BYPASS_MESSAGES）。
                switch code {
                case "unsupported-sample-rate":
                    self.phase[node.id] = .failed("Speaker Virtualizer is bypassed at this sample rate.")
                case .some:
                    self.phase[node.id] = .failed("The virtual speakers could not be prepared. Adjust the settings or remove and re-add the effect.")
                case nil:
                    self.phase[node.id] = .failed("The virtual speakers could not be activated. Try less Room Decay or a higher Latency.")
                }
                // 設定を変えたのに前の頭や部屋が鳴り続けないように外す。
                AssetUpload.clear(engine: dsp.engine, instance: node.instance)
                if let slot = dsp.slot(of: node.id) { dsp.setRouting(at: slot) }
            }
        }
    }
}
