//  AudioIO.swift
//  拡張から届いた PCM を EffeTune の鎖へ通して、スピーカーへ返す。
//
//  なぜこのアプリが鳴らす役なのか（実機のログで確定）:
//    Media Device Extension を同梱したアプリは AVAudioSession を開けない（'!pla'）。
//    拡張プロセス自身も開けない（'msrv'）。
//    だから拡張は EffectDeck Bridge が運び、音はこのアプリが出す。
//
//  開始/停止のボタンは持たない。拡張が繋がったら自分で鳴らし始め、切れたら畳む。
//  鎖を切りたいときは Effect Pipeline の ON を切る（素通しになる）。
//  素通しのあいだは 96/192kHz への往復を飛ばし、同じ遅れだけの輪で通す。
//
//  DSP は入力より高いレートで回せる。EffeTune が AudioContext を 96kHz で開いて
//  非線形エフェクトの折り返しを減らしているのと同じことを、両端のリサンプラでやる。
//
//  **値だけで決まる判断はここに置かない。** 実機なしで測れるよう、別のファイルにある:
//    本数・レート・帰還ループの名前・鳴らし始め   AudioSessionRules.swift
//    中断と、最後に start() を試みた時刻           AudioLifecycle.swift
//    レートや本数が食い違ったときの組み直し       RouteRebuildRule.swift
//    ロック画面へ出す中身と、出すかどうか         NowPlayingMode.swift
//    音のスレッドの並べ替えと書き出し             AudioBufferOps.swift
//    無音で休む                                   PowerPolicy.swift
//    仮想デバイスからの引き剥がし                 RouteEscape.swift
//    出力先の鍵と、出力補正を切り替える時機       OutputDevice.swift
//  ここに残すのは AVAudioSession と AVAudioEngine に触る部分だけ。

import AVFoundation
import Darwin
import os

/// 音のスレッドだけが触る置き場。確保はここで先に済ませる。
private final class RenderState {
    let capacity: Int          // 入力レートでのフレーム数の上限
    let factor: Int
    let sampleRate: Double     // 出力（＝入力）レート
    let channels: Int          // 鎖を回す本数。入力リンクだけは常に stereo
    let outputs: Int           // 出口へ書く本数。畳むときだけ channels より少ない

    let interleaved: UnsafeMutablePointer<Float>   // capacity * 2
    let planar: UnsafeMutablePointer<Float>        // capacity * channels
    let hi: UnsafeMutablePointer<Float>            // capacity * factor * channels
    var resampler: OpaquePointer?

    var meter: Float = 0
    var applied: UInt32 = 0
    /// 直近の ETPipeline_Process の戻り値（et_status）。ET_OK は 0。
    var pipeStatus: Int32 = 0
    var elapsed: Double = 0
    var load: Double = 0
    var gate = PowerGate()
    var resting = false
    /// 直前の 1 回を、作らずに 0 で済ませたか（休んでいて、入力も厳密に無音）。
    var quiet = false

    // 素通しのあいだ、往復の代わりに同じだけ遅らせる輪（render の手順 6）。
    // 確保は init（メインスレッド）で済ませる。音のスレッドは触るだけ。
    /// 往復が増やす遅延（ETResampler_LatencySamples）。factor 1 は 0。
    let ringDelay: Int
    /// 輪の長さ（2 の冪）。FIR 2 本ぶんの履歴 2K-1 サンプルを必ず含む長さにする。
    let ringLength: Int
    let ring: UnsafeMutablePointer<Float>          // ringLength * channels
    /// 素通しをやめるとき、輪を並べ直してリサンプラへ流し込む作業場。
    let primeScratch: UnsafeMutablePointer<Float>  // ringLength * channels
    var ringPos = 0
    /// 続けて輪へ流し込んだフレーム数（ringLength で頭打ち）。途切れたら 0 に戻す。
    var ringFed = 0
    /// 速い道がリサンプラとバスを通さずに来ているか。
    var resamplerCold = false

    /// 撮影用の作り物の信号。-ETMock 1 のときだけ入る。
    /// 実機では常に nil なので、音のスレッドでは nil 判定 1 回ぶんしか増えない。
    var mock: ETMockSource?

    private var timebase = mach_timebase_info_data_t()

    init(capacity: Int, sampleRate: Double, factor: Int, plan: ETOutputPlan) {
        let channels = plan.channels
        self.capacity = capacity
        self.sampleRate = sampleRate
        self.factor = factor
        self.channels = channels
        outputs = plan.outputs
        interleaved = .allocate(capacity: capacity * 2)
        planar      = .allocate(capacity: capacity * channels)
        hi          = .allocate(capacity: capacity * factor * channels)
        interleaved.initialize(repeating: 0, count: capacity * 2)
        planar.initialize(repeating: 0, count: capacity * channels)
        hi.initialize(repeating: 0, count: capacity * factor * channels)

        let rs = factor > 1
            ? ETResampler_Create(UInt32(factor), UInt32(channels), UInt32(capacity)) : nil
        resampler = rs
        ringDelay = Int(ETResampler_LatencySamples(rs))
        var length = 1
        while length < 2 * ringDelay + 2 { length <<= 1 }
        ringLength = length
        ring         = .allocate(capacity: length * channels)
        primeScratch = .allocate(capacity: length * channels)
        ring.initialize(repeating: 0, count: length * channels)
        primeScratch.initialize(repeating: 0, count: length * channels)
        if ETMockSource.enabled { mock = ETMockSource(sampleRate: sampleRate) }
    }

    deinit {
        interleaved.deallocate()
        planar.deallocate()
        hi.deallocate()
        ring.deallocate()
        primeScratch.deallocate()
        ETResampler_Destroy(resampler)
    }

    func now() -> Double {
        if timebase.denom == 0 { mach_timebase_info(&timebase) }
        return Double(mach_absolute_time()) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }
}

/// `-ETConsole 1` のときだけ、測るための行を標準出力にも出す。
/// os_log は無線では取り出せないので、`devicectl device process launch --console`
/// から読めるようにするためだけに在る。
///
/// **AudioIO の @MainActor より前に置くこと。** 属性とクラス宣言の間に
/// 挟むと属性がこちらへ付いて、AudioIO が非隔離になり全体が崩れる。
enum ETConsoleLog {
    nonisolated static let on = UserDefaults.standard.string(forKey: "ETConsole") != nil
}

/// float・チャンネルごとに別のバッファの形式。
///
/// `AVAudioFormat(standardFormatWithSampleRate:channels:)` は **3 本以上だと nil を返す**
/// （AVAudioFormat.h）。前はそれを `!` で開けていて、多チャンネルの USB 機器を繋ぐと落ちた。
/// 3 本以上は並びの印（順番どおり）を添えて作る。
enum ETAudioFormat {
    nonisolated static func planar(sampleRate: Double, channels: Int) -> AVAudioFormat? {
        guard channels > 0 else { return nil }
        if channels <= 2 {
            return AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels))
        }
        let tag = kAudioChannelLayoutTag_DiscreteInOrder | AudioChannelLayoutTag(channels)
        return AVAudioChannelLayout(layoutTag: tag).map {
            AVAudioFormat(standardFormatWithSampleRate: sampleRate, channelLayout: $0)
        }
    }
}

@MainActor
final class AudioIO: ObservableObject {

    static let shared = AudioIO()

    private let log = Logger(subsystem: "ai.nemut.effetune", category: "audio")
    /// mediaServicesWereReset のあとは古い engine が死んでいて二度と start しない。
    /// 作り直せるように let ではなく var。
    private var engine = AVAudioEngine()
    private var node: AVAudioSourceNode?
    /// いまの engine で、mixer から出力へつないである本数。
    private var mixerOutputs = 2
    /// 多チャンネルを畳まずに iOS へ渡す出口。立っている間は engine を回さない。
    private(set) var spatial: ETSpatialOutput?
    private var render: RenderState?

    private static let capacity = 4096

    @Published var running = false
    @Published var sampleRate: Double = 48000
    @Published var processingRate: Double = 48000
    /// いま組んである形（鎖を回す本数・出す本数・空間オーディオへ渡しているか）。
    /// 鎖が 3 本目より先を使うか、出力そのものが 3ch 以上あれば 2 本より増える。
    @Published private(set) var plan = ETOutputPlan.make(layout: nil, hardware: 2, canSpatialize: false)
    /// 多チャンネルの出口が足している遅れ（ms）。使っていなければ 0。
    @Published private(set) var surroundMs: Double = 0
    @Published var status = "Stopped"
    @Published var route = "—"
    @Published var listening = false
    @Published var hasPeer = false
    @Published var received: UInt64 = 0
    /// 出力のピーク。**@Published ではない。**
    /// Sources のどのビューも読んでいない（メーターは Telemetry の枠を読む）のに
    /// 30Hz で publish していて、観測している側の body を 33ms ごとに作り直していた。
    /// 読み手が増えるときは、ここではなく Telemetry を見ること。
    private(set) var level: Float = 0
    @Published var applied: Int = 0
    /// このアプリの音がどこへ出ているか。
    /// 仮想デバイス（名前に ET_NAME_STEM を含む）を指していたら帰還ループ。
    @Published var outputRoute: String = "—"
    /// 出力先が仮想デバイスのままなら true。鎖が自分に戻っている。
    @Published var loopback = false
    @Published var load: Double = 0
    @Published var bufferedFrames: UInt32 = 0
    @Published var blockFrames: Int = 0
    /// リサンプラが増やす遅延（入力レートのサンプル数）。
    @Published var resamplerLatency: Int = 0
    /// 鎖そのものが持つ遅延（処理レートのサンプル数）。
    ///
    /// `et_pipeline_latency`（abi.h:125）を `ETPipeline_Latency()` 越しに読む。
    /// 読んでいなかったので、Phase Select EQ のように実際に遅延を増やす
    /// エフェクトを入れても帯の数字が動かなかった。
    @Published var pipelineLatency: Int = 0
    /// 無音で休んでいるか。
    @Published var resting = false
    /// プロトコル名を替えた版へ上げてから、まだ繋がっていない（#12）。
    /// 立っている間は No audio yet の帯が再起動を案内する。出し入れは ETProtocolMigration。
    @Published private(set) var restartNeeded = ETProtocolMigration.isPending(storage: UserDefaults.standard)
    /// 音が続いたかを見る。hasPeer だけで消さない理由は ETSustainedAudio の注記。
    private var sustainedAudio = ETSustainedAudio()

