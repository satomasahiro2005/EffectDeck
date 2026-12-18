//  KeyStatusFrame.swift
//  Just Intonation と Mode Swap が吐く調と遅延の枠（2.23.0。TelemetryFrame の keyStatus＝36、版 1）。
//
//  上流 dsp/plugins/modulation/key_status.h の writeKeyStatus。12 バイトで、
//    +0 u32 処理のレート（Hz）
//    +4 u32 遅延（サンプル）
//    +8 u32 調。0〜11 が長調（C〜B）、12〜23 が短調、24 は調が無い、255 はまだか手で選んでいる
//  読む側は key-mode-plugin.js の _subscribeKeyStatus（版 1 と 12 バイトでなければ捨てる）。
//  画面に出す字は同じファイルの _renderStatusMessage（"Latency: 12.3 ms · Key: C Major"）。

import Foundation

struct ETKeyStatus: Equatable {
    static let keyNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

    let sampleRate: UInt32
    let latencySamples: UInt32
    let key: UInt32

    init?(_ frame: ETFrame?) {
        guard let frame, frame.version == 1, frame.payload.count == 12 else { return nil }
        let rate = frame.u32(at: 0)
        guard rate > 0 else { return nil }
        sampleRate = rate
        latencySamples = frame.u32(at: 4)
        key = frame.u32(at: 8)
    }

    init(sampleRate: UInt32, latencySamples: UInt32, key: UInt32) {
        self.sampleRate = sampleRate
        self.latencySamples = latencySamples
        self.key = key
    }

    var latencyMilliseconds: Double { Double(latencySamples) * 1000 / Double(sampleRate) }

    /// 見つけた調の名前（"C Major"・"A Minor"）。24（調が無い）と 255（まだ）は nil。
    var keyName: String? {
        guard key < 24 else { return nil }
        return "\(Self.keyNames[Int(key % 12)]) \(key < 12 ? "Major" : "Minor")"
    }

    /// 状態行の字。Auto のときだけ調を足す（key-mode-plugin.js の _renderStatusMessage）。
    static func statusText(_ status: ETKeyStatus?, automatic: Bool) -> String {
        let latency = status.map { String(format: "%.1f ms", $0.latencyMilliseconds) } ?? "—"
        var text = "Latency: \(latency)"
        if automatic {
            text += " · Key: \(status?.keyName ?? "—")"
        }
        return text
    }
}
