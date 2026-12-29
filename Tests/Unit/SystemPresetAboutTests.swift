//  SystemPresetAboutTests.swift
//  同梱プリセットの説明（DSP/SystemPresetAbout.swift）と、並び。

import XCTest

final class SystemPresetAboutTests: XCTestCase {

    /// 上流が増やしたのに説明を書き忘れた、名前が替わって浮いた、を両方止める。
    func testEveryPresetHasOneLine() {
        XCTAssertEqual(Set(ETSystemPreset.abouts.keys), Set(ETBundledPresets.map(\.id)))
        for preset in ETBundledPresets {
            XCTAssertFalse(preset.about.isEmpty, preset.id)
            XCTAssertLessThanOrEqual(preset.about.count, 70, preset.id)
            XCTAssertFalse(preset.about.hasSuffix("."), "\(preset.id): 効果の説明と同じく、終わりの点は付けない")
        }
        XCTAssertEqual(Set(ETSystemPreset.abouts.values).count, ETSystemPreset.abouts.count, "同じ説明が 2 つある")
    }

    /// 分類の名前の順。AirPods のものは 4 Channel の次に来る。
    func testCategoriesAreInOrder() {
        var seen = Set<String>()
        let categories = ETBundledPresets.map(\.category).filter { seen.insert($0).inserted }
        XCTAssertEqual(categories, categories.sorted())
        XCTAssertEqual(Array(categories.prefix(3)), ["4 Channel", ETSpatialPresets.title, "Amp Simulation"])
        XCTAssertEqual(ETBundledPresets.filter { $0.category == ETSpatialPresets.title }.map(\.name),
                       ETSpatialPresets.all.map(\.name))
    }
}
