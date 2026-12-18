//  SpeakerVirtualizerDesign.swift
//  Speaker Virtualizer（2.23.0）のフィルタの設計。**Foundation（と FIRDesign の vDSP）だけ。**
//
//  上流 js/speaker-virtualizer/design-core.js の designSpeakerVirtualizer をそのまま移した。
//  ヘッドホンで聞くときに、前に置いたステレオのスピーカーから鳴っているように、頭の応答
//  （SADIE II の HRIR。Resources/SpeakerVirtualizer/speaker-virtualizer-hrir.json）から
//  入力 L/R → 耳 L/R の 4 本の FIR を作る。カーネル（true_stereo_convolution.h）は
//  出来上がった 4 本を畳み込むだけで、設計は JS（Worker）にある。
//
//  手順（design-core.js の行の順）:
//    1. 設定を寄せる（normalizeConfig）。レートは 44.1〜192 kHz の 6 つ、頭と角度はデータにあるもの
//    2. 選んだ角度の 4 本を最小位相にし、耳の間の時間差だけ頭の大きさで伸び縮みさせて
//       160 サンプル目に立ち上がりを揃える（createDirectSpectra）
//    3. 音色の補正（Tone Correction）。正面の 2 本の耳の和を 1/6 オクターブで均し、
//       500 Hz〜2 kHz の平均に揃える増幅を最大 +12 dB まで、量の割合でべき乗する
//    4. 896 サンプルに切って端を持ち上げ余弦で落とす（renderDirect）
//    5. Room が 0 より大きければ、部屋の 5 つの鏡像の反射（近い角度の応答）と、
//       1200 サンプル目からの拡散した残響（頭の応答の平均の色を付けた雑音）を足す
//    6. 相関 0.5 のピンクノイズで耳の大きさを測って揃え、エンジンのレートへ写し、
//       立ち上がりを fd（160 × レート / 48000）へずらして 2 の冪の長さに詰める
//
//  **数は Double のまま上流と同じ順で回す。**上流は Float64Array で計算して最後に
//  Float32Array へ落とす。再標本化の出力も Float32Array なので、ここも [Float] で受ける
//  （FIRDesign.resampleWindowedSinc(doubles:)）。照合は Tests/Unit/SpeakerVirtualizerDesignTests.swift
//  （見本は Tools/golden/speaker_virtualizer_golden.mjs）。

import Foundation

enum SpeakerVirtualizerDesign {

    // MARK: - 定数（config.js と design-core.js の頭）

    /// config.js:1-2
    static let hrirSampleRate = 48000
    static let hrirLeadSamples = 160
    /// config.js:3-5
    static let sampleRates = [44100, 48000, 88200, 96000, 176400, 192000]
    /// config.js:7-8。Head Size（%）と Room Decay（ms）の範囲と刻み。
    static let headSizeRange: ClosedRange<Double> = 80...120
    static let headSizeStep = 1.0
    static let roomDecayRange: ClosedRange<Double> = 100...500
    static let roomDecayStep = 10.0

    /// config.js:13-15 の fdFor。カーネルの filterDelaySamples（fd）にも同じ数を入れる。
    static func filterDelay(sampleRate: Int) -> Int {
        Int(FIRDesign.jsRound(Double(hrirLeadSamples) * Double(sampleRate) / Double(hrirSampleRate)))
    }

    private static let directFFTSize = 4096
    private static let directFrames = 896
    private static let resampleGuard = 96
    private static let maximumIRFrames = 131072
    private static let speedOfSound = 343.0
    private static let roomTailStart = 1200
    private static let toneReferenceLowHz = 500.0
    private static let toneReferenceHighHz = 2000.0
    private static let maximumToneGain = pow(10.0, 12.0 / 20.0)
    private static let smoothingSigmaOctaves = 1 / (6 * (2 * log(2.0)).squareRoot())

    // MARK: - 設定

