"""Turn feature/screencapturekit into a separate demo app (ai.nemut.effetune.sck).
The Media Device Extension entitlement key must not be on the app at all: its mere presence
makes replayd treat the app as a casting app and SCK fails with -3801.
Run once from the repo root."""
import pathlib
import re

root = pathlib.Path(__file__).resolve().parents[1]


def edit(rel, reps):
    p = root / rel
    s = p.read_text(encoding="utf-8")
    for a, b in reps:
        assert s.count(a) == 1, (rel, a[:60])
        s = s.replace(a, b)
    p.write_text(s, encoding="utf-8")


edit("project.yml", [
    ("        PRODUCT_BUNDLE_IDENTIFIER: ai.nemut.effetune\n        PRODUCT_NAME: EffectDeck\n",
     "        PRODUCT_BUNDLE_IDENTIFIER: ai.nemut.effetune.sck\n        PRODUCT_NAME: EffectDeck\n"),
    ("        ET_APPICON: EffeTuneLive\n", "        ET_APPICON: EffectDeckPublicBeta\n"),
    ("""      - target: EffeTuneLiveExtension
        embed: true
        codeSign: true
      # 共有シートの受け口。Safari の raw リンクを落として App Group へ置く。
      - target: EffectDeckShare
        embed: true
        codeSign: true
""", """      # ScreenCaptureKit のデモ版は拡張を同梱しない（MDE の entitlement があると SCK が -3801）。
"""),
])

ent = root / "Sources/EffeTuneLive/EffeTuneLive.entitlements"
ent.write_text("""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<!-- ScreenCaptureKit のデモ版（ai.nemut.effetune.sck）。
	     com.apple.developer.media-device-extension は置かない。キーがあるだけで
	     replayd が casting アプリ扱いにし SCK が -3801 になる。
	     App Group・iCloud・associated domains も別 bundle では要らないので外す。 -->
</dict>
</plist>
""", encoding="utf-8")

edit("Sources/EffeTuneLive/Info.plist", [
    ("<key>CFBundleDisplayName</key>\n\t<string>EffectDeck</string>",
     "<key>CFBundleDisplayName</key>\n\t<string>EffectDeck SCK</string>"),
])

edit("Sources/EffeTuneLive/PreferencesValues.swift", [
    ("""    /// 保存した取り込み元。無い・知らない値なら Media Device。
    static func audioSource(_ stored: Any?) -> ETAudioSource {
        ETAudioSource(rawValue: stored as? String ?? "") ?? .mediaDevice
    }""", """    /// 保存した取り込み元。ScreenCaptureKit のデモ版は無い・知らない値なら Screen Capture。
    static func audioSource(_ stored: Any?) -> ETAudioSource {
        ETAudioSource(rawValue: stored as? String ?? "") ?? .screenCapture
    }"""),
])
print("ok")
