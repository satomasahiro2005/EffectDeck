//  SpeakerVirtualizerDesignTests.swift
//  Speaker Virtualizer（2.23.0）の設計を、上流の design-core.js が作った見本と照らす。
//
//  見本は Tests/Fixtures/Designers/speaker-virtualizer-golden.json（Tools/golden/speaker_virtualizer_golden.mjs）。
//  頭の応答は Resources/SpeakerVirtualizer/speaker-virtualizer-hrir.json（上流の JS と同じ中身）。
//
//  壊れると: ヘッドホンで聞いたときの定位と音色が上流の PC 版と変わる。並びを取り違えると
//  左右が入れ替わり、立ち上がりの位置がずれるとカーネルの fd と合わずに dry と wet が食い違う。

import XCTest
import Foundation

final class SpeakerVirtualizerDesignTests: XCTestCase {

    private struct Golden: Decodable {
        struct Case: Decodable {
            let name: String
            let input: Input
            let taps: Int
            let sampleRate: Int
            let topology: Int
            let channels: [DesignersBGolden.Numbers]
            let config: Input
        }
        struct Input: Decodable {
            let sampleRate: Int?
            let hd: String?
            let sa: Int?
            let hs: Double?
            let tc: Double?
            let rm: Double?
            let rd: Double?
        }
        struct ErrorCase: Decodable {
            let name: String
            let input: Input
            let code: String?
        }
        let upstreamVersion: String
        let heads: [String]
        let angles: [Int]
        let filterDelay: [String: Int]
        let cases: [Case]
        let errors: [ErrorCase]
    }

    private static func load() throws -> (Golden, SpeakerVirtualizerDesign.HRIRData) {
        let goldenURL = try XCTUnwrap(TestResource.url("speaker-virtualizer-golden", "json"))
        let golden = try JSONDecoder().decode(Golden.self, from: Data(contentsOf: goldenURL))
        let hrirURL = try XCTUnwrap(TestResource.url("speaker-virtualizer-hrir", "json")
                                    ?? TestResource.url("speaker-virtualizer-hrir", "json",
                                                        subdirectory: "Sources/EffeTuneLive/Resources/SpeakerVirtualizer"))
        let hrir = try SpeakerVirtualizerDesign.HRIRData(json: Data(contentsOf: hrirURL))
        return (golden, hrir)
    }

    private static func config(_ input: Golden.Input) -> SpeakerVirtualizerDesign.Config {
        var config = SpeakerVirtualizerDesign.Config()
        if let v = input.sampleRate { config.sampleRate = v }
        if let v = input.hd { config.head = v }
        if let v = input.sa { config.angle = v }
        if let v = input.hs { config.headSize = v }
        if let v = input.tc { config.toneCorrection = v }
        if let v = input.rm { config.room = v }
        if let v = input.rd { config.roomDecay = v }
        return config
    }

    func testDataMatchesUpstream() throws {
        let (golden, hrir) = try Self.load()
        XCTAssertEqual(golden.upstreamVersion, ETUpstreamAppVersion)
        XCTAssertEqual(hrir.heads.map(\.id), golden.heads)
        XCTAssertEqual(hrir.angles, golden.angles)
        XCTAssertEqual(hrir.sampleRate, SpeakerVirtualizerDesign.hrirSampleRate)
        for (rate, fd) in golden.filterDelay {
            XCTAssertEqual(SpeakerVirtualizerDesign.filterDelay(sampleRate: Int(rate)!), fd, rate)
        }
    }

    func testDesignsMatchUpstream() throws {
        let (golden, hrir) = try Self.load()
        XCTAssertEqual(golden.cases.count, 6)
        for entry in golden.cases {
            let design = try SpeakerVirtualizerDesign.design(Self.config(entry.input), data: hrir)
            XCTAssertEqual(design.config, Self.config(entry.config), entry.name)
            XCTAssertEqual(design.taps, entry.taps, entry.name)
            XCTAssertEqual(design.config.sampleRate, entry.sampleRate, entry.name)
            XCTAssertEqual(entry.topology, 3, "trueStereo")
            XCTAssertEqual(design.channels.count, 4, entry.name)
            for (path, expected) in entry.channels.enumerated() {
                let want = expected.floats
                let got = design.channels[path]
                XCTAssertEqual(got.count, want.count, "\(entry.name) path \(path)")
                guard got.count == want.count else { continue }
                // 上流の値は Float32 に落としたもの。設計の途中は Double で同じ順に回すので、
                // 差は最後の丸めと libm の 1 ulp 程度。いちばん大きい山に対して 1e-5 で見る。
                let peak = want.map { abs($0) }.max() ?? 0
                var worst: Float = 0
                var at = 0
                for index in 0..<want.count where abs(got[index] - want[index]) > worst {
                    worst = abs(got[index] - want[index])
                    at = index
                }
                XCTAssertLessThanOrEqual(worst, max(1e-5 * peak, 1e-9),
                                         "\(entry.name) path \(path) index \(at): \(got[at]) vs \(want[at])")
            }
        }
    }

    func testErrorsMatchUpstream() throws {
        let (golden, hrir) = try Self.load()
        for entry in golden.errors {
            do {
                _ = try SpeakerVirtualizerDesign.design(Self.config(entry.input), data: hrir)
                XCTAssertNil(entry.code, entry.name)
            } catch let error as SpeakerVirtualizerDesign.DesignError {
                XCTAssertEqual(error.code, entry.code, entry.name)
            }
        }
    }

    /// xorshift32 の並び（design-core.js:260-268）。JS の 32 ビット整数の演算と同じになること。
    func testNoiseIsXorshift() {
        let noise = SpeakerVirtualizerDesign.createNoise(seed: 1, length: 3)
        // 1 → 270369 → 67634689 → 2647435461（xorshift32 の既知の並び）。
        XCTAssertEqual(noise[0], (270369 / 2147483648 - 1) * 3.0.squareRoot(), accuracy: 1e-15)
        XCTAssertEqual(noise[1], (67634689 / 2147483648 - 1) * 3.0.squareRoot(), accuracy: 1e-15)
        XCTAssertEqual(noise[2], (2647435461 / 2147483648 - 1) * 3.0.squareRoot(), accuracy: 1e-15)
    }
}
