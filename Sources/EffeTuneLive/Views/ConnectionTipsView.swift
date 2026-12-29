//  ConnectionTipsView.swift
//  こちらから直せない iOS 側の制約と、その外し方。
//  issue 1 本につき 1 節、最後に共通の手順（番号付き 3 段）。
//
//  **手順の節にはリンクを付けない。**どの issue にも属さない。
//
//  **説明はこの画面にだけ置く。**他の画面には入口の札が 1 つずつあるだけ
//  （Settings の Known limitations と ConnectBanner の Help）。footer や注記は足さない。
//
//  **日英はこのファイルの中だけで持つ。**アプリの残りは英語のまま。
//  String Catalog も Localizable.strings も作らない。
//
//  **言語はバーの真ん中のセグメントで選ばせる。**Settings の面の切り替えと同じ部品。
//  選んだ側を "tips.language"（"en" / "ja"）に残す。一度も選んでいなければ
//  Locale.preferredLanguages の先頭で決める。
//  先頭だけで決めていたころは、端末を英語のまま使っている日本の人（en-JP）が
//  日本語に辿り着けなかった。Bundle.main.preferredLocalizations は
//  バンドルに en しか無いので常に en を返す。
//
//  字は全部 Text(verbatim:) で渡す。LocalizedStringKey として引かせない。
//
//  **押しても push しない。**リンクは Safari を開くだけなので、
//  Settings のシートの中でも 1 段で済む（LicensesView の頭と同じ理由）。

import SwiftUI

struct ConnectionTipsView: View {
    /// 選んだ側だけ覚える。**一度も選んでいなければ nil** で、端末の言語に従う。
    @AppStorage("tips.language") private var chosen: ETTips.Language?

    /// 言語はここで決めて、題・本文・リンク・読み上げで揃える。
    private var ja: Bool { (chosen ?? ETTips.defaultLanguage) == .ja }

    var body: some View {
        List {
            // **言語も身元に入れる**（ETTip.Shown）。issueの番号だけで引いていたころは、
            // 開いたまま日本語に替えても節が英語のまま残り、ForEachの外にある最後の
            // 手順の節だけが替わった（シミュレータ、上端でも下端でも。開き直すと直る）。
            ForEach(ETTips.all.map { ETTip.Shown(tip: $0, ja: ja) }) { shown in
                let tip = shown.tip
                let c = ja ? tip.ja : tip.en
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        // 題は ETNoticeRow と同じ字の大きさ。
                        Text(verbatim: c.title)
                            .font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        Text(verbatim: c.act)
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: c.why)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 4)
                    Link(destination: tip.url) {
                        Text(verbatim: ja ? ETTips.linkLabel.ja : ETTips.linkLabel.en)
                    }
                    .font(.footnote)
                    // **読み上げでは題を付ける。**見た目の字だけでは同じリンクが 3 本並ぶ。
                    // 見た目の字も残す（音声コントロールはその字で押す）。
                    .accessibilityLabel(Text(verbatim: ja ? "\(c.title)。\(ETTips.linkLabel.ja)"
                                                          : "\(c.title), details on GitHub"))
                }
            }
            // **最後に共通の手順。**どの節にも当てはまらないときに上から順に試す。
            // Canvas の曲はこの手順では直らないので、節より先に置かない。
            Section { ETTipSteps(procedure: ja ? ETTips.procedure.ja : ETTips.procedure.en) }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // **Settings の面の切り替えと同じ部品を同じ場所に置く**（SettingsView の toolbar）。
            // 行の頭に置いていたころは、同じアプリの中で切り替えが 2 通りの見た目になっていた。
            // principal は題の場所なので題は持たない。Settings も持っていない。
            // Done はシートを出す側（PipelineView）が足す。Settings から押したときは戻るだけ。
            // セグメントは UISegmentedControl で Menu ではない（SettingsRows.swift の頭）。
            ToolbarItem(placement: .principal) { ETTipsLanguagePicker(chosen: $chosen) }
        }
    }
}

/// コントロールセンターで空間オーディオを入れる手順。AirPods Spatial Audio の画面の Help から。
struct SpatialTipsView: View {
    @AppStorage("tips.language") private var chosen: ETTips.Language?
    private var ja: Bool { (chosen ?? ETTips.defaultLanguage) == .ja }

    var body: some View {
        List {
            Section { ETTipSteps(procedure: ja ? ETTips.spatial.ja : ETTips.spatial.en) }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { ETTipsLanguagePicker(chosen: $chosen) }
        }
    }
}

private struct ETTipsLanguagePicker: View {
    @Binding var chosen: ETTips.Language?

    var body: some View {
        Picker("", selection: Binding(get: { chosen ?? ETTips.defaultLanguage }, set: { chosen = $0 })) {
            Text(verbatim: "English").tag(ETTips.Language.en)
            Text(verbatim: "日本語").tag(ETTips.Language.ja)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}

/// 題・前置き・番号の付いた手順。
private struct ETTipSteps: View {
    let procedure: (title: String, intro: String, steps: [String])

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: procedure.title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: procedure.intro)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(procedure.steps.enumerated()), id: \.offset) { i, step in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: "\(i + 1).")
                        .monospacedDigit()
                    Text(verbatim: step)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.body)
                // 番号と本文を 1 回で読ませる。
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct ETTip: Identifiable {
    let issue: Int
    let en: Copy
    let ja: Copy
    var id: Int { issue }
    var url: URL { URL(string: "https://github.com/satomasahiro2005/EffectDeck/issues/\(issue)")! }

    /// 題・やること・理由を 1 つずつ。**理由は 1 節まで。**詳しい話は issue にある。
    struct Copy {
        let title, act, why: String
    }

    /// 画面に出す1節。**身元はissueの番号と言語。**番号だけだと、言語を替えても
    /// Listが節を同じものとみなして描き直さなかった。
    struct Shown: Identifiable {
        let tip: ETTip
        let ja: Bool
        var id: String { "\(tip.issue)-\(ja ? "ja" : "en")" }
    }
}