    /// config.js:9-12 の SPEAKER_VIRTUALIZER_DEFAULTS と、カードの 6 つ。
    struct Config: Equatable, Sendable, Hashable {
        var sampleRate: Int = 48000
        /// 頭（hd）。データの id。
        var head: String = "ku100"
        /// スピーカーの角度（sa）。データの angles のどれか（20〜60 度）。
        var angle: Int = 30
        /// 頭の大きさ（hs）。% で 80〜120。
        var headSize: Double = 100
        /// 音色の補正（tc）。% で 0〜100。
        var toneCorrection: Double = 50
        /// 部屋（rm）。% で 0〜100。0 なら反射も残響も足さない。
        var room: Double = 0
        /// 残響の長さ（rd）。ms で 100〜500。Room が 0 のときは使わない。
        var roomDecay: Double = 250
    }

    struct Design: Sendable {
        let config: Config
        /// 入力 L→耳 L、L→R、R→L、R→R の 4 本（ETA1 の trueStereo の並び。input-major）。
        let channels: [[Float]]
        /// 1 本の長さ（2 の冪）。
        let taps: Int
    }

    struct DesignError: Error, Equatable {
        let code: String
        let message: String
    }

    // MARK: - 頭の応答

    struct HRIRData: Sendable {
        struct Head: Sendable {
            let id: String
            let label: String
            let scale: Double
            /// 16 ビットの標本を base64 にしたもの（angles × 4 経路 × taps × 2 バイト、little endian）。
            let samples: String
        }

        let sampleRate: Int
        let angles: [Int]
        let taps: Int
        let heads: [Head]

        /// speaker-virtualizer-hrir.json（Tools/gen_speaker_virtualizer_hrir.py が上流の JS から写したもの）。
        init(json: Data) throws {
            guard let root = try JSONSerialization.jsonObject(with: json) as? [String: Any],
                  let rate = root["sampleRate"] as? Int,
                  let angles = root["angles"] as? [Int],
                  let taps = root["taps"] as? Int,
                  let heads = root["heads"] as? [[String: Any]] else {
                throw DesignError(code: "hrir-unavailable", message: "HRIR data is missing or has the wrong sample rate.")
            }
            sampleRate = rate
            self.angles = angles
            self.taps = taps
            self.heads = heads.compactMap { head in
                guard let id = head["id"] as? String, let label = head["label"] as? String,
                      let scale = (head["scale"] as? NSNumber)?.doubleValue,
                      let samples = head["samples"] as? String else { return nil }
                return Head(id: id, label: label, scale: scale, samples: samples)
            }
        }

        /// アプリに入れてあるもの。読めなければ nil。
        static let bundled: HRIRData? = {
            let bundle = Bundle.main
            let url = bundle.url(forResource: "speaker-virtualizer-hrir", withExtension: "json")
                ?? bundle.url(forResource: "speaker-virtualizer-hrir", withExtension: "json",
                              subdirectory: "SpeakerVirtualizer")
            guard let url, let data = try? Data(contentsOf: url) else { return nil }
            return try? HRIRData(json: data)
        }()
    }

    // MARK: - 設計

