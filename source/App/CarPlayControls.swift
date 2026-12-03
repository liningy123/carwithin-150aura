import AVFoundation
import Foundation
import GameController
import MediaPlayer
import UIKit

/// Buttons CarWithin can press on the iPhone's behalf. Raw values are the browser message names.
enum CarPlayControl: String, CaseIterable {
    case home, back, select, knobPrevious, knobNext
    case previous, playPause, next
    case siri, hookSwitch

    var title: String {
        switch self {
        case .home: "主页"
        case .back: "返回"
        case .select: "选择"
        case .knobPrevious: "上一项"
        case .knobNext: "下一项"
        case .previous: "上一曲"
        case .playPause: "播放/暂停"
        case .next: "下一曲"
        case .siri: "Siri"
        case .hookSwitch: "接听/挂断"
        }
    }

    var symbol: String {
        switch self {
        case .home: "house.fill"
        case .back: "chevron.backward"
        case .select: "smallcircle.filled.circle"
        case .knobPrevious: "chevron.up"
        case .knobNext: "chevron.down"
        case .previous: "backward.fill"
        case .playPause: "playpause.fill"
        case .next: "forward.fill"
        case .siri: "mic.fill"
        case .hookSwitch: "phone.fill"
        }
    }
}

/// A finger in normalized display coordinates (0…1). `id` is unique per source while held.
struct TouchPoint: Equatable { let id: Int; let x: Double; let y: Double }

/// Keeps each finger in one HID slot from press to release. Several sources (this iPhone,
/// browser viewers) share the two CarPlay slots; a finger beyond the free slots is ignored.
/// A released finger is reported up at its last position, never at (0,0), which would first
/// drag it into the corner.
struct TouchSlots {
    private struct Held { let source: String; let id: Int; var x: Double; var y: Double }
    private var slots: [Held?]
    init(count: Int) { slots = Array(repeating: nil, count: count) }

    /// Replaces every finger of `source` with `points` and returns the report contents:
    /// (slot, x, y, down) for each slot that is or just was in use.
    mutating func update(source: String, points: [TouchPoint]) -> [(slot: Int, x: Double, y: Double, down: Bool)] {
        var released: [(Int, Held)] = []
        for (slot, held) in slots.enumerated() {
            guard let held, held.source == source, !points.contains(where: { $0.id == held.id }) else { continue }
            released.append((slot, held)); slots[slot] = nil
        }
        for point in points {
            if let slot = slots.firstIndex(where: { $0?.source == source && $0?.id == point.id }) {
                slots[slot]?.x = point.x; slots[slot]?.y = point.y
            } else if let free = slots.firstIndex(where: { $0 == nil }) {
                slots[free] = Held(source: source, id: point.id, x: point.x, y: point.y)
            }
        }
        var report = slots.enumerated().compactMap { slot, held in held.map { (slot, $0.x, $0.y, true) } }
        report += released.map { ($0.0, $0.1.x, $0.1.y, false) }
        return report
    }

    var isEmpty: Bool { slots.allSatisfy { $0 == nil } }
    mutating func reset() { slots = Array(repeating: nil, count: slots.count) }
}

// MARK: - 系统的「正在播放」状态

/// 谁在放声音、放没放。
///
/// 车把的 SET 是蓝牙媒体键（AVRCP 播放 / 暂停），iOS 只把它交给「正在播放」的 App。
/// 音乐模式下本机不占音频、不是「正在播放」，所以**收不到** SET —— 进入选择模式改用
/// 音量手势 ▲▼▲▼（`outputVolume` 的 KVO，不占音频也读得到）。
///
/// 播放状态仍然要看：选择模式里「音乐 App 开始播放」是回到音乐模式的信号。
/// 翻转的时刻靠 MediaRemote 的两个通知（私有框架，自签安装不受 App Store 限制）；
/// 读不到就退回轮询 `AVAudioSession.isOtherAudioPlaying`，判定会慢半拍，但能用。
/// 「是谁在放」用来区分音乐和别的 App：选择模式下只有音乐开始播放才回音乐模式。
final class NowPlayingWatcher {
    enum Event {
        /// 播放 / 暂停翻转，`playing` 是翻转后的状态。
        case toggle(Bool)
        /// 「正在播放」的 App 换了。
        case appChanged(bundleID: String?, name: String?)
    }

    var onEvent: ((Event) -> Void)?

    private(set) var usesMediaRemote = false
    private(set) var bundleID: String?
    private(set) var appName: String?
    private(set) var playing = false

    private typealias RegisterFn = @convention(c) (DispatchQueue) -> Void
    private typealias ClientFn = @convention(c) (DispatchQueue, UnsafeMutableRawPointer) -> Void

    private var handle: UnsafeMutableRawPointer?
    private var register: RegisterFn?
    private var getClient: ClientFn?
    private var retained: [AnyObject] = []
    private var observers: [NSObjectProtocol] = []
    private var poller: Timer?
    private var running = false
    private var querying = false
    private var queriedAt = Date.distantPast
    private var hasIdentity = false

