//  SpatialOutput.swift
//  5.1 を畳まずに iOS へ渡し、AirPods の空間オーディオに描かせる出口。**試験用。**
//
//  AVAudioEngine の出口は、AirPods では 2 本しか無い（空間オーディオが入でも
//  outputNumberOfChannels は 2）。AVSampleBufferAudioRenderer は本数の印が付いた
//  PCM をそのまま受け、畳み方をシステムに任せる。
//
//  時計は「いま耳に届いている時刻」なので、出力の遅れ（AirPods で 160ms ほど）より
//  先に積まないと間に合わない。それより先へは積まない。入力が実時間で届くので、
//  積んだぶんがそのまま遅れになる。

import AVFoundation
import os

/// 試験の切り替え。Preferences に混ぜない（製品の設定ではない）。
enum ETSpatialTest {
    enum Margin: Int, CaseIterable, Identifiable {
        // outputLatency（AirPods で 163ms）に足す量。iOS は始動のたびに、内部の遅れを実際の
        // 63ms（ヘッドトラッキング）と見るか、控えの 163ms と見るかが変わる。アプリからは
        // 読めない。60 だと悪いほうで余りが 60ms しか残らず、再生待ちが 40ms まで減って
        // 途切れた（2026-12-28 実機、曲を変えたあと）。-40 は遅れを詰めたいときだけ。
        case minus40 = -40, ms60 = 60, ms140 = 140, ms220 = 220
        var id: Int { rawValue }
        var label: String { "\(rawValue) ms" }
    }

    enum Layout: String, CaseIterable, Identifiable {
        case surround51 = "5.1", height714 = "7.1.4"
        var id: String { rawValue }
        var label: String { rawValue }
        var channels: Int { self == .surround51 ? 6 : 12 }
        /// 5.1 は L R C LFE Ls Rs。7.1.4 はそのあとに Rls Rrs と、高い所の前左右・後ろ左右。
        /// どちらも EffeTune の Upmix と同じ並び。
        var tag: AudioChannelLayoutTag {
            self == .surround51 ? kAudioChannelLayoutTag_MPEG_5_1_A : kAudioChannelLayoutTag_Atmos_7_1_4
        }
        /// テスト音が回る順（正面から右回り。高い所は最後に回る）。
        var tour: [Int] {
            self == .surround51 ? [2, 1, 5, 4, 0] : [2, 1, 5, 7, 6, 4, 0, 8, 9, 11, 10]
        }
    }

    /// iOS へ 1 回に渡す長さ。iOS は受け取ったものを 8 個ほどしか再生待ちに並べないので、
    /// 5ms だと 40ms 分しか溜まらず、補充が少し遅れるだけで途切れる（2026-12-28 実機）。
    enum Block: Int, CaseIterable, Identifiable {
        case ms20 = 4, ms40 = 8
        var id: Int { rawValue }
        var label: String { "\(rawValue * 5) ms" }
    }

    private static var d: UserDefaults { .standard }

    static var block: Block {
        get { Block(rawValue: d.integer(forKey: "test.spatial.block")) ?? .ms20 }
        set { d.set(newValue.rawValue, forKey: "test.spatial.block") }
    }
    static var layout: Layout {
        get { Layout(rawValue: d.string(forKey: "test.spatial.layout") ?? "") ?? .surround51 }
        set { d.set(newValue.rawValue, forKey: "test.spatial.layout") }
    }

    static var enabled: Bool {
        // 入れると遅れが 0.4 秒ほど増えるので、はじめは切っておく。
        get { d.object(forKey: "test.spatial.on") as? Bool ?? false }
        set { d.set(newValue, forKey: "test.spatial.on") }
    }
    static var margin: Margin {
        get { Margin(rawValue: d.integer(forKey: "test.spatial.margin2")) ?? .ms140 }
        set { d.set(newValue.rawValue, forKey: "test.spatial.margin2") }
    }

    /// この出口を使う経路か。本体のスピーカーでは鳴らないので、耳に着けるものだけ。
    static func wants(_ route: AVAudioSessionRouteDescription) -> Bool {
        guard enabled, let out = route.outputs.first,
              !ETAudioSessionRules.isOwnDevice(portName: out.portName) else { return false }
        return [.bluetoothA2DP, .bluetoothLE, .headphones].contains(out.portType)
    }