    /// design-core.js:303-349 の designSpeakerVirtualizer。
    static func design(_ candidate: Config, data: HRIRData) throws -> Design {
        let config = try normalize(candidate, data: data)
        let hrirs = try decodeHead(data: data, headID: config.head)
        guard let fft = FIRDesign.fft(size: directFFTSize),
              let selected = hrirs[config.angle] else {
            throw DesignError(code: "hrir-unavailable", message: "HRIR data is unavailable for the selected head or angle.")
        }
        var spectra = try createDirectSpectra(selected, headSize: config.headSize, fft: fft)
        let correction = createToneCorrection(spectra, amount: config.toneCorrection, fft: fft)
        let direct = renderDirect(&spectra, correction: correction, fft: fft)
        let tailFrames = config.room > 0
            ? Int(FIRDesign.jsRound(config.roomDecay * Double(hrirSampleRate) / 1000)) : 0
        let frames = (tailFrames > 0 ? roomTailStart + tailFrames : directFrames) + resampleGuard
        let taps = nextPowerOfTwo(FIRDesign.jsRound(Double(frames) * Double(config.sampleRate)
                                                    / Double(hrirSampleRate)))
        if taps > maximumIRFrames {
            throw DesignError(code: "filter-too-long", message: "The speaker virtualizer filter exceeds the maximum length.")
        }
        var output = direct.map { response -> [Double] in
            var channel = [Double](repeating: 0, count: frames)
            for index in 0..<min(response.count, frames) { channel[index] = response[index] }
            return channel
        }
        if tailFrames > 0 {
            var directByAngle: [Int: [[Double]]] = [config.angle: direct]
            try addReflections(&output, config: config, angles: data.angles) { angle in
                if let cached = directByAngle[angle] { return cached }
                guard let paths = hrirs[angle] else {
                    throw DesignError(code: "hrir-unavailable", message: "HRIR data is unavailable for the selected head or angle.")
                }
                var other = try createDirectSpectra(paths, headSize: config.headSize, fft: fft)
                let rendered = renderDirect(&other, correction: correction, fft: fft)
                directByAngle[angle] = rendered
                return rendered
            }
            addDiffuseTail(&output, direct: direct, hrirs: hrirs, angles: data.angles, config: config,
                           frames: tailFrames)
        }
        let normalizationFFT: FIRDesign.RealFFT
        if frames <= fft.size {
            normalizationFFT = fft
        } else {
            guard let larger = FIRDesign.fft(size: nextPowerOfTwo(Double(frames))) else {
                throw DesignError(code: "design-failed", message: "Speaker Virtualizer filter design failed.")
            }
            normalizationFFT = larger
        }
        let power = stereoPinkNoisePower(output.map { normalizationFFT.realTransform($0) },
                                         fftSize: normalizationFFT.size)
        guard power > 1e-12 else {
            throw DesignError(code: "hrir-unavailable", message: "The head response has no usable level.")
        }
        // The sinc resampler preserves the waveform amplitude. Scale the tap sum
        // with the inverse rate ratio to preserve the filter's frequency response.
        let gain = Double(hrirSampleRate) / Double(config.sampleRate) / power.squareRoot()
        let resampled = output.map {
            FIRDesign.resampleWindowedSinc(doubles: $0, sourceRate: hrirSampleRate, targetRate: config.sampleRate)
        }
        let delay = filterDelay(sampleRate: config.sampleRate)
        let offsets = try [0, 3].map { path -> Int in
            let reference = tailFrames > 0
                ? FIRDesign.resampleWindowedSinc(doubles: direct[path], sourceRate: hrirSampleRate,
                                                 targetRate: config.sampleRate)
                : resampled[path]
            // The resampler's bandwidth changes the sampled energy crossing. A
            // common integer shift fixes this without changing interaural timing.
            let onset = findOnset(reference.map(Double.init))
            guard onset.isFinite else {
                throw DesignError(code: "hrir-unavailable", message: "The head response contains no signal.")
            }
            return delay - Int(FIRDesign.jsRound(onset))
        }
        let channels = resampled.enumerated().map { pathIndex, path -> [Float] in
            var channel = [Float](repeating: 0, count: taps)
            let offset = offsets[pathIndex < 2 ? 0 : 1]
            let end = min(path.count, taps - offset)
            var index = max(0, -offset)
            while index < end {
                channel[index + offset] = Float(Double(path[index]) * gain)
                index += 1
            }
            return channel
        }
        return Design(config: config, channels: channels, taps: taps)
    }

    // MARK: - 中身

    /// design-core.js:28-49 の normalizeConfig。numeric は有限なら範囲へ寄せ、でなければ既定。
    static func normalize(_ candidate: Config, data: HRIRData) throws -> Config {
        guard sampleRates.contains(candidate.sampleRate) else {
            throw DesignError(code: "unsupported-sample-rate", message: "Unsupported design sample rate.")
        }
        guard data.heads.contains(where: { $0.id == candidate.head }), data.angles.contains(candidate.angle) else {
            throw DesignError(code: "hrir-unavailable", message: "HRIR data is unavailable for the selected head or angle.")
        }
        let defaults = Config()
        func numeric(_ value: Double, _ range: ClosedRange<Double>, _ fallback: Double) -> Double {
            value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
        }
        var config = candidate
        config.headSize = numeric(candidate.headSize, headSizeRange, defaults.headSize)
        config.toneCorrection = numeric(candidate.toneCorrection, 0...100, defaults.toneCorrection)
        config.room = numeric(candidate.room, 0...100, defaults.room)
        config.roomDecay = numeric(candidate.roomDecay, roomDecayRange, defaults.roomDecay)
        return config
    }