    private var ticks = 0
    /// 画面が背景か（PipelineView が scenePhase == .background で教える。.inactive は前面扱い）。
    private var background = false
    /// 画面の上に何か（コントロールセンターなど）がかぶさっているか（scenePhase == .inactive）。
    private var covered = false
    /// AirPods Spatial Audio の画面を開いているか。
    private var spatialScreenOpen = false
    /// ここまでの間は、背景でも経路とレートを毎回見る。start() と、経路・engine の
    /// 通知のあとに延ばす。何を毎回見るかは ETTickPlan。
    private var watchUntil: TimeInterval = 0

    /// 中断中か（中断中は再開しない。setActive(true) が失敗するだけなので、
    /// followPeer が 3.3Hz で叩き続けることになる）と、最後に start() を試みた時刻
    /// （失敗したとき次を試すまで 1 秒空ける）。出入りの約束は AudioLifecycle.swift
    /// （AudioLifecycleTests）。
    private var lifecycle = ETAudioLifecycle()
    /// ハードウェアのレートが組んだときと食い違ったときの組み直し。
    /// 一瞬の食い違いで組み直すと音が切れ続けるので、続いたものだけを見る。
    private var rateRebuild = ETRouteRebuildRule()
    /// 出力IFの抜き差しで本数が変わったときも、レートと同じく落ち着いてから組み直す。
    private var channelRebuild = ETRouteRebuildRule()
    /// NotificationCenter の購読。singleton なので外す機会は無いが、持っておく。
    private var observers: [NSObjectProtocol] = []

    /// 落ち着いた出力先（ヘッドホンなど）。名前が変わったかを見るためだけに持つ。
    /// 画面が見るのは OutputCorrection.device（AudioIO は 3.3Hz で publish するので観測させない）。
    private(set) var outputDevice: ETOutputDevice?
    /// 出力先が変わったと決める判断。中身は ETDeviceSwitch（OutputDeviceTests）。
    private var deviceSwitch = ETDeviceSwitch(settled: nil)
    /// 待ちが明けたときに経路を読み直す 1 回きりの Task。tick が回っていなくても切り替える。
    private var deviceRecheck: Task<Void, Never>?
    private var deviceRecheckAt: TimeInterval?

    private init() {
        // 帰還ループの判定は Swift の写し（AudioSessionRules.swift）で見ている。
        // ドライバが名乗る字（ETNames.h）と食い違うと、戻っていても気づけない。
        assert(ETAudioSessionRules.nameStem == ET_NAME_STEM,
               "ETAudioSessionRules.nameStem が ETNames.h の ET_NAME_STEM と違う")
        // 拡張はいつ繋いでくるか分からないので、起動と同時に待ち受ける。
        _ = ETLinkReceiver.shared.start()
        Preferences.shared.onAudioChange = { [weak self] in self?.rebuild() }
        // 組み直さずに差し替える。押しっぱなしでも音が切れない。
        Preferences.shared.onSilenceThresholdChange = { [weak self] in
            self?.render?.gate.thresholdLinear =
                PowerGate.linearThreshold(decibels: Preferences.shared.silenceThresholdDb)
        }
        // 前回落ち着いた出力先から始める。同じ出力先での起動を切り替えと取らないため。
        // OutputCorrection.shared はここで作らない（入れ物を直に読む）。
        deviceSwitch = ETDeviceSwitch(
            settled: ETOutputCorrectionStoreCore(storage: UserDefaults.standard).currentDevice?.key)
        observeSession()
        // 無音でも回し続ける段を足した・外したら、休むまでの秒数を決め直す。
        EffeTuneDSP.shared.onPublished = { [weak self] in self?.refreshGateIdle() }

        // DSP のエンジンは音と関係なく用意しておく。
        // 音が来るまで待っていると、その間エフェクトを足しても作れず一覧に出ない。
        // 実際のレートが分かったら start() で用意し直す。
        let factor = Double(Preferences.shared.processingRate.factor)
        EffeTuneDSP.shared.prepare(sampleRate: 48000 * factor, maxChannels: 2,
                                   maxFrames: UInt32(Double(Self.capacity) * factor))
        // AirPods Spatial Audio を入れたら待たずに効かせる。プリセットの選び替えは出口の形が同じなので、
        // 段の差し替えだけで済む（OutputCorrection.changeSurround）。
        OutputCorrection.shared.onSurroundChange = { [weak self] in self?.replan() }
        // ロック画面の再生/一時停止は、曲ではなく鎖の入切に割り当てる。
        NowPlaying.start { on in EffeTuneDSP.shared.bypass = !on }
        // 測るためだけ。`-ETNowPlaying first` のときだけ、start()（setCategory）より
        // 前に now playing を名乗る。前後の入れ替わりがループバックの原因なら
        // 毎回 rsp=1 になるはず。
        NowPlaying.claimBeforeSession()
        // 音量に追従するカードのために、出力の音量を読み始める（読むだけ。VolumeFollower.swift）。
        ETVolumeFollower.shared.start()
    }

    /// 音の経路に関わる設定が変わったら組み直す。一瞬切れる。
    private func rebuild() {
        guard running else { return }
        start()     // 頭で止めてから組む
    }

    /// 空間オーディオに対応した出力か。耳に着けるものに限る（本体のスピーカーも `isSpatialAudioEnabled` は
    /// true を返すが、この出口からは鳴らない）。
    ///
    /// `isSpatialAudioEnabled` は「対応していて、入になっている」ときだけ true で、対応しているかだけを
    /// 答える API は無い。一度でも入だったか（覚えてある）と、名前で決める。
    private static func supportsSpatial(_ route: AVAudioSessionRouteDescription) -> Bool {
        guard route.outputs.count == 1, let out = route.outputs.first,
              !ETAudioSessionRules.isOwnDevice(portName: out.portName),
              [.bluetoothA2DP, .bluetoothLE, .headphones, .usbAudio].contains(out.portType) else { return false }
        return out.isSpatialAudioEnabled || ETOutputDevice.namesAirPods(out.portName)
            || device(on: route)?.key.map { OutputCorrection.shared.canSurround($0) } == true
    }

    /// その経路へ、多チャンネルのまま渡すか。
    private func canSpatialize(_ route: AVAudioSessionRouteDescription) -> Bool {
        Self.supportsSpatial(route)
            && (route.outputs.first?.isSpatialAudioEnabled == true || unlocksSpatial)
    }

    /// コントロールセンターで空間オーディオが切ってあっても、多チャンネルで出すか。
    ///
    /// あの切り替えは、アプリが多チャンネルを出している間しか選べない。切られたらすぐステレオへ戻していた
    /// ころは、入れ直す場所ごと無くなって二度と戻せなかった（2026-12-29、本人の実機）。だからといって
    /// 出し続けると、iOS が 2 本へ畳むだけなのに遅れが増える。**選ぶ画面（SurroundView）を開いている間だけ
    /// 出して、入れ直せるようにする**（本人の案）。
    ///
    /// コントロールセンターを開いている間は、いま出している形を変えない。切った直後にその場で戻せる。
    private var unlocksSpatial: Bool {
        !background && (spatialScreenOpen || covered && plan.spatial)
    }

    /// 何も選んでいなくても、画面を開けばコントロールセンターで入れられるようにするための並び。
    /// 前の 2 本にだけ音を入れるので、切ってある間はステレオのまま聞こえる。入ったらステレオの口へ戻る。
    private func unlockingLayout(_ route: AVAudioSessionRouteDescription) -> ETSurroundLayout? {
        spatialScreenOpen && route.outputs.first?.isSpatialAudioEnabled == false ? .height714 : nil
    }

    /// AirPods Spatial Audio の画面を開いた・閉じた（SurroundView）。
    func setSpatialScreen(open: Bool) {
        guard spatialScreenOpen != open else { return }
        spatialScreenOpen = open
        replan()
    }

    /// 出し方が変わるなら、待たずに組み直す。
    private func replan() {
        guard running, wantedPlan(AVAudioSession.sharedInstance()) != plan else { return }
        rebuild()
    }

    /// いまの経路と鎖なら、どう出すか。`old` はいまの形。
    ///
    /// **PC の鎖を編集している間は、いまの形のまま動かさない**（鳴っているのは PC）。
    /// AirPods Spatial Audio が入っていれば、鎖の段を切ったときに元の並びへ留めない（広げる側がすぐ引き継ぐ）。
    private func wantedPlan(_ session: AVAudioSession, from old: ETOutputPlan, running: Bool) -> ETOutputPlan {
        let route = session.currentRoute, remote = RemoteMirror.shared.isRemote
        let hardware = session.outputNumberOfChannels
        let spread: ETSurroundLayout?
        if remote {
            spread = old.spreads ? old.layout ?? (old.outputs < 6 ? .quad : .height714) : nil
        } else if hardware > 2 {
            spread = OutputCorrection.shared.surroundLayout
        } else {
            spread = canSpatialize(route) ? OutputCorrection.shared.surroundLayout ?? unlockingLayout(route) : nil
        }
        let kept = running && spread == nil ? old.chainLayout : nil
        let layout = remote ? old.chainLayout
            : ETSurround.layout(of: EffeTuneDSP.shared.chain, current: kept) {
                ETJSFXHost.shared.outputCount(instanceID: $0.externalInstanceID)
            }
        return ETOutputPlan.make(layout: layout, hardware: hardware,
                                 canSpatialize: canSpatialize(route), spread: spread)
    }

    private func wantedPlan(_ session: AVAudioSession) -> ETOutputPlan {
        wantedPlan(session, from: plan, running: running)
    }

    /// いまの出力で空間オーディオがどうなっているか。行・選ぶ画面・案内・数字が見る。
    @Published private(set) var spatialState = ETSpatialState.away
    /// 鎖が自分で 3 本目より先を使っていれば、その並び。いまの出力で鳴らせるかは見ない。
    @Published private(set) var chainSurround: ETSurroundLayout?