    private static let musicBundleIDs: Set<String> = [
        "com.apple.music", "com.apple.mobileipod", "com.apple.itunesu",
        "com.spotify.client", "com.netease.cloudmusic", "com.tencent.qqmusic",
        "com.kugou.kugou1002", "com.kuwo.kwmusic", "com.luna.music",
        "com.xiami.client", "com.google.ios.youtubemusic", "com.migu.music"
    ]
    private static let musicNameHints = [
        "music", "音乐", "spotify", "网易云", "酷狗", "酷我", "汽水", "migu", "咪咕"
    ]

    // MARK: 生命周期

    func start() {
        guard !running else { return }
        running = true
        openMediaRemote()
        if let register {
            usesMediaRemote = true
            register(.main)
            let center = NotificationCenter.default
            let names = ["kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
                         "kMRMediaRemoteNowPlayingApplicationDidChangeNotification"]
            for name in names {
                observers.append(center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] note in
                    guard let self else { return }
                    if note.name.rawValue.contains("IsPlaying") {
                        self.sample()
                    } else {
                        self.refresh()
                    }
                })
            }
            // 通知偶尔会漏（尤其 App 刚起播），再加一路低频采样兜底。
            startPolling(interval: 0.5)
        } else {
            startPolling(interval: 0.3)
        }
        sample(force: true)
        refresh()
    }

    func stop() {
        guard running else { return }
        running = false
        poller?.invalidate(); poller = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        retained.removeAll()
        register = nil
        getClient = nil
        if let handle { dlclose(handle) }
        handle = nil
        bundleID = nil
        appName = nil
        hasIdentity = false
    }

    private func openMediaRemote() {
        guard handle == nil else { return }
        handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW)
        guard let handle else { return }
        if let sym = dlsym(handle, "MRMediaRemoteRegisterForNowPlayingNotifications") {
            register = unsafeBitCast(sym, to: RegisterFn.self)
        }
        if let sym = dlsym(handle, "MRMediaRemoteGetNowPlayingClient") {
            getClient = unsafeBitCast(sym, to: ClientFn.self)
        }
        // 没有登记通知的能力就别装：轮询一样能判翻转。
        if register == nil { dlclose(handle); self.handle = nil }
    }

    private func startPolling(interval: TimeInterval) {
        poller?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.sample() }
        RunLoop.main.add(timer, forMode: .common)
        poller = timer
    }

    // MARK: 播放状态

    /// `isOtherAudioPlaying` 是公开接口，不需要「正在播放」身份，也不需要占音频。
    private func sample(force: Bool = false) {
        guard running else { return }
        let now = AVAudioSession.sharedInstance().isOtherAudioPlaying
        guard force || now != playing else { return }
        playing = now
        guard !force else { return }
        onEvent?(.toggle(now))
    }

    // MARK: 是谁在放

    /// 查一次「现在是谁在放」。结果缓存在 `bundleID` / `appName` 里，异步返回。
    func refresh() {
        guard running, getClient != nil else { return }
        if querying, Date().timeIntervalSince(queriedAt) < 1.0 { return }
        querying = true
        queriedAt = Date()
        let block: @convention(block) (AnyObject?) -> Void = { [weak self] client in
            var bundle: String?
            var name: String?
            if let client {
                bundle = Self.string(client, "bundleIdentifier")
                name = Self.string(client, "displayName")
                if name == nil { name = Self.string(client, "localizedDisplayName") }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.querying = false
                self.apply(bundleID: bundle, name: name)
            }
        }
        // 块要先留一条强引用：MediaRemote 会把它扔到队列上稍后执行。
        let held = unsafeBitCast(block, to: AnyObject.self)
        retained.append(held)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.retained.removeAll { $0 === held }
        }
        getClient?(.main, Unmanaged.passUnretained(held).toOpaque())
    }

    private func apply(bundleID bundle: String?, name: String?) {
        let changed = bundle != bundleID || name != appName
        bundleID = bundle
        appName = name
        if bundle != nil || name != nil { hasIdentity = true }
        guard changed, bundle != Bundle.main.bundleIdentifier else { return }
        onEvent?(.appChanged(bundleID: bundle, name: name))
    }

    /// `true` 音乐、`false` 别的 App、`nil` 还不知道。
    static func musicKind(bundleID: String?, name: String?) -> Bool? {
        if let bundleID, !bundleID.isEmpty {
            let id = bundleID.lowercased()
            if musicBundleIDs.contains(id) { return true }
            if id.contains("music") || id.contains("spotify") || id.contains("kugou")
                || id.contains("kuwo") || id.contains("cloudmusic") { return true }
            return false
        }
        if let name, !name.isEmpty {
            let text = name.lowercased()
            return musicNameHints.contains { text.contains($0) }
        }
        return nil
    }

    /// 给界面看的一句话。
    var describePlaying: String {
        guard let name = appName ?? bundleID else { return "未知" }
        return "\(name)\(playing ? "（播放中）" : "（暂停）")"
    }

    private static func string(_ object: AnyObject, _ selector: String) -> String? {
        let sel = NSSelectorFromString(selector)
        guard object.responds(to: sel), let value = object.perform(sel)?.takeUnretainedValue() else { return nil }
        return value as? String
    }
}