/// **修飾子を付けない。**private にすると同じファイルの ConnectionTipsView からも
/// 見えなくなる。ファイルの外へ出さないのは、この enum 自体の private が受け持つ。
private enum ETTips {
    /// 値はそのまま "tips.language" に入る字。
    enum Language: String { case en, ja }

    /// **既定を広げない。**地域（JP）や 2 番目以降の言語は見ない。
    /// 外れてもバーのセグメントで 1 回選べば直る。
    static var defaultLanguage: Language {
        (Locale.preferredLanguages.first?.hasPrefix("ja") ?? false) ? .ja : .en
    }

    /// **口語にしない。**題も本文も落ち着いた語で書く（真面目な道具として出している）。
    static let linkLabel = (en: "Details (GitHub)", ja: "詳細（GitHub・英語）")

    /// 題と手順。**軽い順に並べる。**先の段で直れば次へ進まない。
    /// 2026.09.17 から上げた後に音声が届かない件（#2）は 3 段目で直るので節を持たない。
    static let procedure = (
        en: (title: "If none of the above applies",
             intro: "Try these in order.",
             steps: ["Restart the player app.",
                     "Restart EffectDeck.",
                     "Restart the iPhone."]),
        ja: (title: "上記のいずれにも当てはまらない場合",
             intro: "上から順にお試しください。",
             steps: ["プレイヤーアプリを再起動する",
                     "EffectDeckを再起動する",
                     "iPhoneを再起動する"])
    )

    /// 空間オーディオの入れ方。**EffectDeck を画面に出したまま開かせる。**ほかのアプリの上で開くと、
    /// そのアプリのものが出て、EffectDeck のものは選べない。
    static let spatial = (
        en: (title: "Turn on Spatial Audio",
             intro: "Control Center changes Spatial Audio for the app on screen, so keep EffectDeck open.",
             steps: ["Open EffectDeck and turn on AirPods Spatial Audio.",
                     "Swipe down from the top right corner to open Control Center.",
                     "Touch and hold the volume slider.",
                     "Tap Spatial Audio at the bottom right.",
                     "Choose Head Tracked to keep the sound in place when you turn your head, "
                         + "or Fixed to make it move with you."]),
        ja: (title: "空間オーディオをオンにする",
             intro: "コントロールセンターの空間オーディオは、画面に出ているアプリのものが切り替わります。"
                 + "EffectDeckを開いたまま操作してください。",
             steps: ["EffectDeckを開き、AirPods Spatial Audioをオンにする",
                     "画面の右上から下にスワイプして、コントロールセンターを開く",
                     "音量のスライダーを長押しする",
                     "右下の「空間オーディオ」をタップする",
                     "頭を動かしても音の位置を保つには「ヘッドトラッキング」、頭と一緒に動かすには「固定」を選ぶ"])
    )

    /// **よく当たる順。**Canvas の 2 件は続けて置く。
    /// **止めている間に選んだら戻る、という節は置かない**（#1 の訂正）。
    /// 止めている間や何も鳴らしていない間に選んでも基本的に戻されない。
    /// 一時停止が原因と確かめた失敗は無い（A-10 の非動画の切断も mediaIsPlaying=YES だった）。
    /// **問題は接続する時に起きる。**題は「再生されない」でなく「接続できない」「接続が切れる」で書く。
    /// **日本語と英数字のあいだに空白を入れない。**
    static let all: [ETTip] = [
        // 日本語はオーナーの文面（2026-09-26）をそのまま使う。英語はそれに合わせて書いた。
        ETTip(issue: 1,
              en: .init(title: "Spotify tracks with Canvas enabled cannot connect to EffectDeck",
                        act: "Update Spotify to the latest version.",
                        why: "On older versions of Spotify, iOS treats playback that includes a Canvas "
                           + "as video and refuses the connection to EffectDeck."),
              ja: .init(title: "SpotifyでCanvasが有効な曲を再生するとEffectDeckに接続できない",
                        act: "Spotifyを最新版にアップデートしてください。",
                        why: "古いバージョンのSpotifyでは、Canvasを含む再生がiOSで動画として扱われ、EffectDeckへの接続が拒否されます。")),
        ETTip(issue: 4,
              en: .init(title: "Spotify sometimes cannot connect to EffectDeck, even on tracks "
                             + "without a Canvas",
                        act: "Restart Spotify, then connect to EffectDeck again.",
                        why: "When Spotify has a video (such as a Canvas) loaded, iOS treats it as playing video, even while paused."),
              ja: .init(title: "SpotifyでCanvasのない曲でもEffectDeckに接続できないことがある",
                        act: "Spotifyを再起動してから、もう一度EffectDeckに接続してください。",
                        why: "Spotifyに動画（Canvasなど）が読み込まれていると、一時停止中でもiOSは動画の再生中と判定します。")),
        ETTip(issue: 3,
              en: .init(title: "Playing a YouTube video may disconnect EffectDeck",
                        act: "Restart YouTube, then connect to EffectDeck again. "
                           + "The same video usually connects.",
                        why: "Depending on YouTube's playback state, iOS may end the connection "
                           + "to EffectDeck."),
              ja: .init(title: "YouTubeの動画を再生するとEffectDeckとの接続が切れることがある",
                        act: "YouTubeを再起動してから、もう一度EffectDeckに接続してください。同じ動画でも接続できることが多いです。",
                        why: "YouTubeの再生状態によっては、iOSがEffectDeckとの接続を解除することがあります。")),
    ]
}