    static func name(_ mode: AVAudioSession.RenderingMode) -> String {
        switch mode {
        case .notApplicable: return "Not applicable"
        case .monoStereo:    return "Stereo"
        case .surround:      return "Surround"
        case .spatialAudio:  return "Spatial Audio"
        case .dolbyAudio:    return "Dolby Audio"
        case .dolbyAtmos:    return "Dolby Atmos"
        @unknown default:    return "Unknown (\(mode.rawValue))"
        }
    }
}

final class ETSpatialOutput: @unchecked Sendable {

    typealias Render = @Sendable (UInt32, UnsafeMutablePointer<AudioBufferList>) -> Void

    struct Stats {
        var leadMs: Double = 0
        var targetMs: Double = 0
        var restarts = 0
        var flushes = 0
        var lastRestart = "none"
        /// 積む処理の間隔と、1 回にかかった時間の最長（読むたびに 0 へ戻す）。無音で埋めた回数。
        var longestStallMs: Double = 0
        var longestWorkMs: Double = 0
        var silentChunks = 0
        var realtime = false
        /// 時計が積んだ所より先へ飛び、作り直さずに飛び越えた回数。
        var skips = 0
        var failed = false
        var error = ""
    }

    private static let chunk = 240          // 鎖を回す単位。48kHz で 5ms
    private static let maxBlocks = 8
    /// 受信の輪に溜めておく量（フレーム、48kHz で 64ms）。
    static let inputTarget: UInt32 = 3072

    let layout: ETSpatialTest.Layout
    private let channels: Int
    private let sampleRate: Double
    private let render: Render
    private let log = Logger(subsystem: "ai.nemut.effetune", category: "spatial")
    private let stats = OSAllocatedUnfairLock(initialState: Stats())
    private let tone = OSAllocatedUnfairLock(initialState: false)
    private struct Settings: Sendable {
        var margin: Double
        var blocks: Int
        static var current: Settings {
            Settings(margin: Double(ETSpatialTest.margin.rawValue) / 1000,
                     blocks: min(ETSpatialOutput.maxBlocks, max(1, ETSpatialTest.block.rawValue)))
        }
    }
    /// 試験の設定の写し。**積むスレッドで UserDefaults を読まない。**ほかのスレッドが
    /// 書いている間、待たされる。
    private let settings = OSAllocatedUnfairLock(initialState: Settings.current)
    /// 出力の遅れ。**積むスレッドで AVAudioSession に聞かない。**プロセス間の問い合わせなので、
    /// 返事を待つ間、積む処理が止まる。別の queue で 1 秒おきに読み直して置いておく。
    private let latency = OSAllocatedUnfairLock(initialState: 0.0)
    private let latencyQueue = DispatchQueue(label: "ai.nemut.effetune.spatial.latency", qos: .utility)
    private var latencyTimer: DispatchSourceTimer?

    private var loop: ETRealtimeLoop?

    // ここから下は、回っている間は loop のスレッドだけが触る。start() と stop() が触るのは、
    // 回し始める前と、回り終わったあとだけ。
    private var renderer = AVSampleBufferAudioRenderer()
    private var clock = AVSampleBufferRenderSynchronizer()
    private var flushObserver: NSObjectProtocol?
    private let format: CMAudioFormatDescription
    private let samples: UnsafeMutablePointer<Float>
    private let list: UnsafeMutableAudioBufferListPointer
    /// iOS へ渡し終えたフレーム数と、いま作っているひとまとまりの進み。
    private var queued: Int64 = 0
    private var filled = 0
    private var blockChunks = 4
    private var beat = 0
    private var started = false
    private var clockSeen = -1.0
    /// ならした再生時計。生の値は iOS が合わせ直すたびに飛ぶので、そのまま追うと
    /// 引く量が乱れて受信の輪が枯れたり溢れたりする。
    private var smooth = 0.0
    private var offSince = 0.0
    private var startHost = 0.0
    /// 作り直した直後は、ここまで鳴らし始めない。止めてすぐ始めると、iOS が AirPods の
    /// 遅れをまだ読めておらず、控えの長い値で組む（すぐ始めた 7 回のうち 4 回）。
    private var holdUntil = 0.0
    private static let settle = 1.2
    private static let lastStop = OSAllocatedUnfairLock(initialState: -10.0)
    private var report = Report()