// MARK: - 车把按键

/// 车把上只有四个实体键：BACK、SET、▲、▼。仪表固件把它们翻成三类信号：
/// ▲▼ 短按 = 系统绝对音量，▲▼ 长按 = 上一曲 / 下一曲，SET = 播放 / 暂停。BACK 由仪表自己消费。
///
/// 两条硬约束决定了这里的做法：
/// 1. 蓝牙媒体键（SET、长按 ▲▼）只会送给「正在播放」的 App，而「正在播放」只能靠非混音的
///    播放会话换来 —— 想收 SET 就必须占用音频，iOS 没有第二条公开通道。
/// 2. 音量是唯一不占音频也读得到的信号（`outputVolume` 的 KVO）。
///
/// 所以分成两个模式，默认是音乐模式：
/// - **音乐模式**：不占音频、不登记「正在播放」，四个键全是原车功能（音量、切歌、
///   播放 / 暂停）。进选择模式靠音量手势 **▲▼▲▼**：只读 `outputVolume`，不用占音频，
///   也不依赖 SET 有没有被投递过来。手势本身会挪动音量，认出来之后立刻还原再接管。
/// - **选择模式**：静音保活切成非混音会话并登记「正在播放」，SET 这时才收得到：单击确认、
///   双击主页、三击退出；▲▼ 只当导航，中间的音量锁成一个固定值（默认 60%），按多久都不会
///   顶到 100% 或压成静音。音乐界面按下「开始音乐」、三击 SET 或闲置 2 分钟就回到音乐模式，
///   音频立刻归还，音量也还回进来之前的值。
final class HandlebarInput {
    var onControl: ((CarPlayControl) -> Void)?
    var onLog: ((String) -> Void)?
    var onModeChange: ((Bool) -> Void)?
    /// 让控制器去落实音频会话的独占 / 归还。只有独占才收得到 SET。
    var onExclusiveChange: ((Bool) -> Void)?

    /// 选择模式闲置多久自动回到音乐模式（防止一直占着音频）。
    static let window: TimeInterval = 120
    /// SET 连击判定窗口。
    private static let clickWindow: TimeInterval = 0.32
    /// 锁定音量时的容差：系统把音量量化成 16 档，写入 60% 可能落成 62.5%，
    /// 3% 以内都算「落在锁定值上」；一次按键是一格 6.25%，仍然分得开。
    private static let lockTolerance: Float = 0.03
    /// 按键后持续压回锁定值的时长，要盖过系统音量 HUD 回写的窗口。
    private static let lockHold: TimeInterval = 1.2
    /// 音乐模式下进入选择模式的手势：▲▼▲▼（上、下、上、下）。
    /// 相邻两下最多隔 1.1 秒（实车单手连按大约 0.3–0.8 秒），整串不超过 3.4 秒。
    private static let gestureGapMax: TimeInterval = 1.1
    private static let gestureSpanMax: TimeInterval = 3.4
    /// 顶到两端时的容差：音量已经是 100% 时，序列里的第一下 ▲ 根本不产生事件，
    /// ▲▼▲▼ 会退化成 ▼▲▼；压到 0% 时第一下 ▼ 不见，退化成 ▲▼▲。
    /// 只有「起点已经贴在端点」才认这两种短序列，平时随手按三下不会误进。
    private static let gestureEdge: Float = 0.95

    /// 选择模式下锁住音量：▲▼ 只当导航键，响度始终是 `lockVolume`。
    var pinsVolumeInSelection = true {
        didSet {
            guard oldValue != pinsVolumeInSelection else { return }
            if pinsVolumeInSelection {
                if isSelecting {
                    if volumeBeforeLock == nil { volumeBeforeLock = currentVolume() }
                    pinVolume()
                }
            } else {
                unpinVolume()
            }
        }
    }

    /// 选择模式锁定的目标音量（0…1）。进选择模式时把系统音量搬到这里，之后每次按键都压回来。
    /// 默认 60%：既不会太吵，又给 ▲▼ 两个方向都留出足够行程。
    private(set) var lockVolume: Float = 0.6

    func setLockVolume(_ value: Float) {
        let clamped = min(max(value, 0.1), 1.0)
        guard abs(clamped - lockVolume) > 0.001 else { return }
        lockVolume = clamped
        guard isSelecting, pinsVolumeInSelection else { return }
        // 正在选择模式里改：立刻生效，并把音量压到新值。
        pinnedVolume = clamped
        holdLockVolume()
        onLog?("车把按键：选择模式锁定音量改为 \(Self.percent(clamped))%")
    }

    private static func percent(_ value: Float) -> Int { Int((value * 100).rounded()) }

