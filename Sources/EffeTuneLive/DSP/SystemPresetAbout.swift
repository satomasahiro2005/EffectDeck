//  SystemPresetAbout.swift
//  同梱プリセットの一言の説明。一覧の名前の下に、エフェクトの説明（ETEffect.about）と同じ形で出す。
//
//  上流のプリセットは名前しか持っていないので、中身の段と値を見て書いた（EffeTune 2.23.0）。
//  生成物（SystemPresets.swift）には書かない。上流が増やしたときに書き忘れないよう、
//  全部に説明があることを SystemPresetAboutTests が見る。

extension ETSystemPreset {

    var about: String { Self.abouts[id] ?? "" }

    /// 鍵は id（分類/名前）。
    static let abouts: [String: String] = [
        "4 Channel/Matrix": "Rear pair plays the difference between left and right, delayed 30 ms",
        "4 Channel/Rear Reverb": "Adds reverb from the rear pair and leaves the front dry",

        ETSpatialPresets.title + "/Upmix": "Keeps vocals in front and spreads ambience around you",
        ETSpatialPresets.title + "/Upmix Wide": "Like Upmix, with instruments and ambience spread wider",
        ETSpatialPresets.title + "/Club Stage": "A stage in front of you in a small venue with short reverb",
        ETSpatialPresets.title + "/Arena Stage": "A stage in front of you in a large arena with long reverb",

        "Amp Simulation/Tube Amp": "Tube-style saturation with power supply sag and fuller bass",

        "Lo-Fi/Authentic Vinyl": "A worn record with pops, crackle, rumble and 50 Hz hum",
        "Lo-Fi/Dsd Noise": "Adds noise above 40 kHz, as DSD recordings have",
        "Lo-Fi/Needle Drop": "Thin, nearly mono sound, like listening to the needle itself",
        "Lo-Fi/Old R2r Dac": "An early 16-bit, 44.1 kHz ladder DAC with bit errors and jitter",
        "Lo-Fi/Old Radio": "Mono, narrow and noisy, with drifting pitch",
        "Lo-Fi/Vinyl": "A clean record with light surface noise and gentle wow",

        "Mastering/Acoustic": "Light compression with a natural tone",
        "Mastering/Classical": "Almost no compression, keeps the dynamics",
        "Mastering/EDM": "Very loud and dense, with punchy bass",
        "Mastering/Hip-Hop": "Loud, with extra punch in the bass",
        "Mastering/Jazz": "Very light compression, keeps the dynamics",
        "Mastering/J-Pop Dense": "Extremely loud and dense, with softened peaks",
        "Mastering/Metal": "Very loud and dense, with a smoother attack",
        "Mastering/Pop": "Moderately loud, with harsh highs held back",
        "Mastering/R&B and Soul": "Smooth, moderate compression",
        "Mastering/Rock": "Loud, with a slightly sharper attack",

        "Others/Dsd Noise Listening": "Shifts ultrasonic noise down 4 octaves so you can hear it",
        "Others/Karaoke": "Removes sound in the center, usually the vocals",

        "Processor/Bbe": "Adds clarity with phase shift and dynamic highs",
        "Processor/Fm Radio": "FM station sound: multiband compression, wide stereo and light noise",

        "Spatial/Live": "Like a live recording: narrower stereo, softer highs and hall reverb",
        "Speaker Simulation/Vintage Full Range": "An old full-range speaker with cone resonance and distortion",
        "Utilities/Bgm": "Fuller bass at low volume, for background listening",

        "Visualize/All Analyzers": "Spectrogram, spectrum, stereo, waveform and level meters together",
        "Visualize/Instrument Colors": "Piano roll colored by vocal, bass and other",
    ]
}