    /// design-core.js:51-71 の decodeSpeakerVirtualizerHead。角度ごとに 4 本（taps 個の Double）。
    static func decodeHead(data: HRIRData, headID: String) throws -> [Int: [[Double]]] {
        guard let head = data.heads.first(where: { $0.id == headID }), data.sampleRate == hrirSampleRate else {
            throw DesignError(code: "hrir-unavailable", message: "HRIR data is missing or has the wrong sample rate.")
        }
        let taps = data.taps
        guard let bytes = Data(base64Encoded: head.samples),
              bytes.count == data.angles.count * 4 * taps * 2, head.scale > 0 else {
            throw DesignError(code: "hrir-unavailable", message: "HRIR samples could not be decoded.")
        }
        let raw = [UInt8](bytes)
        var out: [Int: [[Double]]] = [:]
        for (angleIndex, angle) in data.angles.enumerated() {
            out[angle] = (0..<4).map { pathIndex in
                let start = (angleIndex * 4 + pathIndex) * taps * 2
                return (0..<taps).map { index in
                    let offset = start + index * 2
                    let bits = Int(raw[offset]) | Int(raw[offset + 1]) << 8
                    let sample = bits >= 0x8000 ? bits - 0x10000 : bits
                    return Double(sample) * head.scale
                }
            }
        }
        return out
    }

    /// design-core.js:73-90 の findHrirOnset。全体のエネルギーの 15% を越える位置（端数つき）。
    static func findOnset(_ samples: [Double]) -> Double {
        var energy = 0.0
        for sample in samples { energy += sample * sample }
        guard energy != 0 else { return .nan }
        let threshold = energy * 0.15
        var accumulated = 0.0
        for index in 0..<samples.count {
            let sampleEnergy = samples[index] * samples[index]
            if accumulated + sampleEnergy >= threshold {
                return Double(index) - 0.5 + (threshold - accumulated) / sampleEnergy
            }
            accumulated += sampleEnergy
        }
        return Double(samples.count - 1)
    }

    typealias Spectrum = (real: [Double], imag: [Double])

    /// design-core.js:92-94。
    private static func magnitude(of spectrum: Spectrum) -> [Double] {
        (0..<spectrum.real.count).map { hypot(spectrum.real[$0], spectrum.imag[$0]) }
    }

    /// design-core.js:96-108 の spectrumFromMagnitude。delay はサンプル（線形位相で遅らせる）。
    private static func spectrum(magnitude: [Double], phase: [Double], delay: Double = 0) -> Spectrum {
        let half = magnitude.count - 1
        var real = [Double](repeating: 0, count: half + 1)
        var imag = [Double](repeating: 0, count: half + 1)
        for bin in 0...half {
            let angle = phase[bin] - Double.pi * Double(bin) * delay / Double(half)
            real[bin] = magnitude[bin] * cos(angle)
            imag[bin] = magnitude[bin] * sin(angle)
        }
        imag[0] = 0
        imag[half] = 0
        return (real, imag)
    }

    /// minimum-phase.js の minimumPhaseForMagnitude（2.23.0。床は 1e-10）。
    private static func minimumPhase(_ magnitude: [Double], fft: FIRDesign.RealFFT) -> [Double] {
        FIRDesign.minimumPhase(magnitudes: magnitude, fftSize: fft.size, floor: 1e-10, fft: fft)
    }