    /// 全程占用音频：SET 直接送到本机，不用等选择模式；代价是音乐一直暂停、锁屏显示 CarWithin。
    var claimsAlways = false {
        didSet {
            guard oldValue != claimsAlways, isRunning, !isSelecting else { return }
            if claimsAlways {
                onExclusiveChange?(true)
                claimNowPlaying()
                onLog?("车把按键：改为全程占用音频，SET 已直接送到本机（进入仍是 ▲▼▲▼）")
            } else {
                releaseNowPlaying()
                onExclusiveChange?(false)
                onLog?("车把按键：不再全程占用音频，回到音乐模式（四个键归原车）")
            }
        }
    }

    private(set) var isSelecting = false
    private(set) var isRunning = false
    private(set) var isClaiming = false
    private(set) var isFreezing = false
    /// 距离自动回到音乐模式还剩几秒（给设置页看）。
    private(set) var remaining = 0

    /// 当前靠什么进选择模式（给设置页看）。
    var detectorTitle: String {
        claimsAlways ? "音量手势 ▲▼▲▼（音频全程占用）" : "音量手势 ▲▼▲▼（读出音量，不占音频）"
    }

    var nowPlayingSummary: String { watcher.describePlaying }

    private let watcher = NowPlayingWatcher()
    private let volumeView = MPVolumeView(frame: CGRect(x: -320, y: -320, width: 44, height: 44))
    private var volumeObservation: NSKeyValueObservation?
    private var pinnedVolume: Float?
    private var lastVolume: Float?
    /// 进选择模式之前的音量，退出时还回去。
    private var volumeBeforeLock: Float?
    private var lockTimer: Timer?
    private var lockUntil: Date?
    /// 我们自己写音量时短暂忽略 KVO，避免把自己的写回当成按键。
    private var ignoreVolumeUntil: Date?
    private var interruptionObserver: NSObjectProtocol?
    private var probing = false

    private var baseTargets: [(command: MPRemoteCommand, token: Any)] = []
    private var selectionTargets: [(command: MPRemoteCommand, token: Any)] = []
    private var keyboardObservers: [NSObjectProtocol] = []
    private var counts: [String: Int] = [:]
    private var clickCount = 0
    private var clickCommit: DispatchWorkItem?
    private var lastClickAt: Date?
    /// 音乐模式下记下的音量步进（方向 + 时间 + 按之前的值），用来认 ▲▼▲▼。
    private var gestureSteps: [(at: Date, up: Bool, levelBefore: Float)] = []
    private var deadline: Date?
    private var ticker: Timer?

    // MARK: 生命周期

    func start() {
        guard !isRunning else { return }
        isRunning = true
        counts.removeAll()
        installVolumeView()
        observeVolume()
        observeKeyboard()
        observeInterruptions()
        registerBaseCommands()
        startTicker()
        watcher.onEvent = { [weak self] event in self?.handle(event) }
        watcher.start()
        if claimsAlways {
            onExclusiveChange?(true)
            claimNowPlaying()
            onLog?("车把按键就绪：全程占用音频，SET 直接送到本机；▲▼ 短按仍归原车（会被媒体键抢走）")
        } else {
            onLog?("车把按键就绪：音乐模式（默认）· 四个键全部归原车；▲▼▲▼ 进入选择模式（只读音量，不占音频）")
        }
    }

    func stop() {
        guard isRunning else { return }
        if isSelecting { exitSelection(reason: "停止投屏") }
        isRunning = false
        watcher.onEvent = nil
        watcher.stop()
        if isClaiming { releaseNowPlaying() }
        if claimsAlways { claimsAlways = false }
        unpinVolume()
        deadline = nil
        lockTimer?.invalidate(); lockTimer = nil
        lockUntil = nil
        ignoreVolumeUntil = nil
        volumeView.removeFromSuperview()
        volumeObservation = nil
        lastVolume = nil
        gestureSteps.removeAll()
        unregisterBaseCommands()
        unregisterSelectionCommands()
        keyboardObservers.forEach(NotificationCenter.default.removeObserver)
        keyboardObservers.removeAll()
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        interruptionObserver = nil
        GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = nil
        ticker?.invalidate(); ticker = nil
        resetClicks()
        onLog?("车把按键停止监听")
    }

    // MARK: 两种模式

    func enterSelection(reason: String) {
        guard isRunning, !isSelecting else { return }
        isSelecting = true
        resetClicks()
        gestureSteps.removeAll()
        registerSelectionCommands()
        // 先接管音频：这是收得到 SET 的前提；再登记「正在播放」和钉住音量。
        onExclusiveChange?(true)
        claimNowPlaying()
        if pinsVolumeInSelection {
            // 先记下原来的音量，退出选择模式时还回去；再搬到锁定值。
            volumeBeforeLock = currentVolume()
            pinVolume()
        }
        renewWindow()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        onLog?("车把按键：进入选择模式（\(reason)）· 音频已借用，▲▼ 导航 / SET 单击确认 · 双击主页、三击退出，音乐界面按「开始音乐」也会自动回来")
        onModeChange?(true)
    }

