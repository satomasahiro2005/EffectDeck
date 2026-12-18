import XCTest
import Foundation

/// 上流 2.22.0・2.23.0（DSP 0.23.0）。新しいカーネルは Mode Swap・Swing・Room Tuning Reverb・
/// Speaker Virtualizer。Just Intonation の Mode に Auto、Multi Channel Panel に Ch ごとの極性反転が増えた。
final class Upstream223Tests: XCTestCase {
    private func spec(_ type: String) throws -> ETEffect {
        try XCTUnwrap(ETCatalog.first { $0.type == type }, "\(type) が目録に無い")
    }

    private func disabled(_ type: String, _ key: String, _ values: [String: Float]) -> Bool {
        ETParamGate.isDisabled(type: type, key: key) { values[$0] }
    }

    func testCurrentCatalog() {
        XCTAssertEqual(ETUpstreamVersion, "0.23.0")
        XCTAssertEqual(ETUpstreamAppVersion, "2.23.0")
        XCTAssertEqual(ETCatalog.count, 122)
        XCTAssertEqual(ETCatalog.reduce(0) { $0 + $1.params.count }, 764)
    }

    // MARK: Mode Swap

    func testModeSwapLayout() throws {
        let s = try spec("ModeSwapPlugin")
        XCTAssertEqual(s.name, "Mode Swap")
        XCTAssertEqual(s.category, "modulation")
        XCTAssertEqual(s.paramsHash, 0x32caacff)
        XCTAssertEqual(s.defaults, [0, 0, 0])
        XCTAssertEqual(s.params.map(\.key), ["im", "ky", "ms"])
        guard case .enumeration(let modes) = s.params[0].kind,
              case .enumeration(let scales) = s.params[2].kind else {
            return XCTFail("Input Mode と Minor Scale は選択肢")
        }
        XCTAssertEqual(modes, ["Auto", "Major", "Minor"])
        XCTAssertEqual(scales, ["Natural", "Harmonic", "Melodic"])
    }

    /// mode_swap.js:4-8。Just Intonation と同じく mono と stereo-pair だけ。
    func testModeSwapRunsOnlyOnStereoPairs() {
        let type = ETChainEditing.modeSwapType
        for spec: Int8 in [-1, 16, 17, 23] {
            XCTAssertFalse(ETChainEditing.isChannelBypassed(type: type, channelSpec: spec), "\(spec)")
        }
        for spec: Int8 in [-2, 0, 1, 5] {
            XCTAssertTrue(ETChainEditing.isChannelBypassed(type: type, channelSpec: spec), "\(spec)")
        }
    }

    /// key-mode-plugin.js と mode_swap.js の createUI の refresh。Auto の間は Key、
    /// Input Mode が Minor の間は Minor Scale を止める。
    func testKeyModeGates() {
        XCTAssertTrue(disabled("ModeSwapPlugin", "ky", ["im": 0]))
        XCTAssertFalse(disabled("ModeSwapPlugin", "ky", ["im": 1]))
        XCTAssertFalse(disabled("ModeSwapPlugin", "ky", ["im": 2]))
        XCTAssertFalse(disabled("ModeSwapPlugin", "ms", ["im": 0]))
        XCTAssertFalse(disabled("ModeSwapPlugin", "ms", ["im": 1]))
        XCTAssertTrue(disabled("ModeSwapPlugin", "ms", ["im": 2]))
        XCTAssertFalse(disabled("ModeSwapPlugin", "im", ["im": 0]))
        XCTAssertTrue(disabled("JustIntonationPlugin", "ky", ["md": 2]))
        XCTAssertFalse(disabled("JustIntonationPlugin", "ky", ["md": 0]))
        XCTAssertFalse(disabled("JustIntonationPlugin", "ky", ["md": 1]))
        XCTAssertFalse(disabled("JustIntonationPlugin", "md", ["md": 2]))
    }

    /// key_status.h の writeKeyStatus（版 1・12 バイト）と key-mode-plugin.js の状態行。
    func testKeyStatusFrame() {
        func frame(_ words: [UInt32], version: UInt16 = 1) -> ETFrame {
            var bytes: [UInt8] = []
            for w in words { withUnsafeBytes(of: w.littleEndian) { bytes.append(contentsOf: $0) } }
            return ETFrame(type: ETFrameType.keyStatus.rawValue, version: version, tapId: 1, sequence: 1,
                           dropped: false, payload: bytes)
        }
        XCTAssertEqual(ETFrameType.keyStatus.rawValue, 36)
        let major = ETKeyStatus(frame([48000, 2400, 9]))
        XCTAssertEqual(major?.keyName, "A Major")
        XCTAssertEqual(ETKeyStatus.statusText(major, automatic: true), "Latency: 50.0 ms · Key: A Major")
        XCTAssertEqual(ETKeyStatus.statusText(major, automatic: false), "Latency: 50.0 ms")
        XCTAssertEqual(ETKeyStatus(frame([48000, 0, 13]))?.keyName, "C# Minor")
        XCTAssertNil(ETKeyStatus(frame([48000, 0, 24]))?.keyName)
        XCTAssertNil(ETKeyStatus(frame([48000, 0, 255]))?.keyName)
        XCTAssertEqual(ETKeyStatus.statusText(ETKeyStatus(frame([96000, 0, 255])), automatic: true),
                       "Latency: 0.0 ms · Key: —")
        XCTAssertEqual(ETKeyStatus.statusText(nil, automatic: true), "Latency: — · Key: —")
        XCTAssertNil(ETKeyStatus(frame([48000, 0, 9], version: 2)))
        XCTAssertNil(ETKeyStatus(frame([0, 0, 9])))
        XCTAssertNil(ETKeyStatus(frame([48000, 0])))
    }

    // MARK: Swing

    func testSwingLayout() throws {
        let s = try spec("SwingPlugin")
        XCTAssertEqual(s.paramsHash, 0x378f6eda)
        XCTAssertEqual(s.defaults, [12.5, 0, 0])
        XCTAssertEqual(s.params.map(\.key), ["am4", "am8", "am16"])
    }

    // MARK: Multi Channel Panel

    /// 2.23.0 で Ch ごとの極性反転（p）が末尾に足された。前の 79 個の並びは変わらない。
    func testMultiChannelPanelPolarity() throws {
        let s = try spec("MultiChannelPanelPlugin")
        XCTAssertEqual(s.paramsHash, 0xd3e936c3)
        XCTAssertEqual(s.floatCount, 95)
        let p = try XCTUnwrap(s.params.first { $0.key == "p" })
        XCTAssertEqual(p.name, "invertPolarity")
        XCTAssertEqual(p.offset, 79)
        XCTAssertEqual(p.count, 16)
        XCTAssertEqual(try XCTUnwrap(s.params.first { $0.key == "l" }).offset, 64)
    }

    // MARK: Room Tuning Reverb

    /// PC の Room Tuning が保存した部屋から作る。一覧には出さないが、PC の鎖が読めるよう目録には残す。
    func testRoomTuningReverbIsInCatalog() throws {
        let s = try spec("RoomTuningReverbPlugin")
        XCTAssertEqual(s.paramsHash, 0x96be6b1a)
        XCTAssertEqual(s.floatCount, 7)
    }
}