    /// design-core.js:110-121 の createDirectSpectra。
    private static func createDirectSpectra(_ hrirs: [[Double]], headSize: Double,
                                            fft: FIRDesign.RealFFT) throws -> [Spectrum] {
        let onsets = hrirs.map(findOnset)
        guard !onsets.contains(where: \.isNaN) else {
            throw DesignError(code: "hrir-unavailable", message: "The head response contains no signal.")
        }
        return try hrirs.enumerated().map { path, hrir in
            let ipsilateral = path < 2 ? 0 : 3
            let relativeDelay = (onsets[path] - onsets[ipsilateral]) * headSize / 100
            let magnitude = magnitude(of: fft.realTransform(hrir))
            let phase = minimumPhase(magnitude, fft: fft)
            let minimum = spectrum(magnitude: magnitude, phase: phase)
            let reconstructed = findOnset(fft.inverseRealTransform(real: minimum.real, imag: minimum.imag))
            guard !reconstructed.isNaN else {
                throw DesignError(code: "hrir-unavailable", message: "The head response contains no signal.")
            }
            return spectrum(magnitude: magnitude, phase: phase,
                            delay: Double(hrirLeadSamples) + relativeDelay - reconstructed)
        }
    }

    /// design-core.js:123-129 の centerEarPower。両耳それぞれで L と R の入力の和の大きさ、の平均。
    private static func centerEarPower(_ spectra: [Spectrum]) -> [Double] {
        let ll = spectra[0], lr = spectra[1], rl = spectra[2], rr = spectra[3]
        return (0..<ll.real.count).map { bin in
            let a = (ll.real[bin] + rl.real[bin]) * (ll.real[bin] + rl.real[bin])
            let b = (ll.imag[bin] + rl.imag[bin]) * (ll.imag[bin] + rl.imag[bin])
            let c = (lr.real[bin] + rr.real[bin]) * (lr.real[bin] + rr.real[bin])
            let d = (lr.imag[bin] + rr.imag[bin]) * (lr.imag[bin] + rr.imag[bin])
            return (a + b + c + d) / 2
        }
    }

    /// design-core.js:131-138 の midBandPower。
    private static func midBandPower(_ power: [Double]) -> Double {
        let binSize = Double(hrirSampleRate) / Double(2 * (power.count - 1))
        let firstBin = Int((toneReferenceLowHz / binSize).rounded(.up))
        let lastBin = Int((toneReferenceHighHz / binSize).rounded(.down))
        var sum = 0.0
        for bin in firstBin...lastBin { sum += power[bin] }
        return sum / Double(lastBin - firstBin + 1)
    }

    /// design-core.js:140-158 の stereoPinkNoisePower。
    private static func stereoPinkNoisePower(_ spectra: [Spectrum], fftSize: Int) -> Double {
        // Equal parts shared and independent noise give an L/R correlation of 0.5.
        // Weight by 1/f so each octave contributes equally to the input power.
        let shared = centerEarPower(spectra)
        let binHz = Double(hrirSampleRate) / Double(fftSize)
        let last = Int((16000 / binHz).rounded(.down))
        var power = 0.0
        var weight = 0.0
        var bin = Int((40 / binHz).rounded(.up))
        while bin <= last {
            var independent = 0.0
            for spectrum in spectra {
                independent += spectrum.real[bin] * spectrum.real[bin] + spectrum.imag[bin] * spectrum.imag[bin]
            }
            power += (shared[bin] + independent / 2) / Double(2 * bin)
            weight += 1 / Double(bin)
            bin += 1
        }
        return power / weight
    }

    /// design-core.js:160-172 の createToneCorrection。量が 0 なら nil（補正しない）。
    private static func createToneCorrection(_ spectra: [Spectrum], amount: Double,
                                             fft: FIRDesign.RealFFT) -> Spectrum? {
        guard amount != 0 else { return nil }
        let power = centerEarPower(spectra)
        let referencePower = midBandPower(power)
        let binSize = Double(hrirSampleRate) / Double(fft.size)
        let frequencies = (1..<power.count).map { Double($0) * binSize }
        let smoothed = RoomEQDesigner.smoothFrequencyResponse(frequencies: frequencies,
                                                              magnitudes: Array(power[1...]),
                                                              sigma: smoothingSigmaOctaves)
        let magnitude = (0..<power.count).map { bin -> Double in
            let target = (referencePower / max(1e-12, smoothed[max(0, bin - 1)])).squareRoot()
            return pow(min(maximumToneGain, target), amount / 100)
        }
        return spectrum(magnitude: magnitude, phase: minimumPhase(magnitude, fft: fft))
    }