    private struct Report {
        var at = 0.0
        var errMin = 0.0, errMax = 0.0
        var leadMin = 1.0e9
        var gapMax = 0.0, workMax = 0.0
        var snaps = 0
        /// チャンネルごとの二乗和と、足したフレーム数（左右の片寄りを見る）。
        var power = [Double](repeating: 0, count: 12)
        var frames = 0
    }
    private var clockSince = 0.0
    private var lastPump = 0.0
    private var toneFrame = 0
    private var noise: UInt32 = 0x1234_5678

    init?(sampleRate: Double, layout: ETSpatialTest.Layout, render: @escaping Render) {
        self.layout = layout
        channels = layout.channels
        self.sampleRate = sampleRate
        self.render = render

        let bytesPerFrame = UInt32(channels * MemoryLayout<Float>.size)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1, mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var order = AudioChannelLayout()
        order.mChannelLayoutTag = layout.tag
        var made: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &order,
            magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &made) == noErr, let made else { return nil }
        format = made

        let count = Self.chunk * Self.maxBlocks * channels
        samples = .allocate(capacity: count)
        samples.initialize(repeating: 0, count: count)
        list = AudioBufferList.allocate(maximumBuffers: 1)
        list[0] = AudioBuffer(mNumberChannels: UInt32(channels),
                              mDataByteSize: UInt32(Self.chunk * channels * MemoryLayout<Float>.size),
                              mData: UnsafeMutableRawPointer(samples))
    }

    deinit {
        samples.deallocate()
        free(list.unsafeMutablePointer)
    }

    var snapshot: Stats {
        let promoted = loop?.promoted ?? false
        return stats.withLock {
            var s = $0
            s.realtime = promoted
            $0.longestStallMs = 0
            $0.longestWorkMs = 0
            return s
        }
    }

    /// 試験の設定を変えたあとに呼ぶ（先に積む量と、渡す単位）。
    func reloadSettings() {
        let now = Settings.current
        settings.withLock { $0 = now }
    }

    var isRunning: Bool { !stats.withLock { $0.failed } }

    /// 1 本ずつ順に雑音を鳴らす（C → R → Rs → Ls → L）。鎖の音の代わりに出す。
    var testTone: Bool {
        get { tone.withLock { $0 } }
        set { tone.withLock { $0 = newValue } }
    }

    func start() {
        let first = AVAudioSession.sharedInstance().outputLatency
        latency.withLock { $0 = first }
        let poll = DispatchSource.makeTimerSource(queue: latencyQueue)
        poll.schedule(deadline: .now() + 1, repeating: 1)
        poll.setEventHandler { [latency] in
            let now = AVAudioSession.sharedInstance().outputLatency
            latency.withLock { $0 = now }
        }
        poll.resume()
        latencyTimer = poll
        fresh()
        let loop = ETRealtimeLoop(period: Double(Self.chunk) / sampleRate, computation: 0.003) {
            [weak self] in self?.pump() ?? false
        }
        self.loop = loop
        loop.start(name: "ai.nemut.effetune.spatial")
    }

    /// 戻ったあとは render を呼ばない（鎖を畳む前に呼ぶ）。
    func stop() {
        latencyTimer?.cancel()
        latencyTimer = nil
        loop?.stop()
        loop = nil
        clock.setRate(0, time: .zero)
        renderer.flush()
        clock.removeRenderer(renderer, at: .zero, completionHandler: nil)
        let now = ProcessInfo.processInfo.systemUptime
        Self.lastStop.withLock { $0 = now }
        if let flushObserver { NotificationCenter.default.removeObserver(flushObserver) }
        flushObserver = nil
    }

    // MARK: - 積むスレッド

    private func fresh() {
        if let flushObserver { NotificationCenter.default.removeObserver(flushObserver) }
        renderer = AVSampleBufferAudioRenderer()
        renderer.allowedAudioSpatializationFormats = .monoStereoAndMultichannel
        clock = AVSampleBufferRenderSynchronizer()
        // 既定の true だと、システムが十分と見るまで（こちらの先積みより多く）待つ。
        clock.delaysRateChangeUntilHasSufficientMediaData = false
        clock.addRenderer(renderer)
        flushObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically,
            object: renderer, queue: nil) { [stats] _ in stats.withLock { $0.flushes += 1 } }
        queued = 0
        filled = 0
        started = false
        clockSeen = -1
        smooth = 0
        offSince = 0
        report = Report()
        clockSince = ProcessInfo.processInfo.systemUptime
        holdUntil = Self.lastStop.withLock { $0 } + Self.settle
    }

    private func restart(_ why: String) {
        clock.setRate(0, time: .zero)
        renderer.flush()
        clock.removeRenderer(renderer, at: .zero, completionHandler: nil)
        let now = ProcessInfo.processInfo.systemUptime
        Self.lastStop.withLock { $0 = now }
        fresh()
        stats.withLock { $0.restarts += 1; $0.lastRestart = why }
    }

    /// 作り終えた所。渡し終えた所より、作りかけのぶんだけ先にある。
    private var frontier: Double {
        Double(queued + Int64(filled * Self.chunk)) / sampleRate
    }

    /// 5ms に 1 回。false を返したら回すのをやめる。
    private func pump() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = lastPump > 0 ? now - lastPump : 0
        lastPump = now
        report.gapMax = max(report.gapMax, elapsed)
        beat += 1
        if beat % 100 == 0, renderer.status == .failed {
            let text = renderer.error.map { "\(($0 as NSError).domain) \(($0 as NSError).code)" } ?? "?"
            // 作り直しは AudioIO（followPeer が isRunning を見て start() し直す）。
            stats.withLock { $0.failed = true; $0.error = text }
            return false
        }

        if started {
            let raw = CMTimeGetSeconds(clock.currentTime())
            if raw != clockSeen { clockSeen = raw; clockSince = now }
            if clock.rate == 0 { restart("paused by iOS") }
            else if Double(queued) / sampleRate < raw { skip(to: raw) }
            else if now - clockSince > 1 { restart("clock stopped") }
            else { follow(raw, now: now, elapsed: elapsed) }
        }
        if !started, now < holdUntil { return true }

        let set = settings.withLock { $0 }
        let target = max(0.02, latency.withLock { $0 } + set.margin)
        if started { report.leadMin = min(report.leadMin, Double(queued) / sampleRate - clockSeen) }

        // ふだんは 1 回に 1 つ（5ms）だけ作る。計算が 1 か所に固まらない。
        // 遅れを取り返すときも 1 回に 8 つまでにして、このスレッドを占有し続けない。
        var budget = 8
        while budget > 0 {
            if filled == 0 { blockChunks = set.blocks }
            // まとめて渡すので、渡し終えた所が target を割らないよう、ひとまとまり先まで作る。
            let goal = target + Double(blockChunks * Self.chunk) / sampleRate
            let gap = goal - (frontier - smooth)
            guard gap > 0 else { break }
            // 立ち上げと大きな穴は無音で埋める。入力は実時間でしか届かないので、まとめて引くと
            // 受信の輪が枯れ、溜める量を増やされる。少し遅れただけなら、その間に届いたぶんが
            // 輪に溜まっているので普通に引く。
            let silent = !started || gap > 0.15
            if !silent { budget -= 1 } else if started { stats.withLock { $0.silentChunks += 1 } }
            guard fill(silent: silent) else { break }
        }
        if !started, queued > 0 {
            clock.setRate(1, time: .zero)
            started = true
            clockSince = now
            startHost = now
        }

        let work = ProcessInfo.processInfo.systemUptime - now
        report.workMax = max(report.workMax, work)
        let lead = (Double(queued) / sampleRate - smooth) * 1000
        stats.withLock {
            $0.leadMs = lead
            $0.targetMs = target * 1000
            $0.longestStallMs = max($0.longestStallMs, elapsed * 1000)
            $0.longestWorkMs = max($0.longestWorkMs, work * 1000)
        }
        writeReport(now)
        return true
    }

    /// 時計が積んだ所を追い越した（iOS が経路を組み直したとき）。**作り直さない。**
    /// 作り直すと遅れの見込みが変わり、余りが減ることがある。先へ飛んで積み直す。
    private func skip(to raw: Double) {
        queued = Int64(((raw + 0.02) * sampleRate).rounded(.up))
        filled = 0
        smooth = raw
        offSince = 0
        stats.withLock { $0.skips += 1 }
        log.notice("feed skipped ahead to \(raw, privacy: .public)")
    }

    /// 生の時計へ、約 1.5 秒かけて寄せる。大きなずれが続いたとき（モードの切り替え）だけ飛び移る。
    private func follow(_ raw: Double, now: Double, elapsed: Double) {
        let predicted = smooth + elapsed
        let off = raw - predicted
        report.errMin = min(report.errMin, off)
        report.errMax = max(report.errMax, off)
        if abs(off) > 0.04 {
            if offSince == 0 { offSince = now }
        } else {
            offSince = 0
        }
        if offSince > 0, now - offSince > 0.5 {
            smooth = raw
            offSince = 0
            report.snaps += 1
        } else {
            smooth = predicted + off * min(1, elapsed / 1.5)
        }
    }

    /// 1 秒に 1 行。途切れた時刻と突き合わせるためのもの。
    private func writeReport(_ now: Double) {
        guard started, now - report.at >= 1 else { return }
        let r = report
        let line = String(
            format: "feed off=%.1f..%.1f lead=%.0f delay=%.0f gap=%.1f work=%.1f snap=%d ring=%u dry=%u trim=%u",
            r.errMin * 1000, r.errMax * 1000, r.leadMin * 1000, (now - startHost - clockSeen) * 1000,
            r.gapMax * 1000, r.workMax * 1000, r.snaps, ETLinkReceiver.shared.bufferedFrames,
            ETLinkReceiver.starveCount, ETLinkReceiver.trimCount)
        let n = Double(max(1, r.frames))
        let levels = (0..<channels).map { String(format: "%.1f", 10 * log10(r.power[$0] / n + 1e-12)) }
            .joined(separator: " ")
        log.notice("\(line, privacy: .public) block=\(self.blockChunks * 5) lv=[\(levels, privacy: .public)]")
        report = Report()
        report.at = now
    }

    /// 5ms ぶん作る。ひとまとまり揃ったら iOS へ渡す。
    private func fill(silent: Bool) -> Bool {
        let at = samples + filled * Self.chunk * channels
        if silent {
            at.update(repeating: 0, count: Self.chunk * channels)
        } else {
            list[0].mData = UnsafeMutableRawPointer(at)
            list[0].mDataByteSize = UInt32(Self.chunk * channels * MemoryLayout<Float>.size)
            render(UInt32(Self.chunk), list.unsafeMutablePointer)
            if testTone { writeTone(at) }
            for ch in 0..<channels {
                var sum: Float = 0
                for i in 0..<Self.chunk { let v = at[i * channels + ch]; sum += v * v }
                report.power[ch] += Double(sum)
            }
            report.frames += Self.chunk
        }
        filled += 1
        guard filled >= blockChunks else { return true }
        let frames = filled * Self.chunk
        filled = 0
        return hand(frames)
    }

    private func hand(_ frames: Int) -> Bool {
        let bytes = frames * channels * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == noErr, let block,
            CMBlockBufferReplaceDataBytes(with: samples, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: bytes) == noErr
        else { return false }
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: frames,
            presentationTimeStamp: CMTime(value: queued, timescale: CMTimeScale(sampleRate)),
            packetDescriptions: nil, sampleBufferOut: &sample) == noErr, let sample
        else { return false }
        renderer.enqueue(sample)
        queued += Int64(frames)
        return true
    }

    /// 切れ目を作らない。次の場所へは 10ms で重ねて移る（途切れと聞き分けるため）。
    private func writeTone(_ out: UnsafeMutablePointer<Float>) {
        let order = layout.tour
        let step = Int(sampleRate)
        for i in 0..<Self.chunk {
            let position = toneFrame % step
            let turn = toneFrame / step
            let lane = order[turn % order.count]
            let before = order[(turn + order.count - 1) % order.count]
            noise ^= noise << 13; noise ^= noise >> 17; noise ^= noise << 5
            let value = (Float(noise) / Float(UInt32.max) * 2 - 1) * 0.12
            let enter = min(1, Float(position) / 480)
            for c in 0..<channels {
                out[i * channels + c] = c == lane ? value * enter
                    : c == before ? value * (1 - enter) : 0
            }
            toneFrame += 1
        }
    }
}
