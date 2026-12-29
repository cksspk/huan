import AppKit
import Combine
import Foundation

protocol AudioRelayControlling: AnyObject, Sendable {
    func discover() throws -> RelayDiscovery
    func outputBundleIDs() -> Set<String>
    /// Deliver failures after tearing down the failed pipeline and restoring direct output.
    func start(onFailure: @escaping @Sendable (Error) -> Void) throws -> RelayDiscovery
    @discardableResult func stop() -> Error?
    func metrics() -> RelayMetrics
    func healthFailure() -> Error?
}

extension AudioRelayCoordinator: AudioRelayControlling {}

/// 高频刷新的电平数据单独发布，避免每次跳动都重画菜单栏图标。
@MainActor
final class RelayMeters: ObservableObject {
    @Published fileprivate(set) var level: CGFloat = 0
    @Published fileprivate(set) var bufferedMilliseconds: Double = 0
    @Published fileprivate(set) var droppedFrameCount: UInt64 = 0

    fileprivate func reset() {
        level = 0
        bufferedMilliseconds = 0
        droppedFrameCount = 0
    }
}

@MainActor
final class RelayViewModel: ObservableObject {
    enum CheckState {
        case ready
        case warning
        case unavailable
    }

    struct Message: Equatable {
        enum Kind {
            case info
            case warning
            case error
        }

        let kind: Kind
        let text: String
    }

    let meters = RelayMeters()
    /// 通道已接入但持续静音。只影响显示，转播保持运行，来声即恢复。
    @Published private(set) var isIdle = false
    /// 当前版本是否收到过声音。更新后可能要重新授权，而没有授权时收到的也是静音，
    /// 与暂停无法区分，所以只在从未收到声音时提示检查权限。
    @Published private(set) var hasHeardSignal = AppPreferences.store.string(forKey: "heardSignalBuild") == buildID
    static let buildID = ["CFBundleShortVersionString", "CFBundleVersion"]
        .compactMap { Bundle.main.object(forInfoDictionaryKey: $0) as? String }.joined(separator: "-")
    var suggestsPermission: Bool { isRelaying && isIdle && !hasHeardSignal }
    var idleDelay: TimeInterval = 3
    private var switchTarget: String?
    private var restartAfterRefresh = false
    private static let silencePeak: Float = 0.0001 // -80 dBFS
    private var lastSignal = Date()
    @Published var autoStart = AppPreferences.store.object(forKey: "autoStart") == nil || AppPreferences.store.bool(forKey: "autoStart") {
        didSet {
            AppPreferences.store.set(autoStart, forKey: "autoStart")
            autoPaused = false
            attempts = 0
            retryAfter = .distantPast
        }
    }
    @Published private(set) var streamLabel = ""
    @Published private(set) var sourceState: CheckState = .warning
    @Published private(set) var outputDetail = "检测中…"
    /// 最近一次错误的技术细节。
    @Published private(set) var errorDetail: String?
    @Published private(set) var outputState: CheckState = .warning
    @Published private(set) var message: Message?
    @Published private(set) var isRelaying = false
    @Published private(set) var isBusy = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var operationLabel = "启动中…"

    private let coordinator: any AudioRelayControlling
    private let startupQueue = DispatchQueue(
        label: "local.universal.SpatialRelay.startup",
        qos: .userInitiated
    )
    private var discovery: RelayDiscovery?
    private var meterTimer: Timer?
    private var healthTick = 0
    private var relaySessionID: UUID?
    private var discoveryOperationID: UUID?
    private var pollIsRunning = false
    private var terminationCleanupIsRunning = false
    private var terminationCompletions: [() -> Void] = []
    private(set) var isReadyToTerminate = false

    init(coordinator: any AudioRelayControlling = AudioRelayCoordinator()) {
        self.coordinator = coordinator
    }

    deinit {
        MainActor.assumeIsolated {
            meterTimer?.invalidate()
        }
        let coordinator = coordinator
        startupQueue.async {
            _ = coordinator.stop()
        }
    }