    func exitSelection(reason: String) {
        guard isRunning, isSelecting else { return }
        isSelecting = false
        deadline = nil
        remaining = 0
        resetClicks()
        gestureSteps.removeAll()
        unregisterSelectionCommands()
        unpinVolume()
        // 全程占用模式下音频本来就归我们，退出选择模式只是把按键映射交还原车。
        if claimsAlways {
            if !isClaiming { claimNowPlaying() }
        } else {
            releaseNowPlaying()
            onExclusiveChange?(false)
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onLog?("车把按键：回到音乐模式（\(reason)）· 四个键恢复原车功能"
               + (claimsAlways ? "（音频仍由「全程占用」持有）" : "，音频已归还"))
        onModeChange?(false)
    }

    func toggleSelection(reason: String) {
        isSelecting ? exitSelection(reason: reason) : enterSelection(reason: reason)
    }

    private func renewWindow() {
        guard isSelecting else { return }
        deadline = Date().addingTimeInterval(Self.window)
        remaining = Int(Self.window)
    }

    private func startTicker() {
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.isSelecting, let deadline = self.deadline else { return }
            let left = deadline.timeIntervalSinceNow
            self.remaining = max(0, Int(ceil(left)))
            if left <= 0 { self.exitSelection(reason: "闲置 \(Int(Self.window / 60)) 分钟") }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    /// 选择模式期间借用「正在播放」的身份。CarPlay 右上角与锁屏显示的名字都取自这里，
    /// 所以标题用「按键模式」，一眼能看出现在是车把在接管；App 名仍是 CarWithin（见 CFBundleDisplayName#Car）。
    private func claimNowPlaying() {
        isClaiming = true
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = "按键模式"
        info[MPMediaItemPropertyArtist] = "车把按键 · 选择模式"
        info[MPNowPlayingInfoPropertyPlaybackRate] = 1.0
        info[MPNowPlayingInfoPropertyIsLiveStream] = true
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = .playing
    }

    private func releaseNowPlaying() {
        guard isClaiming else { return }
        isClaiming = false
        let center = MPNowPlayingInfoCenter.default()
        center.playbackState = .stopped
        center.nowPlayingInfo = nil
    }

    // MARK: 播放状态 → 开始音乐

    private func handle(_ event: NowPlayingWatcher.Event) {
        guard isRunning else { return }
        switch event {
        case .toggle(let playing):
            // 音乐模式下播放状态只是「车把上的 SET 动了一下」，跟进入选择模式无关，不再解析。
            guard isSelecting else { return }
            selectionPlaybackChanged(playing)
        case .appChanged(let bundle, let name):
            guard isSelecting else { return }
            guard let kind = NowPlayingWatcher.musicKind(bundleID: bundle, name: name) else { return }
            let label = name ?? bundle ?? "未知 App"
            if kind {
                exitSelection(reason: "音乐开始播放（\(label)）")
            } else {
                onLog?("车把按键：现在是「\(label)」在放声音，不是音乐 → 保持选择模式")
            }
        }
    }

    /// 选择模式：这时候音乐能开始播放，说明有人在音乐界面按了「开始音乐」。
    private func selectionPlaybackChanged(_ playing: Bool) {
        guard playing else { return }
        probeMusicStart(reason: "选择模式里检测到有声音开始播放")
    }

    private func observeInterruptions() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, self.isSelecting,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            self.probeMusicStart(reason: "音频会话被抢走")
        }
    }