    /// design-core.js:174-194 の renderDirect。補正は spectra に掛ける（上流も同じ配列を書き換える）。
    private static func renderDirect(_ spectra: inout [Spectrum], correction: Spectrum?,
                                     fft: FIRDesign.RealFFT) -> [[Double]] {
        (0..<spectra.count).map { path in
            if let correction {
                for bin in 0..<spectra[path].real.count {
                    let real = spectra[path].real[bin], imag = spectra[path].imag[bin]
                    let correctedReal = real * correction.real[bin] - imag * correction.imag[bin]
                    spectra[path].imag[bin] = real * correction.imag[bin] + imag * correction.real[bin]
                    spectra[path].real[bin] = correctedReal
                }
            }
            var response = Array(fft.inverseRealTransform(real: spectra[path].real,
                                                          imag: spectra[path].imag).prefix(directFrames))
            // Window the fractional-delay tails well away from the direct wavefront.
            for index in 0..<64 {
                response[index] *= 0.5 - 0.5 * cos(Double.pi * Double(index) / 64)
            }
            for offset in 0..<128 {
                response[directFrames - 1 - offset] *= 0.5 - 0.5 * cos(Double.pi * Double(offset) / 128)
            }
            return response
        }
    }

    struct Reflection: Equatable {
        let angle: Double
        let delay: Int
        let gain: Double
    }

    /// design-core.js:196-215 の reflectionPaths。耳の高さのスピーカー、天井 2.7 m・幅 4.7 m・
    /// 聞く人の 1.9 m 後ろに壁のある部屋の、5 つの鏡像。
    static func reflectionPaths(angle: Int) -> [Reflection] {
        let azimuth = Double(angle) * Double.pi / 180
        let distance = 1.5
        let x = distance * sin(azimuth)
        let y = distance * cos(azimuth)
        let images: [(Double, Double, Double, Double)] = [
            (x, y, -2.4, 0.28), (x, y, 3, 0.22),
            (4.7 - x, y, 0, 0.33), (-4.7 - x, y, 0, 0.33),
            (x, -3.8 - y, 0, 0.27),
        ]
        return images.map { imageX, imageY, imageZ, reflection in
            let length = jsHypot(imageX, imageY, imageZ)
            return Reflection(angle: atan2(imageX, imageY) * 180 / Double.pi,
                              delay: Int(FIRDesign.jsRound((length - distance) * Double(hrirSampleRate) / speedOfSound)),
                              gain: reflection * distance / length)
        }
    }

    /// Math.hypot の 3 引数。V8 は最大の絶対値で割ってから足す（溢れと桁落ちを避ける）。
    private static func jsHypot(_ a: Double, _ b: Double, _ c: Double) -> Double {
        let m = max(abs(a), abs(b), abs(c))
        guard m > 0, m.isFinite else { return m }
        // V8 の Math.hypot: Kahan の和で (x/m)^2 を足し、sqrt して m を掛ける。
        var sum = 0.0
        var compensation = 0.0
        for value in [a, b, c] {
            let r = value / m
            let summand = r * r - compensation
            let preliminary = sum + summand
            compensation = (preliminary - sum) - summand
            sum = preliminary
        }
        return sum.squareRoot() * m
    }

    /// design-core.js:217-237 の addReflections。各入力の 5 本の反射を、いちばん近い角度の
    /// 直接音（その角度で同じ手順で作ったもの）で足す。
    private static func addReflections(_ output: inout [[Double]], config: Config, angles: [Int],
                                       direct: (Int) throws -> [[Double]]) throws {
        for input in 0..<2 {
            for reflection in reflectionPaths(angle: input == 0 ? config.angle : -config.angle) {
                let bearing = abs(reflection.angle)
                var nearest = angles[0]
                for angle in angles.dropFirst() where abs(bearing - Double(angle)) < abs(bearing - Double(nearest)) {
                    nearest = angle
                }
                let hrirs = try direct(nearest)
                let firstPath = reflection.angle >= 0 ? 0 : 2
                let gain = reflection.gain * config.room / 100
                for ear in 0..<2 {
                    let response = hrirs[firstPath + ear]
                    let channel = 2 * input + ear
                    let count = output[channel].count
                    for index in 0..<response.count {
                        let at = reflection.delay + index
                        // 上流は Float64Array で、範囲の外へは書かれない。
                        guard at >= 0, at < count else { continue }
                        output[channel][at] += response[index] * gain
                    }
                }
            }
        }
    }