    var canToggleRelay: Bool {
        if isRelaying { return !isBusy }
        return !isBusy && !isRefreshing && !terminationCleanupIsRunning && !isReadyToTerminate &&
            discovery?.outputDevice != nil &&
            !(discovery?.sourceProcesses.isEmpty ?? true)
    }

    var outputSymbolName: String {
        discovery?.outputDevice?.isLikelySpatialAudioHeadphones == true
            ? "headphones" : "speaker.wave.2"
    }

    var showsErrorIcon: Bool { !isBusy && !isRelaying && message?.kind == .error }

    /// 中转时人像实心，停止时空心。
    var menuBarImageName: String { isRelaying ? "MenuBarOn" : "MenuBarOff" }

    var menuBarStatusText: String {
        if isBusy { return "切换中" }
        if isRelaying { return isIdle ? "等待播放" : "正在中转" }
        if message?.kind == .error { return "异常" }
        return "已停止"
    }

    @Published private(set) var selectedID = SourceProcessMatcher.selected
    static let autoTitle = "自动（汽水音乐、Spotify）"
    private static let baseSources = [
        SourceProcessMatcher.automatic: autoTitle,
        "com.soda.music": "汽水音乐",
        "com.spotify.client": "Spotify"
    ]
    @Published private(set) var sources = RelayViewModel.baseSources
    /// 播放器以外的来源：正在出声的应用，以及当前选中的应用。
    var otherSourceIDs: [String] {
        sources.keys.filter { Self.baseSources[$0] == nil }.sorted {
            (sources[$0] ?? $0).localizedStandardCompare(sources[$1] ?? $1) == .orderedAscending
        }
    }
    var followsMusic: Bool { selectedID == SourceProcessMatcher.automatic }
    var selectedName: String { sources[selectedID] ?? selectedID }
    /// 面板上的来源文字。自动模式转播时显示实际在播的播放器。
    var sourceSummary: String {
        guard followsMusic else { return selectedName }
        return isRelaying && !isIdle && ["汽水音乐", "Spotify"].contains(streamLabel) ? streamLabel : "自动"
    }
    func selectSource(_ id: String) {
        guard !isBusy, !isRefreshing, id != selectedID, sources[id] != nil else { return }
        if isRelaying {
            // 先完整释放旧通道，再切换并重新接入。
            switchTarget = id
            stopRelay()
        } else {
            applySource(id)
        }
    }
    private func applySource(_ id: String) {
        AppPreferences.store.set(id, forKey: "sourceModeV2")
        attempts = 0
        retryAfter = .distantPast
        autoPaused = false
        selectedID = id
        discovery = nil
        refresh()
    }
    func refresh(preservingError: Bool = false) {
        guard !isRelaying, !isBusy, !isRefreshing, !isReadyToTerminate else { return }
        updateSources()
        refreshRoute(preservingError: preservingError)
    }