    /// 选择模式下有别的 App 想放声音：先放开音频让它放，再看是谁 —— 音乐就回音乐模式，
    /// 别的 App（播客 / 导航 / 视频）或一秒就停的提示音就重新接管，继续待在选择模式。
    ///
    /// 判据只认「确实是音乐 App 在放」，认不出来的一律先留在选择模式：CarPlay 的界面音效
    /// 也会抢音频，按声音判断会被它反复踢出选择模式（构建 30 实车日志里连踢了三次）。
    private func probeMusicStart(reason: String) {
        guard isSelecting, !probing, !claimsAlways else { return }
        probing = true
        onLog?("车把按键：选择模式里有 App 要放声音（\(reason)），确认是不是音乐…")
        // 先归还音频，否则音乐根本起不来。
        if isClaiming {
            releaseNowPlaying()
            onExclusiveChange?(false)
        }
        // 阶段一：1 秒后看是谁在放。音乐 App 就退出，别的 App 立刻收回，认不出来再等等。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self else { return }
            guard self.isSelecting else { self.probing = false; return }
            self.watcher.refresh()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.probing else { return }
                guard self.isSelecting else { self.probing = false; return }
                let kind = NowPlayingWatcher.musicKind(bundleID: self.watcher.bundleID, name: self.watcher.appName)
                switch kind {
                case true:
                    self.probing = false
                    self.exitSelection(reason: "音乐开始播放（\(self.label)）")
                case false:
                    self.probing = false
                    self.onLog?("车把按键：「\(self.label)」不是音乐 → 保持选择模式，重新接管音频")
                    self.reclaim()
                case nil:
                    // 认不出是谁：声音已经停了就是提示音；还在响就再等 3 秒看它是不是真在放。
                    guard self.watcher.playing else {
                        self.probing = false
                        self.onLog?("车把按键：声音已经停了（CarPlay 音效或提示音）→ 保持选择模式")
                        self.reclaim()
                        return
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                        guard let self, self.probing else { return }
                        self.probing = false
                        guard self.isSelecting else { return }
                        let late = NowPlayingWatcher.musicKind(bundleID: self.watcher.bundleID, name: self.watcher.appName)
                        if late == false {
                            self.onLog?("车把按键：「\(self.label)」不是音乐 → 保持选择模式，重新接管音频")
                            self.reclaim()
                        } else if self.watcher.playing {
                            self.exitSelection(reason: "音乐开始播放（\(self.label)持续在放）")
                        } else {
                            self.onLog?("车把按键：声音已经停了 → 保持选择模式")
                            self.reclaim()
                        }
                    }
                }
            }
        }
    }

    /// 给日志用的「是谁在放」。
    private var label: String {
        watcher.appName ?? watcher.bundleID ?? "识别不出是哪个 App"
    }

    private func reclaim() {
        guard isSelecting, !isClaiming else { return }
        onExclusiveChange?(true)
        claimNowPlaying()
    }

    // MARK: 音量

    /// MPVolumeView 是唯一能写系统音量的公开控件；放在窗口外，只借它的滑块用。
    private func installVolumeView() {
        volumeView.showsRouteButton = false
        volumeView.isUserInteractionEnabled = false
        volumeView.alpha = 0.01
        guard volumeView.superview == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.compactMap({ $0.windows.first(where: \.isKeyWindow) }).first
            ?? scenes.compactMap({ $0.windows.first }).first
        window?.addSubview(volumeView)
    }

    private var volumeSlider: UISlider? {
        volumeView.subviews.compactMap { $0 as? UISlider }.first
    }

    /// 进选择模式时把系统音量搬到锁定值，并开始钉住。
    private func pinVolume() {
        guard isRunning else { return }
        isFreezing = true
        let target = lockVolume
        pinnedVolume = target
        // 直接搬到锁定值，而不是「冻结在当前值」：原来 100% 时 ▲ 已经没有行程、原来 0% 时 ▼
        // 没有行程，搬到一个中间值才能保证两个方向都按得动，也不会一直顶到头或压成静音。
        writeVolume(target)
        lastVolume = target
        holdLockVolume()
        let before = volumeBeforeLock.map { "\(Self.percent($0))%" } ?? "读不到"
        onLog?("选择模式：音量锁定在 \(Self.percent(target))%（进来前 \(before)），上下键只当导航、不再改响度")
        // 有的系统版本在 HUD 期间会拒绝写入：半秒后回读一次，写不进去就老实退回「不锁」。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.isSelecting, self.isFreezing, let now = self.currentVolume() else { return }
            guard abs(now - self.lockVolume) > 0.2 else { return }
            self.isFreezing = false
            self.onLog?("选择模式：系统不接受音量写入（现在是 \(Self.percent(now))%），这次不锁，上下键仍会调音量")
        }
    }

    /// 当前系统音量：优先问 MPVolumeView 的滑块（会话没激活时 outputVolume 会读成 0）。
    private func currentVolume() -> Float? {
        if let slider = volumeSlider { return slider.value }
        let value = AVAudioSession.sharedInstance().outputVolume
        return value > 0.001 ? value : nil
    }

    /// 把系统音量写成 `value`。MPVolumeView 的滑块是唯一公开的写入口。
    private func writeVolume(_ value: Float) {
        if let slider = volumeSlider {
            if abs(slider.value - value) > 0.004 { slider.value = value }
            return
        }
        installVolumeView()
        DispatchQueue.main.async { [weak self] in
            guard let self, let slider = self.volumeSlider, abs(slider.value - value) > 0.004 else { return }
            slider.value = value
        }
    }

    /// 按键之后系统已经把音量改了，这里在 1 秒多内反复压回锁定值：
    /// 一是盖住系统音量 HUD 的回写，二是长按连发时不让音量一格格往上爬。
    private func holdLockVolume() {
        guard isFreezing, pinnedVolume != nil else { return }
        lockUntil = Date().addingTimeInterval(Self.lockHold)
        if let target = pinnedVolume { writeVolume(target) }
        guard lockTimer == nil else { return }
        let timer = Timer(timeInterval: 0.07, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.isSelecting, self.isFreezing, let until = self.lockUntil, Date() < until else {
                self.lockTimer?.invalidate(); self.lockTimer = nil; return
            }
            if let target = self.pinnedVolume { self.writeVolume(target) }
        }
        RunLoop.main.add(timer, forMode: .common)
        lockTimer = timer
    }

    /// 退出选择模式：停掉压回，并把进之前的音量还回去（锁定值只属于选择模式）。
    private func unpinVolume() {
        lockTimer?.invalidate(); lockTimer = nil
        lockUntil = nil
        let target = pinnedVolume
        let before = volumeBeforeLock
        pinnedVolume = nil
        volumeBeforeLock = nil
        isFreezing = false
        guard let before, let target, abs(before - target) > 0.01 else { return }
        // 还音量本身会触发一次 KVO：短暂忽略，别把它当成又按了一下 ▲▼。
        ignoreVolumeUntil = Date().addingTimeInterval(0.35)
        writeVolume(before)
        onLog?("选择模式：音量已还回 \(Self.percent(before))%")
    }

    private func observeVolume() {
        let session = AVAudioSession.sharedInstance()
        volumeObservation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            DispatchQueue.main.async { self?.volumeChanged(value) }
        }
        syncBaseline()
    }

    /// 起点对齐：会话没激活时 `outputVolume` 会读成 0，直接拿它当基准会把第一次按键
    /// 当成「超过三档的跳变」丢掉，所以先问滑块，读不到再重试几次。
    private func syncBaseline(attempt: Int = 0) {
        if let slider = volumeSlider, slider.value > 0.001 { lastVolume = slider.value; return }
        let value = AVAudioSession.sharedInstance().outputVolume
        if value > 0.001 { lastVolume = value; return }
        guard attempt < 4 else { lastVolume = 0; return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.syncBaseline(attempt: attempt + 1)
        }
    }

    private func volumeChanged(_ value: Float) {
        let previous = lastVolume ?? value
        lastVolume = value
        let delta = value - previous
        guard abs(delta) > 0.0005 else { return }
        // 音乐模式下音量仍归原车，只把它当手势读，不拦不改；选择模式才当导航键。
        guard isSelecting else {
            guard isRunning, abs(delta) < 0.2 else { return }
            guard ignoreVolumeUntil.map({ Date() >= $0 }) ?? true else { return }
            musicVolumeStep(up: delta > 0, levelBefore: previous)
            return
        }
        if let until = ignoreVolumeUntil, Date() < until { return }

        // 锁定中：只有「明显偏离锁定值」的变化才是真的按了键。锁定值附近的变化都是我们
        // 写回去的，不能当按键，否则一次按键会被自己的还原动作再触发一次。
        if isFreezing, let target = pinnedVolume {
            guard abs(value - target) > Self.lockTolerance else { return }
            // 超过三档的跳变是路由切换 / 系统重置，不是按键：重新压回锁定值就行。
            guard abs(delta) < 0.2 else { holdLockVolume(); return }
            renewWindow()
            fire(delta > 0 ? .knobPrevious : .knobNext, delta > 0 ? "▲" : "▼")
            holdLockVolume()
            return
        }

        // 没开锁定：一格一格的变化当导航。
        guard abs(delta) < 0.2 else { return }
        renewWindow()
        fire(delta > 0 ? .knobPrevious : .knobNext, delta > 0 ? "▲" : "▼")
    }

    /// 音乐模式：认「▲▼▲▼」。普通调音量只留痕，不接管音量本身。
    /// 音量贴在端点时系统不产生事件，序列会缺第一下，所以端点处额外认 ▼▲▼ / ▲▼▲。
    private func musicVolumeStep(up: Bool, levelBefore: Float) {
        let now = Date()
        if let last = gestureSteps.last, now.timeIntervalSince(last.at) > Self.gestureGapMax {
            gestureSteps.removeAll()
        }
        // 同一方向连着来（长按连发）本身不是手势：以这一下重开一串。
        if let last = gestureSteps.last, last.up == up {
            gestureSteps.removeAll()
        }
        gestureSteps.append((now, up, levelBefore))
        if let first = gestureSteps.first, now.timeIntervalSince(first.at) > Self.gestureSpanMax {
            gestureSteps = [(now, up, levelBefore)]
        }
        if gestureSteps.count > 4 {
            gestureSteps.removeFirst(gestureSteps.count - 4)
        }

        let pattern = gestureSteps.map(\.up)
        let start = gestureSteps[0].levelBefore
        let matched: Bool
        if pattern == [true, false, true, false] {
            matched = true
        } else if pattern == [false, true, false], start >= Self.gestureEdge {
            matched = true // 已经顶在 100%，第一下 ▲ 没有事件
        } else if pattern == [true, false, true], start <= 1 - Self.gestureEdge {
            matched = true // 已经压到 0%，第一下 ▼ 没有事件
        } else {
            matched = false
        }
        guard matched else { return }

        let steps = gestureSteps.count
        let took = now.timeIntervalSince(gestureSteps[0].at)
        gestureSteps.removeAll()
        // 手势本身把音量挪了几格：先还回起点再进选择模式，「进来前的音量」才记得对。
        if let now = lastVolume, abs(start - now) > 0.004 {
            ignoreVolumeUntil = Date().addingTimeInterval(0.35)
            writeVolume(start)
        }
        enterSelection(reason: String(format: "▲▼▲▼（%d 下，%.2f 秒）", steps, took))
    }

    // MARK: 媒体键

    /// 音乐模式下这套基本收不到（本机不是「正在播放」）；只有「全程占用」时才是 SET 主通道。
    private func registerBaseCommands() {
        guard baseTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        bind(center.togglePlayPauseCommand, into: &baseTargets) { $0.click("SET") }
        bind(center.playCommand, into: &baseTargets) { $0.click("SET 播放") }
        bind(center.pauseCommand, into: &baseTargets) { $0.click("SET 暂停") }
    }

    private func unregisterBaseCommands() {
        release(&baseTargets)
    }

    /// 选择模式才接上下键：长按的「上一曲 / 下一曲」也一并接管，避免顺手切歌。
    private func registerSelectionCommands() {
        guard selectionTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        bind(center.nextTrackCommand, into: &selectionTargets) { $0.fire(.knobNext, "长按 ▼") }
        bind(center.previousTrackCommand, into: &selectionTargets) { $0.fire(.knobPrevious, "长按 ▲") }
        bind(center.stopCommand, into: &selectionTargets) { $0.fire(.back, "SET 停止") }
        bind(center.seekForwardCommand, into: &selectionTargets) { $0.unmapped("SET 快进") }
        bind(center.seekBackwardCommand, into: &selectionTargets) { $0.unmapped("SET 快退") }
        bind(center.skipForwardCommand, into: &selectionTargets) { $0.unmapped("SET 跳转+") }
        bind(center.skipBackwardCommand, into: &selectionTargets) { $0.unmapped("SET 跳转-") }
        bind(center.changePlaybackPositionCommand, into: &selectionTargets) { $0.unmapped("SET 拖动") }
    }

    private func unregisterSelectionCommands() {
        release(&selectionTargets)
    }

    private func bind(_ command: MPRemoteCommand, into list: inout [(command: MPRemoteCommand, token: Any)],
                      _ action: @escaping (HandlebarInput) -> Void) {
        command.isEnabled = true
        let token = command.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            DispatchQueue.main.async { action(self) }
            return .success
        }
        list.append((command, token))
    }

    private func release(_ list: inout [(command: MPRemoteCommand, token: Any)]) {
        for target in list {
            target.command.removeTarget(target.token)
            target.command.isEnabled = false
        }
        list.removeAll()
    }

    private func observeKeyboard() {
        let center = NotificationCenter.default
        keyboardObservers = [
            center.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] _ in
                self?.attachKeyboard()
            },
            center.addObserver(forName: .GCKeyboardDidDisconnect, object: nil, queue: .main) { _ in }
        ]
        attachKeyboard()
    }

    private func attachKeyboard() {
        GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = { [weak self] _, _, key, pressed in
            guard pressed else { return }
            DispatchQueue.main.async {
                guard let self, self.isSelecting else { return }
                let control: CarPlayControl
                switch key {
                case .upArrow, .leftArrow: control = .knobPrevious
                case .downArrow, .rightArrow: control = .knobNext
                case .returnOrEnter, .spacebar: control = .select
                case .escape: control = .back
                case .keyH: control = .home
                default: return
                }
                self.fire(control, "HID 按键")
            }
        }
    }

    // MARK: 动作

    /// SET 的单击、双击、三击。单击要等一个判定窗口才发出，双击、三击才不会误触。
    private func click(_ detail: String) {
        let now = Date()
        // 个别固件一次按下会连发 play + pause，80 ms 内的第二条忽略掉。
        if let last = lastClickAt, now.timeIntervalSince(last) < 0.08 { return }
        lastClickAt = now
        // 头三次把 SET 到达本身写进日志：没这行说明这个状态下根本收不到媒体键。
        let arrivals = note("SET 到达")
        if arrivals <= 3 {
            onLog?("车把按键：收到 \(detail)（第 \(arrivals) 次，\(isSelecting ? "选择模式" : "音乐模式")）")
        }
        if isSelecting { renewWindow() }
        clickCount += 1
        clickCommit?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.commitClicks(detail) }
        clickCommit = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.clickWindow, execute: work)
    }

    private func commitClicks(_ detail: String) {
        let n = clickCount
        clickCount = 0
        clickCommit = nil
        if isSelecting {
            switch n {
            case 1: fire(.select, "SET 单击")
            case 2: fire(.home, "SET 双击")
            default: exitSelection(reason: n == 3 ? "SET 三击" : "SET \(n) 击")
            }
        } else {
            switch n {
            case 1: note("SET 单击")
            case 2: enterSelection(reason: "SET 双击")
            default: fire(.home, "SET \(n) 击")
            }
        }
    }

    private func resetClicks() {
        clickCommit?.cancel()
        clickCommit = nil
        clickCount = 0
        lastClickAt = nil
    }

    private func fire(_ control: CarPlayControl, _ detail: String) {
        let count = note(detail)
        onControl?(control)
        if count <= 5 || count % 10 == 0 {
            onLog?("车把按键：\(detail) → \(control.title)（第 \(count) 次，\(isSelecting ? "选择模式" : "音乐模式")）")
        }
    }

    @discardableResult
    private func note(_ detail: String) -> Int {
        counts[detail, default: 0] += 1
        return counts[detail] ?? 0
    }

    /// 收到了但还没想好怎么用的媒体键：先记日志，方便按实际按键补映射。
    private func unmapped(_ detail: String) {
        let count = note(detail)
        if count <= 5 {
            onLog?("车把按键：收到 \(detail)（第 \(count) 次，暂未映射）")
        }
    }
}