    /// design-core.js:239-258 の createRoomColor。全角度・全経路の平均の大きさを最小位相の
    /// 64 タップにして、エネルギーを 1 に揃える。
    private static func createRoomColor(_ hrirs: [Int: [[Double]]], angles: [Int]) -> [Double] {
        guard let fft = FIRDesign.fft(size: 512) else { return [] }
        var power = [Double](repeating: 0, count: fft.size / 2 + 1)
        // 上流は Map を入れた順（data.angles の順）に回す。足す順を揃える。
        for angle in angles {
            guard let paths = hrirs[angle] else { continue }
            for path in paths {
                let spectrum = fft.realTransform(path)
                for bin in 0..<power.count {
                    power[bin] += spectrum.real[bin] * spectrum.real[bin] + spectrum.imag[bin] * spectrum.imag[bin]
                }
            }
        }
        let magnitude = power.map { ($0 / Double(4 * hrirs.count)).squareRoot() }
        let shaped = spectrum(magnitude: magnitude, phase: minimumPhase(magnitude, fft: fft))
        var color = Array(fft.inverseRealTransform(real: shaped.real, imag: shaped.imag).prefix(64))
        for index in 48..<color.count {
            color[index] *= 0.5 + 0.5 * cos(Double.pi * Double(index - 48) / 15)
        }
        var energy = 0.0
        for sample in color { energy += sample * sample }
        let norm = energy.squareRoot()
        return color.map { $0 / norm }
    }

    /// design-core.js:260-268 の createNoise。xorshift32 を ±√3 の一様へ。
    static func createNoise(seed: UInt32, length: Int) -> [Double] {
        var state = seed
        return (0..<length).map { _ in
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            return (Double(state) / 2147483648 - 1) * 3.0.squareRoot()
        }
    }

    /// design-core.js:270-297 の addDiffuseTail。
    private static func addDiffuseTail(_ output: inout [[Double]], direct: [[Double]], hrirs: [Int: [[Double]]],
                                       angles: [Int], config: Config, frames: Int) {
        let color = createRoomColor(hrirs, angles: angles)
        guard !color.isEmpty else { return }
        let envelope = (0..<frames).map { index -> Double in
            let fadeIn = min(1, Double(index) / 288)
            let fadeOut = min(1, Double(frames - 1 - index) / 128)
            return fadeIn * fadeOut * pow(10, -3 * Double(index) / Double(frames))
        }
        var directEnergy = 0.0
        for path in direct {
            var energy = 0.0
            for sample in path { energy += sample * sample }
            directEnergy += energy
        }
        directEnergy /= 4
        var envelopeEnergy = 0.0
        for value in envelope { envelopeEnergy += value * value }
        let gain = 0.5 * config.room / 100 * (directEnergy / envelopeEnergy).squareRoot()
        let seeds: [UInt32] = [0x40c7f2a1, 0xa83799e3, 0x280b912b, 0x63d84f21]
        for path in 0..<4 {
            let whiteNoise = createNoise(seed: seeds[path], length: frames + color.count - 1)
            for index in 0..<frames {
                var coloredSample = 0.0
                for tap in 0..<color.count {
                    coloredSample += whiteNoise[index + color.count - 1 - tap] * color[tap]
                }
                let at = roomTailStart + index
                guard at < output[path].count else { continue }
                output[path][at] += coloredSample * gain * envelope[index]
            }
        }
    }

    /// design-core.js:299-301。2 ** Math.ceil(Math.log2(value))。
    private static func nextPowerOfTwo(_ value: Double) -> Int {
        Int(pow(2, log2(value).rounded(.up)))
    }
}