    /// 中转时也可以调用，只读取列表，不影响音频通道。
    func updateSources() {
        let coordinator = coordinator
        startupQueue.async { [weak self] in
            let audible = coordinator.outputBundleIDs()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let apps = NSWorkspace.shared.runningApplications
                    .filter { $0.activationPolicy == .regular }
                    .compactMap { app in app.bundleIdentifier.map { ($0, app.localizedName ?? $0) } }
                let list = Self.sourceList(apps: apps, audible: audible, selected: self.selectedID)
                if self.sources != list { self.sources = list }
            }
        }
    }

    static func sourceList(apps: [(id: String, name: String)], audible: Set<String>, selected: String) -> [String: String] {
        var list = baseSources
        for app in apps where list[app.id] == nil && app.id != Bundle.main.bundleIdentifier {
            let isAudible = audible.contains {
                SourceProcessMatcher.matches(bundleIdentifier: $0, applicationName: "", target: app.id)
            }
            if isAudible || app.id == selected { list[app.id] = app.name }
        }
        if list[selected] == nil {
            list[selected] = NSWorkspace.shared.urlForApplication(withBundleIdentifier: selected)?
                .deletingPathExtension().lastPathComponent ?? selected
        }
        return list
    }

    @Published private(set) var autoPaused = false
    private var watching: AnyCancellable?
    private var attempts = 0
    private var retryAfter = Date.distantPast
    private var checking = false

    func watchHeadphones() {
        watching = Timer.publish(every: 2, tolerance: 0.25, on: .main, in: .common)
            .autoconnect().sink { [weak self] _ in self?.autoCheck() }
        refresh()
    }

    func autoCheck() {
        guard !isRelaying, !isBusy, !isRefreshing, !checking, !terminationCleanupIsRunning, !isReadyToTerminate else { return }
        checking = true
        let target = selectedID
        let coordinator = coordinator
        startupQueue.async { [weak self] in
            let route = try? coordinator.discover()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.checking = false
                guard self.selectedID == target, !self.isBusy, !self.isRelaying, !self.isRefreshing,
                      !self.terminationCleanupIsRunning, !self.isReadyToTerminate, let route else { return }
                self.discovery = route
                self.apply(route)
                guard let output = route.outputDevice, output.isLikelySpatialAudioHeadphones else {
                    if self.attempts == 0 && self.message?.kind == .error { self.message = nil }
                    self.autoPaused = false
                    self.attempts = 0
                    self.retryAfter = .distantPast
                    return
                }
                guard self.autoStart, !self.autoPaused, route.sourceProcesses.contains(where: { $0.isRunningOutput }),
                      self.attempts < 3, Date() >= self.retryAfter else { return }
                self.attempts += 1
                self.retryAfter = Date().addingTimeInterval(8)
                self.startRelay(automatic: true)
            }
        }
    }

    func toggleRelay() {
        guard canToggleRelay else { return }
        if isRelaying {
            autoPaused = discovery?.outputDevice?.isLikelySpatialAudioHeadphones == true
            stopRelay()
        } else {
            autoPaused = false
            startRelay()
        }
    }

    func openSource() {
        guard !isBusy, !isRelaying, !isReadyToTerminate else { return }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: selectedID) else {
            message = Message(kind: .error, text: "应用未安装")
            return
        }

        NSWorkspace.shared.openApplication(at: url, configuration: .init()) { [weak self] _, error in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.isRelaying, !self.isBusy, !self.isReadyToTerminate else { return }
                    if let error {
                        self.message = self.errorMessage(error)
                    } else {
                        self.refresh()
                        // 所选应用 may register its audio process after launch completes.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                            self?.refresh(preservingError: true)
                        }
                    }
                }
            }
        }
    }

    func prepareForTermination(completion: @escaping () -> Void) {
        if isReadyToTerminate {
            completion()
            return
        }

        terminationCompletions.append(completion)
        guard !terminationCleanupIsRunning else { return }
        terminationCleanupIsRunning = true

        relaySessionID = nil
        discoveryOperationID = nil
        isRefreshing = false
        meterTimer?.invalidate()
        meterTimer = nil
        isRelaying = false
        isBusy = true
        operationLabel = "退出中…"
        meters.reset()

        // The serial startup queue gives cleanup strict ordering after a tap
        // creation that may still be waiting for the privacy prompt. AppKit's
        // terminate-later reply keeps the process alive, while leaving the main
        // actor and menu responsive until 所选应用 has been safely unmuted.
        let coordinator = coordinator
        startupQueue.async { [weak self] in
            _ = coordinator.stop()
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isBusy = false
                    self.isReadyToTerminate = true
                    self.terminationCleanupIsRunning = false
                    let completions = self.terminationCompletions
                    self.terminationCompletions.removeAll()
                    completions.forEach { $0() }
                }
            }
        }
    }

    func quitApplication() {
        NSApplication.shared.terminate(nil)
    }

    private func startRelay(automatic: Bool = false) {
        isBusy = true
        operationLabel = "启动中…"
        message = nil
        let operationID = UUID()
        relaySessionID = operationID
        let coordinator = coordinator

        // Tap creation can wait for Core Audio or a privacy prompt. Keep it off
        // the main actor so the window and progress indicator stay responsive.
        startupQueue.async { [weak self] in
            let result: Result<RelayDiscovery, Error>
            do {
                if automatic {
                    guard try coordinator.discover().outputDevice?.isLikelySpatialAudioHeadphones == true else { throw RelayError.noOutputDevice }
                }
                let discovery = try coordinator.start { [weak self] error in
                    Task { @MainActor in
                        self?.handlePipelineFailure(error, sessionID: operationID)
                    }
                }
                result = .success(discovery)
            } catch {
                result = .failure(coordinator.stop() ?? error)
            }

            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.completeStart(result, operationID: operationID)
                }
            }
        }
    }

    private func completeStart(
        _ result: Result<RelayDiscovery, Error>,
        operationID: UUID
    ) {
        guard relaySessionID == operationID else { return }
        isBusy = false

        switch result {
        case .success(let discovery):
            self.discovery = discovery
            apply(discovery)
            streamLabel = ""
            lastSignal = Date()
            isIdle = false
            isRelaying = true
            attempts = 0
            errorDetail = nil
            retryAfter = .distantPast
            if let output = discovery.outputDevice, !output.isLikelySpatialAudioHeadphones {
                message = Message(
                    kind: .warning,
                    text: "未识别到空间音频耳机"
                )
            } else {
                message = nil
            }
            if followsMusic {
                let attached = SourceProcessMatcher.players.filter { target in
                    discovery.sourceProcesses.contains { SourceProcessMatcher.matches(bundleIdentifier: $0.bundleIdentifier, applicationName: $0.applicationName, target: target) }
                }
                AppPreferences.store.set(attached, forKey:"lastAttachedMusicApps")
            }
            startMetering()
        case .failure(let error):
            relaySessionID = nil
            isRelaying = false
            message = errorMessage(error)
        }
    }

    private func stopRelay() {
        relaySessionID = nil
        isBusy = true
        operationLabel = "停止中…"
        meterTimer?.invalidate()
        meterTimer = nil
        let coordinator = coordinator
        startupQueue.async { [weak self] in
            let cleanupFailure = coordinator.stop()
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.terminationCleanupIsRunning, !self.isReadyToTerminate else { return }
                    self.isRelaying = false
                    self.meters.reset()
                    self.isBusy = false
                    self.message = cleanupFailure.map { self.errorMessage($0) }
                    if let target = self.switchTarget {
                        self.switchTarget = nil
                        self.restartAfterRefresh = cleanupFailure == nil
                        self.applySource(target)
                    } else {
                        self.refreshRoute(preservingError: true)
                    }
                }
            }
        }
    }

    func openPrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else { return }
        NSWorkspace.shared.open(url)
    }

    private func handlePipelineFailure(_ error: Error, sessionID: UUID) {
        guard relaySessionID == sessionID, !terminationCleanupIsRunning else { return }
        let reattach = followsMusic && Self.isSourceReplaced(error)
        retryAfter = Date().addingTimeInterval(reattach ? 0 : 2)
        relaySessionID = nil
        meterTimer?.invalidate()
        meterTimer = nil
        isRelaying = false
        isBusy = false
        meters.reset()
        message = reattach ? nil : errorMessage(error)
        refreshRoute(preservingError: true)
        if reattach {
            DispatchQueue.main.asyncAfter(deadline: .now()+0.3) { [weak self] in self?.autoCheck() }
        }
    }

    private func startMetering() {
        meterTimer?.invalidate()
        healthTick = 0
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pollPipeline()
            }
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    private func pollPipeline() {
        guard isRelaying, !isBusy, !pollIsRunning, let sessionID = relaySessionID else { return }
        pollIsRunning = true
        healthTick += 1
        let shouldCheckHealth = healthTick >= 8
        if shouldCheckHealth { healthTick = 0 }
        let coordinator = coordinator
        startupQueue.async { [weak self] in
            let metrics = coordinator.metrics()
            let failure = shouldCheckHealth ? coordinator.healthFailure() : nil
            let reportedFailure = failure.map { coordinator.stop() ?? $0 }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pollIsRunning = false
                    guard self.relaySessionID == sessionID, !self.isBusy else { return }
                    if let reportedFailure {
                        self.handlePipelineFailure(reportedFailure, sessionID: sessionID)
                        return
                    }
                    let peak = metrics.peakLevel.isFinite ? max(0, min(1, metrics.peakLevel)) : 0
                    if peak > Self.silencePeak {
                        self.lastSignal = Date()
                        if !self.hasHeardSignal {
                            self.hasHeardSignal = true
                            AppPreferences.store.set(Self.buildID, forKey: "heardSignalBuild")
                        }
                    }
                    let idle = Date().timeIntervalSince(self.lastSignal) >= self.idleDelay
                    if self.isIdle != idle { self.isIdle = idle }
                    let label = metrics.streamLabel
                    if self.streamLabel != label { self.streamLabel = label }
                    self.meters.level = max(CGFloat(pow(peak, 0.45)), self.meters.level * 0.72)
                    self.meters.bufferedMilliseconds = metrics.bufferedMilliseconds.isFinite
                        ? max(0, metrics.bufferedMilliseconds) : 0
                    self.meters.droppedFrameCount = metrics.droppedFrameCount
                }
            }
        }
    }

    private func apply(_ discovery: RelayDiscovery) {
        if discovery.sourceProcesses.isEmpty {
            sourceState = .unavailable
        } else {
            let activeCount = discovery.sourceProcesses.filter(\.isRunningOutput).count
            sourceState = activeCount > 0 ? .ready : .warning
        }

        if let output = discovery.outputDevice {
            outputDetail = output.name
            outputState = output.isLikelySpatialAudioHeadphones ? .ready : .warning
        } else {
            outputDetail = "无"
            outputState = .unavailable
        }

        guard message == nil || message?.kind != .error else { return }

        #if !arch(arm64)
        message = Message(kind: .error, text: RelayError.unsupportedMac.localizedDescription)
        #else
        if discovery.sourceProcesses.isEmpty {
            message = Message(kind: .warning, text: "未检测到播放")
        } else if discovery.outputDevice == nil {
            message = Message(kind: .warning, text: "无输出设备")
        } else if let output = discovery.outputDevice, !output.isLikelySpatialAudioHeadphones {
            message = Message(kind: .warning, text: "未识别到空间音频耳机")
        } else if !isRelaying {
            message = nil
        }
        #endif
    }

    private func refreshRoute(preservingError: Bool) {
        let operationID = UUID()
        discoveryOperationID = operationID
        isRefreshing = true
        let coordinator = coordinator
        startupQueue.async { [weak self] in
            let result = Result { try coordinator.discover() }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.discoveryOperationID == operationID else { return }
                    self.discoveryOperationID = nil
                    self.isRefreshing = false
                    let savedError = preservingError && self.message?.kind == .error ? self.message : nil
                    switch result {
                    case .success(let discovery):
                        self.discovery = discovery
                        self.message = savedError
                        self.apply(discovery)
                    case .failure(let error):
                        self.discovery = nil
                        self.sourceState = .unavailable
                        self.outputDetail = "检测失败"
                        self.outputState = .unavailable
                        self.message = self.errorMessage(error)
                    }
                    if let savedError { self.message = savedError }
                    if self.restartAfterRefresh {
                        self.restartAfterRefresh = false
                        if self.canToggleRelay { self.startRelay() }
                    }
                }
            }
        }
    }

    private static func isSourceReplaced(_ error: Error) -> Bool {
        if case RelayError.sourceReplaced = error { return true }
        return false
    }

    private func errorMessage(_ error: Error) -> Message {
        let relayError = error as? RelayError
        let detail = relayError.map(\.technicalDetail) ?? error.localizedDescription
        errorDetail = detail
        let denied = ["permission", "denied", "operation not permitted", "'perm'", "560492391", "!hog"]
            .contains { detail?.localizedCaseInsensitiveContains($0) == true }
        if denied { return Message(kind: .error, text: "未开启录音权限") }
        return Message(kind: .error, text: relayError?.errorDescription ?? "音频系统错误")
    }
}