    /// いまの出口の様子。記録に出す。
    private var surroundLine: String {
        let session = AVAudioSession.sharedInstance()
        let out = session.currentRoute.outputs.first
        let st = spatial?.snapshot
        return "surround ch=\(plan.channels) out=\(plan.outputs) spatial=\(plan.spatial)"
            + " layout=\(plan.layout?.name ?? "-") spread=\(plan.spreads) port=\(out?.portType.rawValue ?? "-")"
            + " enabled=\(out?.isSpatialAudioEnabled == true) hw=\(session.outputNumberOfChannels)"
            + " category=\(session.category == .playback ? "playback" : "playAndRecord")"
            + String(format: " outlat=%.0f lead=%.0f delay=%.0f", session.outputLatency * 1000,
                     st?.leadMs ?? 0, heardDelay * 1000)
            + " restarts=\(st?.restarts ?? 0)(\(st?.lastRestart ?? "-")) skips=\(st?.skips ?? 0)"
            + " flushes=\(st?.flushes ?? 0) rt=\(st?.realtime ?? false) rest=\(st?.resting ?? false) err=\(st?.error ?? "")"
            + " dry=\(ETLinkReceiver.starveCount) trim=\(ETLinkReceiver.trimCount)"
    }

    /// 前の tick の heardDelay。
    private var toldDelay = 0.0

    /// 音が拡張から届いてから、耳に届くまでの秒数。動画のアプリへ伝える（ETLinkReceiver.setDelayFrames）。
    private var heardDelay: Double {
        let session = AVAudioSession.sharedInstance()
        let rate = max(sampleRate, 1)
        let before = (Double(ETLinkReceiver.targetFrames) + Double(resamplerLatency)) / rate
            + Double(pipelineLatency) / max(processingRate, 1)
        return before + (spatial?.leadSeconds ?? session.outputLatency + session.ioBufferDuration)
    }

    /// External processorの処理フォーマットが変わったときに組み直す。
    func rebuildForExternalProcessor() {
        rebuild()
    }

    // MARK: - セッション側の出来事

    /// AVAudioSession から来る通知を拾う。
    /// 購読が無かったので、経路が変わっても中断から戻っても誰も気づかなかった。
    private func observeSession() {
        let nc = NotificationCenter.default
        // 経路変更も中断もメインスレッド以外から飛ぶことがあるので queue: .main で受ける。
        // userInfo は Sendable ではないので、ブロックの中で数に落としてから渡す。
        observers.append(nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main) { [weak self] note in
                // **理由を落とさない。**
                // tick は約 6 秒おきなので、EffeTune を指している 1.5 秒の窓が
                // まるごと映らない。実際 2026-09-16 の 1 往復では tick が
                // 一度も out=EffeTune を捉えず、recv だけが 146432 で止まった。
                // 通知で撃てば窓の長さごと取れる。
                let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 99
                Task { @MainActor in self?.refreshRoute(reason: reason) }
            })

