import XCTest
import Foundation

/// 上流 2.21.0（DSP 0.21.0）。新しいカーネルは Just Intonation だけ。
/// 2.20.x と 2.21.0 のほかの中身はデスクトップ向け（ネイティブの音声ドライバ・VST 3・Android）。
final class Upstream221Tests: XCTestCase {
    private func spec(_ type: String) throws -> ETEffect {
        try XCTUnwrap(ETCatalog.first { $0.type == type }, "\(type) が目録に無い")
    }

    func testCurrentCatalogAndSoundFontLayout() throws {
        XCTAssertEqual(ETUpstreamVersion, "0.21.0")
        XCTAssertEqual(ETUpstreamAppVersion, "2.21.0")
        XCTAssertEqual(ETCatalog.count, 118)
        XCTAssertEqual(ETCatalog.reduce(0) { $0 + $1.params.count }, 746)
        // SoundFont Player は一覧に出さない（2.18.0 の決定）。PC の鎖が読めるよう並びだけ追う。
        let s = try spec("SoundFontPlayerPlugin")
        XCTAssertEqual(s.paramsHash, 0x98b0761b)
        XCTAssertEqual(s.floatCount, 15)
        XCTAssertEqual(s.params.sorted { $0.offset < $1.offset }.map(\.key),
                       ["mc", "pl", "og", "sq", "af", "pm", "pc", "sc", "rg", "rs", "rx", "tr", "mco", "tu", "tk"])
        XCTAssertEqual(s.defaults, [0, 256, 0, 1, 1, -1, 0, 0, 1, 1, 1, 0, 0, 0, 0])
    }

    // MARK: Just Intonation

    func testJustIntonationLayout() throws {
        let s = try spec("JustIntonationPlugin")
        XCTAssertEqual(s.name, "Just Intonation")
        XCTAssertEqual(s.category, "modulation")
        XCTAssertEqual(s.paramsHash, 0xa30f649b)
        XCTAssertEqual(s.floatCount, 2)
        XCTAssertEqual(s.defaults, [0, 0])
        XCTAssertEqual(s.params.map(\.key), ["ky", "md"])
        guard case .enumeration(let keys) = s.params[0].kind,
              case .enumeration(let modes) = s.params[1].kind else {
            return XCTFail("Key と Mode は選択肢")
        }
        XCTAssertEqual(keys, ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"])
        XCTAssertEqual(modes, ["Major", "Minor"])
    }

    /// 上流は mono と stereo-pair しか受けない（just_intonation.js:15-19）。
    /// 既定（-1）と対（16 以降）だけ回し、All と単独の Ch は段ごと外す。
    func testJustIntonationRunsOnlyOnStereoPairs() {
        let type = ETChainEditing.justIntonationType
        for spec: Int8 in [-1, 16, 17, 23] {
            XCTAssertFalse(ETChainEditing.isChannelBypassed(type: type, channelSpec: spec), "\(spec)")
        }
        for spec: Int8 in [-2, 0, 1, 5] {
            XCTAssertTrue(ETChainEditing.isChannelBypassed(type: type, channelSpec: spec), "\(spec)")
        }
    }
}
