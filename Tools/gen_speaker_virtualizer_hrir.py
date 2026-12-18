#!/usr/bin/env python3
"""Speaker Virtualizer（2.23.0）の頭の応答を、アプリが読む JSON へ写す。

上流は js/speaker-virtualizer/hrir-data.generated.js に `export const HRIR_DATA = {...};` の形で
持っている（scripts/gen-speaker-virtualizer-hrir.py が SADIE II から作る。48 kHz・5 方向・
16 ビット）。中身は JSON なので、JS の頭と尻を外してそのまま書く。数と base64 の字は
変えない（設計は上流の design-core.js と同じ数を出す。SpeakerVirtualizerDesign.swift）。

    python3 Tools/gen_speaker_virtualizer_hrir.py

読むのは Vendor/effetune の作業ツリー（setup.sh のほかの生成と同じ。版は gen_catalog.py が
固定した版と照らしている）。書く先は Sources/EffeTuneLive/Resources/SpeakerVirtualizer/。
"""

import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCE = os.path.join(ROOT, "Vendor", "effetune", "js", "speaker-virtualizer", "hrir-data.generated.js")
DEST_DIR = os.path.join(ROOT, "Sources", "EffeTuneLive", "Resources", "SpeakerVirtualizer")
DEST = os.path.join(DEST_DIR, "speaker-virtualizer-hrir.json")


def main() -> int:
    with open(SOURCE, encoding="utf-8") as f:
        text = f.read()
    match = re.search(r"export const HRIR_DATA = (\{.*\});\s*$", text, re.S)
    if not match:
        print(f"!! {SOURCE} に HRIR_DATA が無い", file=sys.stderr)
        return 1
    data = json.loads(match.group(1))
    for key in ("sampleRate", "angles", "taps", "heads"):
        if key not in data:
            print(f"!! HRIR_DATA に {key} が無い", file=sys.stderr)
            return 1
    for head in data["heads"]:
        if set(head) != {"id", "label", "scale", "samples"}:
            print(f"!! 頭 {head.get('id')} の鍵が違う: {sorted(head)}", file=sys.stderr)
            return 1
    os.makedirs(DEST_DIR, exist_ok=True)
    body = json.dumps(data, ensure_ascii=False, separators=(",", ":")) + "\n"
    with open(DEST, "w", encoding="utf-8", newline="\n") as f:
        f.write(body)
    print(f"speaker virtualizer: {len(data['heads'])} 頭 / {len(data['angles'])} 方向 / {data['taps']} タップ")
    return 0


if __name__ == "__main__":
    sys.exit(main())