        observers.append(nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main) { [weak self] note in
                // 既定値を 0 にしない。rawValue 0 は .began なので、
                // 型の入っていない通知が来たら音を止めることになる。
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                else { return }
                let opts = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                Task { @MainActor in self?.handleInterruption(raw: raw, options: opts) }
            })

        // **engine が自分で止まったとき・ハードウェアの形式が変わったときの通知。**
        // 今までは followPeer の 3.3Hz の見張りだけが気づいていた。object を nil にしているのは、
        // mediaServicesWereReset で engine を作り直す（handleMediaServicesReset）と
        // 特定の engine に結んだ購読は新しい方へ届かなくなるため。engine はひとつしか無い。
        observers.append(nc.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.engineConfigurationChanged() }
            })

        observers.append(nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleMediaServicesReset() }
            })
    }

    /// 止まっていたら上げ直し（1 秒の間隔の規則は lifecycle.shouldStart が持つ）、
    /// レートや本数が変わっていないかを背景でもしばらく毎回見る。
    private func engineConfigurationChanged() {
        watchUntil = ProcessInfo.processInfo.systemUptime + ETTickPlan.watchSeconds
        followPeer()
    }

    /// 画面が背景に回った・戻った。背景の間は tick が重い問い合わせを減らす。
    /// 戻ったときは、止めていた値を一度に読み直す。
    func setBackground(_ bg: Bool, covered: Bool) {
        self.covered = covered
        guard background != bg else { return }
        background = bg
        if !bg { tick() }
    }

    /// 着信などで OS がセッションを落としたとき。
    ///
    /// これを見ていないと、engine は止まっているのに running は true のまま
    /// （stop() を通っていないので）、peer も TCP が生きているので true のままになり、
    /// followPeer の条件が両方とも成り立たず**永久に音が戻らない**。
    /// 受信側の timer は別系統なので recv だけが増え続ける。
    private func handleInterruption(raw: UInt, options: UInt) {
        guard let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        let event: ETAudioLifecycle.Interruption
        switch type {
        case .began:
            event = .began
            log.notice("interruption began")
        case .ended:
            let resume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
            event = .ended(shouldResume: resume)
            log.notice("interruption ended resume=\(resume)")
        @unknown default:
            event = .unknown
        }
        // 何をするかは ETAudioLifecycle.interruption（AudioLifecycleTests）。
        // shouldResume が無いときは何もしない。拡張が繋がったままなら followPeer が拾う。
        let response = lifecycle.interruption(event, running: running)
        if response.stop { stop(keepListening: true) }
        if response.markInterrupted { status = "Interrupted" }
        if response.start { start() }
    }

    /// メディアサービスが落ちて作り直されたとき。
    /// 古い AVAudioEngine も古いセッションの設定も死んでいるので、全部作り直す。
    private func handleMediaServicesReset() {
        log.notice("media services were reset")
        stop(keepListening: true)
        // 中断を解き、次の followPeer ですぐ試せるよう lastStartAttempt も 0 に戻す。
        lifecycle.mediaServicesReset()
        engine = AVAudioEngine()
        mixerOutputs = 2
        node = nil
        // ロック画面の割り当ても作り直す（wired が立っていれば有効化だけ）。
        NowPlaying.start { on in EffeTuneDSP.shared.bypass = !on }
        // 鳴らし始めるかの判断は followPeer に任せる。
        followPeer()
    }

    /// **拡張が繋がる前から鳴らしておく。**
    ///
    /// 以前は peer が立ってから start() していたが、それだと鶏と卵になる。
    /// UIBackgroundModes の audio は「実際に鳴らしている間」だけアプリを生かす。
    /// 鳴らしていないと背景で止められ、127.0.0.1:47101 が受け付けなくなる:
    ///   et.log:49001 04:29:50.925840 EffeTuneLiveExtension[587] ET connect 失敗 errno=61
    ///   et.log:51268 04:29:51.934152 受信 frames=39936 接続=false 送信=0
    /// 拡張が requiredNetworkEndpoints として名乗るのもこの 47101 なので
    /// （Sources/Extension/EffeTuneLiveExtension.swift の linkEndpoint）、
    /// ここが止まると名乗った口が実在しなくなる。
    ///
    /// **訂正。** ここには「繋がらないからシステムが 1.5 秒で諦めて Unable to Connect に
    /// なる」と書いてあったが、違う。本体が居ない区間——04:29:47.817036 の
    /// destroy_session(EffectDeck(530)) から 04:30:25.812872 の create_session まで
    /// ——でも endpoint は同じように切られている:
    ///   et.log:51269 04:29:52.648007 / et.log:56349 04:29:57.736604
    ///     FigRoutingManagerDeactivateEndpointFromPickedContexts ... a different endpoint got picked
    /// finishActivation からの差は接続=false の回で 1.520 / 1.520 / 1.519 / 1.553 / 1.522、
    /// 接続=true の回で 1.533 / 1.504 / 1.541 / 1.517 / 1.499 / 1.528 / 1.484。区別がつかない。
    /// TCP の成否は切断の条件に入っていない。AudioIO は引き金ではないので触らない。
    ///
    /// なので、繋がっていなくても無音を出し続ける。
    /// PowerGate が休むので演算はほぼ使わないし、.mixWithOthers なので
    /// 他のアプリの音を止めない。
    /// **ここに `hasPeer` を足さないこと。足すと繋がらなくなる**（issue #5 / 2026-09-21）。
    ///
    /// 「相手が居ないのに engine を立てているのは無駄だ」は読みとしては正しいが、
    /// 立てるのをやめた瞬間に上の鶏と卵へ戻る。背景で鳴っていないアプリは
    /// 中断され、中断されたアプリの 47101 は accept しない。拡張は
    /// `ET connect 失敗 errno=61` を繰り返すだけで、**前面に戻すまで音が出ない。**
    /// コントロールセンターから選ぶのがこの製品の導線なので、そこで死ぬ。
    ///
    /// 同じ理由で「長い無音のあと engine ごと止める」も入れていない。止めた側から
    /// 自分を起こす手が無く、起こせるのは tick だけで、その tick は中断されたら
    /// 回らない。詳しくは docs/battery-log.md の「直さなかったもの」。
    private func followPeer() {
        // 判断は ETAudioSessionRules.shouldStart（PeerFollowTests）:
        //   running だけを見ると取りこぼす。中断で OS が engine を止めても
        //   stop() を通らないので running は true のまま残る。食い違いを直接見る。
        //   中断中は呼ばない。start() が失敗し続けるとき（中断中の setActive など）に
        //   3.3Hz で叩かないよう、1 秒は空ける。
        guard lifecycle.shouldStart(running: running,
                                    engineRunning: spatial?.isRunning ?? engine.isRunning,
                                    now: ProcessInfo.processInfo.systemUptime) else { return }
        start()
    }

    func start() {
        // 下の stop() が running を下ろすので、鎖の並びはその前に決める（段を切っただけでは戻さない）。
        let wasRunning = running, old = plan
        // 失敗しても次まで 1 秒空けるため、入口で押しておく（followPeer が見る）。
        lifecycle.startAttempted(at: ProcessInfo.processInfo.systemUptime)
        // 組んだ直後はレートが落ち着くまで、背景でも見張る。
        watchUntil = ProcessInfo.processInfo.systemUptime + ETTickPlan.watchSeconds
        stop(keepListening: true)

        if !ETLinkReceiver.shared.listening {
            guard ETLinkReceiver.shared.start() else {
                status = "Cannot open the listening socket"
                return
            }
        }

        let prefs = Preferences.shared
        let session = AVAudioSession.sharedInstance()
        do {
            // .playAndRecord は既定で Bluetooth の出力を候補から外す。
            // .allowBluetoothA2DP を足さないとワイヤレスイヤホンへ出せない
            // （.allowBluetooth だけだと HFP のモノラルに落ちる）。
            //
            // 一度これを外していた。帰還ループの犯人だと疑ったから。
            // 真犯人は AVRoutePickerView を画面に置いていたことで、
            // このアプリが共有の出力コンテキストへ参加してしまっていた。
            // ピッカーを外して解決したので、BT も override も戻す。
            //
            // **空間オーディオへ渡すときだけ .playback にする。**.playAndRecord のままだと
            // iOS が空間化しない（2026-12-28 実機、AirPods）。.playback では
            // overrideOutputAudioPort が効かず仮想デバイスから抜けられないので、
            // ほかは .playAndRecord のまま。
            func goesSpatial() -> Bool {
                wantedPlan(session, from: old, running: wasRunning).spatial
            }
            let spatialRoute = goesSpatial()
            try setCategory(session, spatial: spatialRoute)
            try session.setPreferredSampleRate(48000)
            try session.setPreferredIOBufferDuration(prefs.latency.bufferDuration)
            try session.setActive(true)
            // 開く前に読んだ経路と違っていたら、種類だけ合わせ直す。
            if goesSpatial() != spatialRoute {
                try setCategory(session, spatial: !spatialRoute)
            }
            configureMultichannelOutput(session)
            if session.category == .playAndRecord { pinInputToBuiltInMic(session) }
            // 出力先はシステムに任せる。
            // .speaker を無条件に当てると、イヤホンを繋いでいても
            // 内蔵スピーカーから鳴る。
            // 仮想デバイスへ引きずられていないかは
            // refreshRoute() の loopback で見て、Settings に出す。
            //
            // **いま仮想デバイスを指しているときは触らない。**
            // followPeer() は engine が上がらない間 1 秒おきに start() を
            // 呼び直す（上の followPeer）。ここで無条件に .none と reset() を撃つと
            // escape.attempts が毎秒 0 に戻り、打ち止め（maxAttempts = 3）が
            // 一度も効かない。しかも経路の再計算は setCategory / setActive の側で
            // 起きるので、いちばん効かせたい瞬間に「システムの選択に従う」と
            // 宣言していることになる。
            let onVirtualNow = session.currentRoute.outputs.contains {
                ETAudioSessionRules.isOwnDevice(portName: $0.portName)
            }
            if !onVirtualNow, session.category == .playAndRecord {
                try session.overrideOutputAudioPort(.none)
                escape.reset()
                reportedGaveUp = false
            }


            // このアプリの音がどこへ出ているか。
            // 仮想デバイス自身を指していたら帰還ループ。
            let outs = session.currentRoute.outputs
                .map { "\($0.portType.rawValue):\($0.portName)" }
                .joined(separator: ",")
            // **経路が決まった直後の rsp を残す。**
            // routeSharingPolicy はこちらが一度も設定していないので、
            // 1 (LongFormAudio) が出たら系が SystemMusic へ移したということ。
            // np は NowPlaying.mode（-ETNowPlaying on / off / first。既定は off）。
            let line = "session out=\(outs) rsp=\(session.routeSharingPolicy.rawValue) np=\(NowPlaying.mode.rawValue)"
            log.notice("\(line, privacy: .public)")
            ETLogTap.record(line)
            if ETConsoleLog.on { print(line) }
            refreshRoute()
        } catch {
            let ns = error as NSError
            status = "Audio session failed: \(ns.domain) \(ns.code)"
            log.error("session NG \(ns.domain, privacy: .public) \(ns.code)")
            return
        }

        let want = wantedPlan(session, from: old, running: wasRunning)
        // .playback になっていなければ iOS は空間化しない。2ch で出す。
        let plan = session.category == .playback ? want
            : ETOutputPlan.make(layout: want.chainLayout, hardware: session.outputNumberOfChannels,
                                canSpatialize: false)
        // 空間オーディオの出口はレートの変換も iOS が受け持つので、リンクの 48kHz のまま渡す。
        let useSpatial = plan.spatial
        let sr = useSpatial ? ETAudioSessionRules.linkSampleRate
                            : ETAudioSessionRules.effectiveSampleRate(session.sampleRate)
        // リンクは 48kHz 固定（LocalLink.h、EffeTuneDriver.m の kSampleRate）。
        // setPreferredSampleRate は要求でしかなく、.mixWithOthers なので
        // 先に鳴らしているアプリがハードウェアのレートを握っていれば通らない。
        // 通らないまま進むと 48kHz のフレームを別のレートで出すことになり、
        // 音程と速さがずれて、受信の輪も溜まるか枯れるかする。
        // 止めると打つ手が無くなるので鳴らすが、黙って進めない
        // （status と log と Settings の Device に出る）。
        let rateOK = ETAudioSessionRules.matchesLinkRate(sr)
        if !rateOK {
            log.notice("device rate \(sr) != 48000, link is fixed at 48k")
        }
        let factor = Int(prefs.processingRate.factor)
        let channels = plan.channels
        let state = RenderState(capacity: Self.capacity, sampleRate: sr, factor: factor, plan: plan)
        state.gate.idleSeconds = prefs.powerMode.idleSeconds
        state.gate.thresholdLinear = PowerGate.linearThreshold(decibels: prefs.silenceThresholdDb)
        render = state
        self.plan = plan

        // 段を作る前に渡す。鎖の段は鎖の本数で、AirPods Spatial Audio と出力補正は出口の本数で組む。
        EffeTuneDSP.shared.plan = plan
        OutputCorrection.shared.willStart(spreads: plan.spreads)
        EffeTuneDSP.shared.prepare(sampleRate: sr * Double(factor), maxChannels: UInt32(channels),
                                   maxFrames: UInt32(Self.capacity * factor))
        // External processors run at the same processing rate as the native
        // pipeline. Adapters reject unsupported rates instead of inserting an
        // implicit SRC.
        ETPipeline_SetExternalSampleRate(sr * Double(factor))
        ETAUHost.shared.resume(sampleRate: sr * Double(factor),
                               outputChannels: channels,
                               maxFrames: Self.capacity * factor)
        ETJSFXHost.shared.resume(sampleRate: sr * Double(factor),
                                 outputChannels: channels,
                                 maxFrames: Self.capacity * factor)
        // 外部処理の尾（リバーブの残響など）が長ければ、休むのをそれまで待つ。
        refreshGateIdle()

        ETLinkReceiver.setTargetFloor(useSpatial ? ETSpatialOutput.inputTarget : 0)
        if useSpatial, let layout = plan.layout {
            guard let out = ETSpatialOutput(sampleRate: sr, layout: layout, render: { frames, list in
                _ = Self.renderBlock(state, frameCount: frames, ablPtr: list)
                return state.quiet
            }) else {
                status = "Audio engine failed: surround output"
                return
            }
            out.start()
            spatial = out
        } else {
            guard let fmt = ETAudioFormat.planar(sampleRate: sr, channels: plan.outputs) else {
                status = "Audio engine failed: \(plan.outputs) channels"
                return
            }
            let src = AVAudioSourceNode { _, _, frameCount, ablPtr -> OSStatus in
                Self.renderBlock(state, frameCount: frameCount, ablPtr: ablPtr)
            }

            // AU/JSFX external processors run as nodes inside EffeTune's
            // descriptor. Keeping the AVAudioEngine graph as Source -> Mixer is
            // essential: inserting the selected AU here would make it a fixed
            // post-insert and would also process it a second time when its
            // External node appears in the chain.
            engine.attach(src)
            engine.connect(src, to: engine.mainMixerNode, format: fmt)
            // **3 本以上は mixer から先も明示してつなぐ。**任せると mixer の出口は 2 本のままで、
            // 3 本目から先が消える（番号順の並びだと全部が無音になる）。Mac の AVAudioEngine で
            // 8 本に別々の音を通して確かめた（2026-12-29）。2 本へ戻すときも、広げたままにしない。
            if plan.outputs > 2 || mixerOutputs > 2 {
                engine.connect(engine.mainMixerNode, to: engine.outputNode, format: fmt)
                mixerOutputs = plan.outputs
            }
            node = src

            do {
                try engine.start()
            } catch {
                let ns = error as NSError
                status = "Audio engine failed: \(ns.domain) \(ns.code)"
                return
            }
        }

        running = true
        lifecycle.started()
        sampleRate = sr
        processingRate = sr * Double(factor)
        surroundMs = useSpatial ? ETSpatialOutput.addedMs : 0
        resamplerLatency = Int(ETResampler_LatencySamples(state.resampler))
        status = ETAudioSessionRules.runningStatus(sampleRate: sr)
        refreshRoute()
        updateNowPlaying()
        log.notice("start sr=\(sr) x\(factor) ch=\(channels) out=\(plan.outputs) spatial=\(plan.spatial) route=\(self.route, privacy: .public)")
    }

    private func setCategory(_ session: AVAudioSession, spatial: Bool) throws {
        if spatial {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        } else {
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .mixWithOthers, .allowBluetoothA2DP])
        }
    }

    /// 音のスレッドの 1 回ぶん。AVAudioSourceNode と ETSpatialOutput の両方がこれを呼ぶ。
    /// 同時に 2 つから呼ばない（start() がどちらか片方だけを立てる）。
    nonisolated private static func renderBlock(_ state: RenderState, frameCount: UInt32,
                                                ablPtr: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let began = state.now()
        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        let n = min(Int(frameCount), state.capacity)
        let f = state.factor
        let channels = state.channels

        // 1. リンクから受ける（インターリーブ・48kHz）
        //    撮影のときはリンクの代わりに作り物を流す。シミュレータには
        //    拡張が無く、そのままだと止まった画面しか撮れないため。
        if let mock = state.mock {
            mock.fill(state.interleaved, frames: n)
        } else {
            _ = ETLinkReceiver.shared.readInterleaved(state.interleaved, frames: UInt32(n))
        }

        // 2. 無音が続いていたら鎖を通さない。
        //    無音に何を掛けても無音なので、聞こえ方は変わらない。
        //    セッションは手放さない。手放すと出力先が戻ってしまう。
        //
        //    **ピークはインターリーブから直に取る。**前はプレーナへ写して
        //    トーンを足したあとに走査していたが、それだと休んでいる間も
        //    0 埋めとデインターリーブを先に払うことになる。入力は常に L/R の
        //    2ch なので、s の 2n サンプルから同じ値が出る。
        let s = state.interleaved
        let inPeak = ETAudioBufferOps.peak(s, count: n * 2)
        // ゲートは毎回通す。silentFor を溜めているのがこれ。
        //
        // **トーンはゲートと論理和にする。**前はプレーナに足したあとで走査して
        // いたのでトーンがゲートを起こしていた。同じ形を保たないと、図を触って
        // いるあいだ awake が偽のまま鎖を飛ばすので、**トーンが素のまま出る**。
        // あれは鎖を通った音で EQ の効きを聴く道具なので、それでは意味が消える。
        let gated = state.gate.update(peak: inPeak, seconds: Double(n) / state.sampleRate)
        let awake = gated || ETPreviewTone_Active(state.sampleRate) != 0
        state.resting = !awake

        // 3. 鎖の差し替えは休んでいても通す。
        //
        //    configure を呼ぶのは ETPipeline_Process の中だけで、その Process は
        //    下の `if awake` の内側にある。無音で PowerGate が休むと Process ごと
        //    飛ぶので、**無音の間に足したエフェクトが永久に反映されない。**
        //    足しても効かない／リセットしてもメーターが動かない、の本体がこれ。
        //    反映は処理と別の仕事なので、ゲートの外で呼ぶ。
        //    溜まっていなければ atomic を 1 回読むだけで戻る。
        ETPipeline_ApplyPending()

        // 4. 休んでいて、入力が**厳密に**無音なら、ここで抜ける。
        //
        //    休んでいる間も、下の 0 埋め・デインターリーブ・トーン・出力への
        //    1 サンプルずつの書き込みは全部走っていた。出力は全部ゼロなのに、
        //    ゼロを 1 サンプルずつ計算して書いていたことになる。
        //
        //    **閾値以下でも 0 でなければ抜けない。**無音の閾値は
        //    Preferences.swift の silenceRange で -20dB まで上げられる。
        //    そこまで上げた人にとって -20dB 以下の弱音は今は素通しで聴こえて
        //    いるので、ピークで抜けるとその弱音が丸ごと消える。
        //    相手が居ないときは readInterleaved が全域を 0 で埋めるので
        //    （LocalLink.m の readInterleaved）、待機中はここに必ず入る。
        state.quiet = PowerGate.canSkipBlock(awake: awake, inputPeak: inPeak)
        if state.quiet {
            for buffer in abl {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            state.meter = 0
            state.applied = 0
            state.pipeStatus = 0
            state.ringFed = 0   // 輪に穴が空く（下の手順 6 の近道は温め直してから）
            state.elapsed += Double(n) / state.sampleRate
            // Mini Meters には無音を渡す。渡さないと図が最後の音のまま止まる。
            ETMeterTap_Write(Int32(ET_METER_TAP_INPUT), nil, UInt32(channels), UInt32(n))
            ETMeterTap_Write(Int32(ET_METER_TAP_OUTPUT), nil, UInt32(channels), UInt32(n))
            ETOutputLevels.shared.write(nil, channels: state.outputs, frames: n, at: began)
            return noErr
        }

        // 5. プレーナへ並べ替える。
        //    EffeTune のカーネルは offset = channel * frame_count で読む。
        let p = state.planar
        ETAudioBufferOps.spreadStereo(s, frames: n, into: p, channels: channels)

        ETPreviewTone_Render(p, UInt32(n), UInt32(channels), state.sampleRate)
        // Mini Meters（PiP）の鎖の入口。写さない設定なら比べて戻るだけ。
        ETMeterTap_Write(Int32(ET_METER_TAP_INPUT), p, UInt32(channels), UInt32(n))

        // 6. 本線のバスへ書いて、鎖を通して、読み戻す。
        //    バスの置き場は engine が持っているので、そこへ直接書く。
        if awake, let main = ETPipeline_MainBus() {
            if f > 1, let rs = state.resampler {
                // **素通しのときは 96/192kHz への往復を飛ばす。**
                //
                // 素通しの engine は何も計算せずに戻る（バスにも触らない）ので、
                // 往復は「乾いた音を 55 サンプル遅らせて高域を少し削る」だけの仕事に
                // なっていた。56 タップ × factor を毎サンプル・毎チャンネル回して、である。
                // 同じ遅れを輪で作れば聞こえ方は変わらない（変わるのは 22kHz より上と
                // ±0.004dB の通過域だけ）。遅らせる量を往復と揃えているのは、
                // 2 倍・4 倍で入切したときに音が時間方向へ飛ばないようにするため。
                //
                // **ETPipeline_Process は素通しでも呼ぶ。**中は早期 return で何も回らないので
                // 省いても得るものが無い。一方で次の 2 つがこの呼びに乗っている:
                //  - ProcessCount を 2 進めて待つ栓（AssetUpload の holdOffAudioThread、
                //    EffeTuneDSP.retire、ETJSFXHost.retire）。呼ばないと 50ms / 0.5s の
                //    締切まで待たされる。
                //  - 素通しに入った最初の 1 回で、遅延補償の履歴を捨てる（engine 側）。
                //    捨てないと、遅延のある鎖（Phase Select EQ・IR・外部）を戻したときに
                //    素通し前の音が出てくる。
                let bypassed = ETPipeline_IsBypassed() != 0
                if bypassed && state.ringFed >= state.ringLength {
                    if !state.resamplerCold {
                        // 入った最初の 1 回だけ。素通しに入る瞬間に入切が競ると、下の
                        // Process が（自分で読み直した gBypass で）鎖を回すことがある。
                        // そのときバスが古いままだと古い音を食わせるので 0 にしておく。
                        main.update(repeating: 0, count: n * f * channels)
                        state.resamplerCold = true
                    }
                    state.ringPos = ETAudioBufferOps.delayThrough(
                        p, frames: n, channels: channels, ring: state.ring,
                        length: state.ringLength, position: state.ringPos,
                        delay: state.ringDelay)
                    state.ringFed = min(state.ringFed + n, state.ringLength)
                    state.pipeStatus = ETPipeline_Process(UInt32(channels), UInt32(n * f), state.elapsed)
                } else {
                    if state.resamplerCold {
                        // **素通しをやめる前に、リサンプラの履歴を「ずっと通していた」ときと
                        // 同じにする。**飛ばしている間は履歴が古いままで、そのまま戻すと
                        // 最初のブロックに立ち上がりのノイズが乗る。輪には直近の乾いた音が
                        // 2K-1 サンプル以上あり、それを Up → Down に通せば両方の履歴が
                        // 今までの往復と同じ値になる。出力は捨てる。
                        ETAudioBufferOps.unrollRing(state.ring, length: state.ringLength,
                                                    channels: channels, position: state.ringPos,
                                                    into: state.primeScratch)
                        ETResampler_Up(rs, state.primeScratch, state.hi, UInt32(state.ringLength))
                        ETResampler_Down(rs, state.hi, state.primeScratch, UInt32(state.ringLength))
                        state.resamplerCold = false
                    }
                    if bypassed {
                        // 往復を通しながら輪を温める。入る前の 1 輪ぶんはここで貯める。
                        state.ringPos = ETAudioBufferOps.feedRing(
                            p, frames: n, channels: channels, ring: state.ring,
                            length: state.ringLength, position: state.ringPos)
                        state.ringFed = min(state.ringFed + n, state.ringLength)
                    } else {
                        state.ringFed = 0
                    }
                    ETResampler_Up(rs, p, main, UInt32(n))
                    state.pipeStatus = ETPipeline_Process(UInt32(channels), UInt32(n * f), state.elapsed)
                    ETResampler_Down(rs, main, p, UInt32(n))
                }
            } else {
                main.update(from: p, count: n * channels)
                state.pipeStatus = ETPipeline_Process(UInt32(channels), UInt32(n), state.elapsed)
                p.update(from: main, count: n * channels)
            }
            // ETPipeline_Process が返すのは et_status で、ET_OK は 0（ETPipeline.h）。
            // これを件数として読むと「効いている数」が成功時にちょうど 0 になる。
            // 通ったノード数は ETPipeline_ActiveNodes()。atomic の読みだけなので
            // 音のスレッドから呼んでよい。
            state.applied = state.pipeStatus == 0 ? ETPipeline_ActiveNodes() : 0
        } else {
            state.pipeStatus = 0
            state.applied = 0
            state.ringFed = 0   // 輪に穴が空くので、素通しの近道は温め直してから
        }
        state.elapsed += Double(n) / state.sampleRate

        // Mini Meters（PiP）の鎖の出口。
        ETMeterTap_Write(Int32(ET_METER_TAP_OUTPUT), p, UInt32(channels), UInt32(n))
        // AirPods Spatial Audio の画面の棒。出ていなければ比べて戻るだけ。
        ETOutputLevels.shared.write(p, channels: min(state.outputs, channels), frames: n, at: began)

        // 7. 出力へ書く。インターリーブの口・本数の過不足・容量を超えたフレームは
        //    ETAudioBufferOps.writeOutput が受け持つ（AudioBufferOpsTests）。
        state.meter = ETAudioBufferOps.writeOutput(
            planar: p, frames: n, channels: state.outputs,
            frameCount: Int(frameCount), bufferCount: abl.count) { k in
                (abl[k].mData?.assumingMemoryBound(to: Float.self), Int(abl[k].mNumberChannels))
            }

        let spent = state.now() - began
        let budget = Double(n) / state.sampleRate
        state.load = ETAudioBufferOps.smoothedLoad(state.load, spent: spent, budget: budget)
        return noErr
    }

    func stop(keepListening: Bool = false) {
        ETPreviewTone_SetFrequency(0)
        escape.reset()
        reportedGaveUp = false
        // 鎖を畳む前に止める。戻ったあとは render が呼ばれない。
        spatial?.stop()
        spatial = nil
        node.map { engine.detach($0) }
        node = nil
        engine.stop()
        ETAUHost.shared.suspend()
        ETJSFXHost.shared.suspend()
        try? AVAudioSession.sharedInstance().setActive(false)
        if !keepListening { ETLinkReceiver.shared.stop() }
        EffeTuneDSP.shared.reset()
        render = nil
        surroundMs = 0
        level = 0
        // start() は毎回ここを通るので、同じ値を書かない（publish が増えるだけ）。
        if running { running = false }
        if status != "Stopped" { status = "Stopped" }
        NowPlaying.stop()
        // 覚えている値も捨てる。捨てないと stop→start で同じ組になったとき
        // updateNowPlaying() が「変わっていない」と見て、いま外したばかりの
        // ロック画面の割り当てを付け直さない（設定変更やレート組み直しで毎回起きる）。
        nowPlayingThrottle.forget()
    }

    /// 休むまでの秒数を決め直す。外部処理の尾と、無音でも回し続ける段（Adaptive Prediction）で変わる。
    /// 組み直しのときと、鎖を出し直したとき（EffeTuneDSP.publish）に呼ぶ。
    func refreshGateIdle() {
        guard let render else { return }
        render.gate.idleSeconds = PowerGate.idleSeconds(
            mode: Preferences.shared.powerMode, externalTail: ETPipeline_ExternalTailTime(),
            mustProcess: ETChainEditing.chainMustProcess(EffeTuneDSP.shared.nodes)
                || EffeTuneDSP.shared.sfzPreviewing)
    }

    /// PC の鎖を編集しているあいだ、手元の測定を止めている（pollTelemetry）。
    private var telemetryHeldForRemote = false

    /// 描画用の値だけを速く取る。図が滑らかに動くのはこちらの速さで決まる。
    /// DSP は 30Hz で吐いているので、それに合わせる。
    /// 重い問い合わせ（ルートやセッション）はここでやらない。
    ///
    /// ここから @Published を書かないこと。30Hz の publish は観測している側の
    /// body を 33ms ごとに作り直し、開いた Menu が提示を終えられなくなる。
    /// 図は Telemetry を直接読んでいるので、ここは poll だけでよい。
    func pollTelemetry() {
        // **PC の鎖を編集しているあいだは手元の測定を汲まない。**鳴っているのは PC で、手元の測定は
        // 編集している鎖の音ではない（上流の remote の画面も測定の線・メーター・読みを外す）。
        // 入ったときに溜めた枠を捨て、DSP にも書かせない。図とメーターは「枠が無い」形になる。
        if RemoteMirror.shared.isRemote {
            if !telemetryHeldForRemote {
                telemetryHeldForRemote = true
                EffeTuneDSP.shared.setTelemetryRate(0)
                Telemetry.shared.clear()
            }
            return
        }
        if telemetryHeldForRemote {
            telemetryHeldForRemote = false
            EffeTuneDSP.shared.setTelemetryRate(EffeTuneDSP.telemetryHz)
        }
        Telemetry.shared.poll(engine: EffeTuneDSP.shared.engine,
                              displayDelay: displayDelay)
    }

    /// 図を音に合わせるときに遅らせる秒数。**tick（0.3 秒ごと）で決めておく。**
    /// AVAudioSession への問い合わせはプロセスをまたぐ。図を描くたびに聞いていて、
    /// 画面を開いている間 1 秒に 60 回ほど audiomxd を起こしていた（2026-12-28 の実機のログ）。
    private var visualDelay: TimeInterval = 0
    /// 図とメーターを遅らせる秒数。音に合わせない設定なら 0。
    var displayDelay: TimeInterval { Preferences.shared.syncVisualsToAudio ? visualDelay : 0 }

    /// 状態の見直し。重いものはこちら。
    ///
    /// 代入はすべて「変わったときだけ」。@Published は同じ値でも publish するので、
    /// 無条件に書くと 3.3Hz の再描画がそのまま出ていた。
    ///
    /// **背景では間引くが、再接続に要るものは毎回通す。**followPeer・applied・
    /// hasPeer・ロック画面・音が続いたかの判定は、背景でも 0.3 秒ごと。
    /// 間引くのは AVAudioSession への問い合わせと、背景では誰も見ない画面用の値だけ
    /// （ETTickPlan）。followPeer を遅くしたり、engine を止めたりはしない
    /// （followPeer の注記と docs/battery-log.md の「直さなかったもの」）。
    func tick() {
        ticks += 1
        let uptime = ProcessInfo.processInfo.systemUptime
        followPeer()
        // 値を渡したあとにだけ動く遅れ（SFZ の Detection・Timing）。背景でも見る。
        EffeTuneDSP.shared.watchLatency(
            now: uptime,
            rendering: ETLatencyWatch.isRendering(running: running, resting: render?.resting ?? false))

        let plan = ETTickPlan.make(
            background: background, tick: ticks, now: uptime, watchUntil: watchUntil,
            rebuildPending: rateRebuild.mismatchTicks > 0 || channelRebuild.mismatchTicks > 0,
            onVirtual: running && loopback)

        // 診断の行より先に読む。背景では間引くので、先に読まないと out= が古い。
        if plan.route { refreshRoute() }

        // AirPods Spatial Audio の段は、使う人が置いたエフェクトの数に入れない。
        let nowApplied = max(0, Int(render?.applied ?? 0) - EffeTuneDSP.shared.spreadCount)
        if applied != nowApplied { applied = nowApplied }

        if plan.diagnostic {
            // configure の結果（LastStatus）と process の戻り値（proc）は別物。
            // applied が 0 のとき、どちらで止まっているかをここで分ける。
            // rsp は routeSharingPolicy の生値。**こちらは Default(0) しか設定していない。**
            // 1 (LongFormAudio) になっていたら、MediaExperience の
            // _CMSUtility_UpdateRoutingContextForSession が now playing 能力を見て
            // SystemMusic コンテキストへ移し、setByClient:0 で書き換えたということ。
            // SystemMusic は non-groupable な経路が選ばれると SystemAudio へ追従するので、
            // どちらに居ても仮想デバイスを指す。ループバックに入る条件の判別に使う。
            //
            // recv と load は publish した値でなく、いま読む。背景では publish を止めるので、
            // 公開値を写すと夜通し同じ数字が並び、battery-log.md の「recv の増分で
            // tick が回っていたか見る」が成り立たなくなる。bg= は背景だったか。
            let session = AVAudioSession.sharedInstance()
            let ports = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: "+")
            let external = (0..<ET_EXTERNAL_MAX_PROCESSORS).map {
                "\($0):\(ETPipeline_ExternalProcessCount(UInt32($0)))/\(ETPipeline_ExternalLastStatus(UInt32($0)))"
            }.joined(separator: ",")
            let liveLoad = ((render?.load ?? 0) * 1000).rounded() / 1000
            let line = "tick out=\(route) rsp=\(session.routeSharingPolicy.rawValue) np=\(NowPlaying.mode.rawValue) ports=\(ports) ovr=\(overriding) applied=\(applied) active=\(ETPipeline_ActiveNodes()) chain=\(EffeTuneDSP.shared.chain.count) oc=\(EffeTuneDSP.shared.correction.count) peer=\(hasPeer) recv=\(ETLinkReceiver.shared.receivedFrames) load=\(liveLoad) cfgStatus=\(ETPipeline_LastStatus()) proc=\(render?.pipeStatus ?? 0) ext=\(external) lat=\(ETPipeline_Latency()) rlat=\(resamplerLatency) bg=\(background ? 1 : 0)"
            log.notice("\(line, privacy: .public)")
            // **無線だとログが取れない。**
            // log stream --device はこの Xcode で無くなり、devicectl にも
            // ログの口が無い。USB を挿さないと idevicesyslog が使えず、
            // ルートの取り回しを測れなかった。標準出力へ出しておけば
            // devicectl device process launch --console で無線でも読める。
            ETLogTap.record(line)
            if ETConsoleLog.on { print(line) }
            let surround = surroundLine
            log.notice("\(surround, privacy: .public)")
            ETLogTap.record(surround)
            if ETConsoleLog.on { print(surround) }
        }

        // 撮影のときは繋がっている扱いにする。そうしないと
        // 「No audio yet」の帯が出たままで、鳴っている画面が撮れない。
        let nowPeer = ETLinkReceiver.shared.hasPeer || ETMockSource.enabled
        if hasPeer != nowPeer {
            // **繋ぎ目そのものを撃つ。**
            // tick は 20 ブロックに 1 回（約 6 秒）なので、1.5 秒しか続かない
            // 接続はまるごと飛ぶ。2026-09-16 の 1 往復では tick が一度も
            // peer=true を捉えず、recv の増分（73728 と 72704 フレーム
            // ＝ 1.536 秒と 1.515 秒）だけが 2 回の接続の痕跡だった。
            // 立ち上がりと立ち下がりを時刻つきで出せば、窓の長さが直に読める。
            let line = String(format: "peer %@ t=%.3f recv=%llu",
                              nowPeer ? "up" : "down", uptime,
                              ETLinkReceiver.shared.receivedFrames)
            log.notice("\(line, privacy: .public)")
            ETLogTap.record(line)
            if ETConsoleLog.on { print(line) }
            hasPeer = nowPeer
        }

        // 背景でも毎回通す。ロック画面の中身と、プロトコル移行の帯を消す判定が使う。
        let nowReceived = ETLinkReceiver.shared.receivedFrames
        updateNowPlaying()

        // 撮影用の音（ETMockSource）では消さない。見るのは拡張から来た音だけ。
        if restartNeeded,
           sustainedAudio.observe(peer: ETLinkReceiver.shared.hasPeer, received: nowReceived,
                                  now: uptime) {
            log.notice("protocol migration: audio sustained, clearing restart notice")
            ETProtocolMigration.clear(storage: UserDefaults.standard)
            restartNeeded = false
        }

        // ここから先の publish は画面のためだけ。背景では誰も見ないので飛ばす。
        // 前面へ戻ったとき setBackground が tick を 1 回撃って、まとめて読み直す。
        // -ETFreezeLive では、数字が落ち着いたところで publish をやめる（帯と Settings の木を静かにする）。
        // 上の followPeer・hasPeer・applied は変わったときだけ publish なので、そのまま通す。
        let frozenDisplay = ETScreenshotSeed.freezeLive && ticks > ETScreenshotSeed.freezeWarmupTicks
        if plan.display && !frozenDisplay {
            // level は publish しないので、そのまま書いてよい。
            level = render?.meter ?? 0

            // 負荷は平滑化された実数で毎回わずかに動く。0.1% まで丸めて、
            // 落ち着いているときは publish が止まるようにする（表示は整数 %）。
            let nowLoad = ((render?.load ?? 0) * 1000).rounded() / 1000
            if load != nowLoad { load = nowLoad }

            let nowLatency = Int(ETPipeline_Latency())
            if pipelineLatency != nowLatency { pipelineLatency = nowLatency }

            let nowResting = render?.resting ?? false
            if resting != nowResting { resting = nowResting }

            let nowListening = ETLinkReceiver.shared.listening
            if listening != nowListening { listening = nowListening }

            if received != nowReceived { received = nowReceived }

            let nowBuffered = ETLinkReceiver.shared.bufferedFrames
            if bufferedFrames != nowBuffered { bufferedFrames = nowBuffered }

            let session = AVAudioSession.sharedInstance()
            // 空間オーディオの出口は、iOS の刻みではなく自分の刻みで鎖を回す。
            let nowBlock = spatial != nil ? ETSpatialOutput.chunk
                : ETAudioSessionRules.blockFrames(ioBufferDuration: session.ioBufferDuration,
                                                  sampleRate: session.sampleRate)
            if blockFrames != nowBlock { blockFrames = nowBlock }

            visualDelay = ETAudioSessionRules.displayDelay(
                sync: true, outputLatency: spatial?.leadSeconds ?? session.outputLatency,
                ioBufferDuration: spatial == nil ? session.ioBufferDuration : 0,
                resamplerLatency: resamplerLatency, sampleRate: session.sampleRate)
        }

        guard plan.rebuild else { return }

        // 動画のアプリが絵を合わせられるよう、耳に届くまでの遅れを拡張へ伝える（変わったときだけ送る）。
        // 経路と鎖が落ち着いていれば動かないので、背景では経路の見直しと同じ間隔でよい。
        // 効果の入切で動くことがあるので、2 回続けて同じ（5ms 以内）になってから伝える。
        if running {
            let delay = min(2, max(0, heardDelay))
            if abs(delay - toldDelay) < 0.005 { ETLinkReceiver.setDelayFrames(UInt32(delay * 48000)) }
            toldDelay = delay
        }

        // イヤホンを挿すとハードウェアのレートごと変わる。組んだときのレートと
        // 食い違ったまま流すと出力の速さがずれるので、組み直す。
        // sampleRate は「いま組んであるレート」なので、ここでは書き換えない。
        //
        // 1 回の食い違いでは組み直さない。engine.start() のあとにレートが落ち着く
        // ことがあり、そこで即座に組み直すと stop→start を毎秒繰り返して音が切れ続ける。
        // 3 目盛り（約 0.9 秒）続き、start() から 1 秒経ったものだけを本物として扱う
        // （ETRouteRebuildRule / RouteRebuildRuleTests）。
        // 背景で見ない目盛りでは observe を呼ばない（数えが止まるだけで、
        // 食い違いを数えている間は ETTickPlan が毎回見る）。
        let session = AVAudioSession.sharedInstance()
        let built = render?.sampleRate
        let rateOff = ETRouteRebuildRule.rateMismatch(running: running, built: built,
                                                      hardware: spatial != nil ? (built ?? 0) : session.sampleRate)
        if rateRebuild.observe(mismatch: rateOff, now: uptime,
                               lastStart: lifecycle.lastStartAttempt) {
            log.notice("hardware rate \(session.sampleRate) != built \(built ?? 0), rebuilding")
            rebuild()
            return
        }

        let own = self.plan.chainLayout ?? ETSurround.layout(of: EffeTuneDSP.shared.chain, current: nil) {
            ETJSFXHost.shared.outputCount(instanceID: $0.externalInstanceID)
        }
        if chainSurround != own { chainSurround = own }

        let want = wantedPlan(session)
        // 鎖が 3 本目より先を使い始めた（使わなくなった）ときは待たない。足した効果が
        // すぐ聞こえないと、効いていないように見える。
        if running, want.layout != self.plan.layout || want.spreads != self.plan.spreads, uptime - lifecycle.lastStartAttempt >= 1 {
            log.notice("chain layout \(want.layout?.name ?? "stereo", privacy: .public), rebuilding")
            rebuild()
            return
        }
        // 出力の本数と、空間オーディオの入切。落ち着いてから組み直す。
        if channelRebuild.observe(mismatch: running && want != self.plan, now: uptime,
                                  lastStart: lifecycle.lastStartAttempt) {
            log.notice("output plan ch=\(want.channels) out=\(want.outputs) spatial=\(want.spatial), rebuilding")
            rebuild()
        }
    }

    private var nowPlayingThrottle = ETNowPlayingThrottle()

    /// 変わったときだけ出す。毎回書き換えるとロック画面がちらつく
    /// （ETNowPlayingThrottle / NowPlayingModeTests）。
    private func updateNowPlaying() {
        let now = ETNowPlayingState(running: running, bypass: EffeTuneDSP.shared.bypass,
                                    applied: applied)
        guard nowPlayingThrottle.shouldPublish(now) else { return }
        NowPlaying.update(running: now.running, active: now.active, count: now.count)
    }

    /// 自分の音が仮想デバイスへ戻らないようにする。
    ///
    /// MediaDevice で仮想デバイス（いまの名前は ET_ROUTE_NAME の EffectDeck）を選ぶと、
    /// それは**システム全体の出力先**になる。
    /// このアプリも例外ではなく、何もしなければ出力先は仮想デバイスになる。
    /// 実機のログで確かめた（当時の名前は EffeTune）: `start sr=48000 x2 route=EffeTune`。
    /// そうなると
    ///   出力 → ドライバ → TCP → 自分の入力 → 出力 …
    /// の環を float32 のまま回る。整数への丸めもクリップも起きないので、
    /// レベルだけが上がり続けてスピーカーには何も届かない。
    ///
    /// 普通のアプリに「自分だけの出力先」を選ぶ手段は無いが、
    /// overrideOutputAudioPort(.speaker) だけはこのセッションに限って効く。
    /// 他のアプリの出力先（仮想デバイス）は変えない。
    ///
    /// 代償として、イヤホンを繋いでいても本体のスピーカーから鳴る。
    /// 無音で暴走するよりはよいと判断している。
    /// 仮想デバイスを指していないときは何もしないので、
    /// イヤホンが選ばれている場合はそのまま鳴る。
    /// 引き剥がしの判断。**中身は ETRouteEscape が持つ。**
    /// AVAudioSession に触らない形にしてあるので、こちらの穴は
    /// Tests/Unit/RouteEscapeTests.swift が実機なしで見張る。
    private var escape = ETRouteEscape()

    /// 打ち止めをログに出したか。3.3Hz で同じ行を吐かないため。
    private var reportedGaveUp = false

    /// tick のログに出す用。
    private var overriding: Bool { escape.overriding }

    /// **入力を内蔵マイクに固定する。**
    ///
    /// このアプリは入力を一切使わない（inputNode も installTap も無い。音は
    /// 拡張から TCP で来る）。それでも `.playAndRecord` なのでセッションは
    /// 入力を持っていて、その入力が Bluetooth のマイクに向くと**リンクごと
    /// HFP に落ちる**。HFP は通話用なので、出力まで 16k か 32k のモノラルに
    /// 引きずられる。実機で 16000 と 32000 の両方を観測した（2026-09-18）。
    ///
    /// `.allowBluetoothA2DP` は**出力にしか効かない**ので、これだけでは防げない。
    /// 入力を本体のマイクに固定すれば、Bluetooth は出力の A2DP だけに使われる。
    ///
    /// **`.playback` にして入力ごと無くす手は取れない。**
    /// `overrideOutputAudioPort` が `.playAndRecord` 専用で、あれは帰還ループから
    /// 抜ける唯一の手だから（escapeVirtualDevice の頭）。
    ///
    /// 失敗しても投げない。固定できなくても鳴りはする。
    ///
    /// - Parameter route: 判定に使う**実経路**。渡すと、入力が既に内蔵マイクなら
    ///   何もしない。nil（start() から呼ぶとき）は必ず撃つ。
    ///
    ///   **`preferredInput` で判定してはいけない。**あれは「こちらが出した希望」で、
    ///   希望は内蔵マイクのまま実入力が Bluetooth へ移る形が起こり得る。
    ///   まさにそれが起きたから下の撃ち直し（refreshRoute）が足されているので、
    ///   希望を見て早期 return すると、撃ち直しが要る回だけ撃たなくなる。
    private func pinInputToBuiltInMic(_ session: AVAudioSession,
                                      route: AVAudioSessionRouteDescription? = nil) {
        if let route, route.inputs.contains(where: { $0.portType == .builtInMic }) { return }
        guard let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic })
        else { return }
        do {
            try session.setPreferredInput(mic)
        } catch {
            let ns = error as NSError
            log.notice("入力を内蔵マイクに固定できない code=\(ns.code) \(ns.domain, privacy: .public)")
        }
    }

    /// Apple の規則どおり category / mode / active の後に要求する。要求が受理されても
    /// 実際の本数は別なので、呼び出し後は outputNumberOfChannels を正として使う。
    private func configureMultichannelOutput(_ session: AVAudioSession) {
        do {
            try session.setSupportsMultichannelContent(true)
        } catch {
            let ns = error as NSError
            log.notice("multichannel content flag failed code=\(ns.code) \(ns.domain, privacy: .public)")
        }

        let requested = ETAudioSessionRules.requestedOutputChannels(
            maximum: session.maximumOutputNumberOfChannels)
        do {
            try session.setPreferredOutputNumberOfChannels(requested)
        } catch {
            let ns = error as NSError
            log.notice("preferred output channels failed code=\(ns.code) \(ns.domain, privacy: .public)")
        }
        log.notice("output channels max=\(session.maximumOutputNumberOfChannels) requested=\(requested) actual=\(session.outputNumberOfChannels)")
    }

    private func escapeVirtualDevice(_ session: AVAudioSession,
                                     route: AVAudioSessionRouteDescription) {
        let outs = route.outputs
        let onVirtual = outs.contains { ETAudioSessionRules.isOwnDevice(portName: $0.portName) }
        let onSpeaker = outs.contains { $0.portType == .builtInSpeaker }
        let now = ProcessInfo.processInfo.systemUptime

        switch escape.decide(onVirtual: onVirtual, onSpeaker: onSpeaker, now: now) {
        case .speaker:
            apply(.speaker, on: session, reason: "仮想デバイスを指している")
        case .clear:
            apply(.none, on: session, reason: "仮想デバイスを指していない")
            reportedGaveUp = false
        case nil:
            // **打ち止めに達したことを 1 度だけ残す。**
            // `gaveUp` は定義だけで誰からも読まれておらず、3 回外したあとは
            // 何の痕跡も残らないまま輪が回り続けていた。
            // ここで消音はしない（症状に蓋をするだけで、32bit float なので
            // 出るときは出る）。**引き剥がせなかったという事実だけを残す。**
            if onVirtual && escape.gaveUp && !reportedGaveUp {
                reportedGaveUp = true
                let line = "escape 打ち止め attempts=\(escape.attempts) route=\(outs.map(\.portName).joined(separator: ","))"
                log.notice("\(line, privacy: .public)")
                ETLogTap.record(line)
                if ETConsoleLog.on { print(line) }
            }
        }
    }

    private func apply(_ port: AVAudioSession.PortOverride,
                       on session: AVAudioSession, reason: String) {
        do {
            try session.overrideOutputAudioPort(port)
            let line = "escape \(reason) -> \(port == .speaker ? "speaker" : "none") route=\(session.currentRoute.outputs.map(\.portName).joined(separator: ","))"
            log.notice("\(line, privacy: .public)")
            ETLogTap.record(line)
            if ETConsoleLog.on { print(line) }
        } catch {
            let ns = error as NSError
            let line = "escape 失敗 \(reason) code=\(ns.code) \(ns.domain)"
            log.error("\(line, privacy: .public)")
            ETLogTap.record(line)
            if ETConsoleLog.on { print(line) }
        }
    }

    /// 出力先の見直し。route / outputRoute / loopback は同じ 1 回の問い合わせから作る。
    ///
    /// 以前は start() の中で 1 回だけ outputRoute と loopback を組んでいて、
    /// routeChangeNotification も購読していなかった。
    /// そのため Settings の警告は起動直後にしか当たらず、走っている間に
    /// 出力先が EffeTune へ移っても（レベルが上がり続ける状態）気づけなかった。
    /// - Parameter reason: `AVAudioSessionRouteChangeReasonKey` の生値。
    ///   通知以外から呼ぶときは 99（＝通知ではない）。
    private func refreshRoute(reason: UInt = 99) {
        // 走っている途中で出力先が仮想デバイスへ移ることがある。
        // （他のアプリがルートピッカーで仮想デバイスを選んだときなど）
        // そのときも当て直す。
        let sess = AVAudioSession.sharedInstance()
        // 通知で来たなら、そのあとのレートや本数の落ち着きを背景でも見張る。
        if reason != 99 {
            watchUntil = ProcessInfo.processInfo.systemUptime + ETTickPlan.watchSeconds
        }
        // **経路の問い合わせは 1 回にまとめる。**前は escapeVirtualDevice と
        // この下とで別々に currentRoute を引いていた（tick は 3.3Hz なので
        // 秒 6.7 回）。同じ 1 回から作れば、読む値も食い違わない。
        let cur = sess.currentRoute
        // 空間オーディオの出口のまま仮想デバイスへ移ったら、待たずに .playAndRecord へ戻して引き剥がす
        // （start() が経路を読み直し、下の escapeVirtualDevice が働く形になる）。
        if running, spatial != nil,
           cur.outputs.contains(where: { ETAudioSessionRules.isOwnDevice(portName: $0.portName) }) {
            log.notice("spatial output is on our own device, rebuilding")
            rebuild()
            return
        }
        if running, sess.category == .playAndRecord { escapeVirtualDevice(sess, route: cur) }
        // **経路が変わるたびに入力を固定し直す。**start() のときだけでは、
        // あとから Bluetooth を繋いだ回に入力がそちらへ移り、HFP に落ちる。
        // 実経路が既に内蔵マイクなら撃たない（平常時は setPreferredInput ゼロ）。
        if running, sess.category == .playAndRecord { pinInputToBuiltInMic(sess, route: cur) }

        let outs = cur.outputs
        let names = outs.map(\.portName).joined(separator: ", ")

        let nowRoute = outs.isEmpty ? "no output" : names
        if route != nowRoute {
            // **経路が変わった瞬間を時刻つきで残す。**
            // tick（約 6 秒）では 1.5 秒で戻される往復が映らない。
            // reason は override(1) / categoryChange(3) / routeConfigurationChange(8)
            // などの生値。誰の都合で戻されたのかが、これで初めて区別できる。
            let up = ProcessInfo.processInfo.systemUptime
            let ports = outs.map(\.portType.rawValue).joined(separator: "+")
            let line = String(format: "route t=%.3f reason=%llu out=%@ ports=%@ rsp=%ld ovr=%@ recv=%llu",
                              up, UInt64(reason), nowRoute, ports,
                              Int(sess.routeSharingPolicy.rawValue),
                              overriding ? "true" : "false",
                              ETLinkReceiver.shared.receivedFrames)
            log.notice("\(line, privacy: .public)")
            ETLogTap.record(line)
            if ETConsoleLog.on { print(line) }
            route = nowRoute
        }

        let nowOutput = names.isEmpty ? "—" : names
        if outputRoute != nowOutput { outputRoute = nowOutput }

        // 仮想デバイスを指していたら、自分の音が自分へ戻る。
        // 名前で見る理由（型では本物の AirPlay と区別できない）と包含で見る理由は
        // ETAudioSessionRules.isOwnDevice（FeedbackLoopTests）。
        // ドライバが出す名前（EffeTuneDriver.m の kAudioObjectPropertyName）も
        // ルートピッカーに出る名前（MediaOutputDevice.displayName）も ET_NAME_STEM を含む。
        let nowLoopback = outs.contains { ETAudioSessionRules.isOwnDevice(portName: $0.portName) }
        if loopback != nowLoopback { loopback = nowLoopback }

        followOutputDevice(cur)
    }

    // MARK: - 出力先ごとの出力補正

    /// 経路の 1 回の読みから、出力先が変わったかを見る。判断は ETDeviceSwitch。
    ///
    /// 走っていない・DSP が用意できていない・引き剥がしで本体のスピーカーへ寄せている間は
    /// 情報にしない（寄せている間の Speaker は本物の出力先ではない）。
    /// PC の鎖を編集している間（RemoteMirror.isRemote）も見送る。切ったあとに出力先が違えばそこで切り替える。
    private func followOutputDevice(_ route: AVAudioSessionRouteDescription) {
        let now = ProcessInfo.processInfo.systemUptime
        let device = Self.device(on: route)
        let step = deviceSwitch.observe(device,
                                        active: running && !overriding && EffeTuneDSP.shared.ready
                                            && !RemoteMirror.shared.isRemote,
                                        now: now,
                                        lastStart: lifecycle.lastStartAttempt,
                                        lastEscape: escape.lastApply)
        // 落ち着いている出力先の名前が変わったら（設定で付け直したなど）画面へ出し直す。
        if let device, device.key == deviceSwitch.settled, outputDevice != device {
            outputDevice = device
            OutputCorrection.shared.deviceSeen(device)
        }
        switch step {
        case .idle:
            cancelDeviceRecheck()
        case .wait(let until):
            scheduleDeviceRecheck(at: until, now: now)
        case .switched(let d):
            cancelDeviceRecheck()
            // 紐付けたプリセットを読み直すか外す。main には触らない。記録の 1 行も向こうで出す（uid は出さない）。
            OutputCorrection.shared.deviceSettled(d)
            // 音量も落ち着いた出力先のものを読み直す（音量に追従するカード）。
            ETVolumeFollower.shared.deviceSettled()
        }
        // 出力先が落ち着いている間だけ見る。揺れている間に出すと、案内の Turn On が前の出力先に付く。
        if let device, device.key == deviceSwitch.settled {
            let next: ETSpatialState
            if AVAudioSession.sharedInstance().outputNumberOfChannels > 2 {
                next = .speakers
            } else if !Self.supportsSpatial(route) {
                next = .away
            } else {
                next = route.outputs.first?.isSpatialAudioEnabled == true ? .on : .off
            }
            if spatialState != next { spatialState = next }
            if next == .on || next == .off { OutputCorrection.shared.noteCanSurround() }
        }
    }

    /// 経路の 1 回の読みを出力先に直す。決められない読みは nil（ETOutputDevice.pick）。
    private static func device(on route: AVAudioSessionRouteDescription) -> ETOutputDevice? {
        ETOutputDevice.pick(route.outputs.map {
            ETOutputDevice(kind: outputKind($0.portType), uid: $0.uid, name: $0.portName)
        })
    }

    /// 待ちが明けたら経路だけ読み直す。引き剥がしも入力の固定もしない。
    private func scheduleDeviceRecheck(at until: TimeInterval, now: TimeInterval) {
        if deviceRecheckAt == until { return }
        deviceRecheck?.cancel()
        deviceRecheckAt = until
        deviceRecheck = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, until - now) + 0.05))
            guard !Task.isCancelled, let self else { return }
            self.deviceRecheck = nil
            self.deviceRecheckAt = nil
            self.followOutputDevice(AVAudioSession.sharedInstance().currentRoute)
        }
    }

    private func cancelDeviceRecheck() {
        deviceRecheck?.cancel()
        deviceRecheck = nil
        deviceRecheckAt = nil
    }

    /// 口の型を出力先の種類に直す。AVFoundation に触るのはここだけ（判断は OutputDevice.swift）。
    /// 自分の仮想デバイスは .airPlay を名乗るので .other に落ち、補正を持てない。
    private static func outputKind(_ t: AVAudioSession.Port) -> ETOutputDevice.Kind {
        switch t {
        case .builtInSpeaker: return .speaker
        case .headphones: return .wired
        case .lineOut: return .lineOut
        case .bluetoothA2DP: return .bluetooth
        case .bluetoothLE: return .bluetoothLE
        case .bluetoothHFP: return .hfp
        case .usbAudio: return .usb
        case .carAudio: return .car
        case .HDMI: return .hdmi
        default: return .other
        }
    }
}
