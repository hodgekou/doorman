import AppKit
import Combine
import DoormanCore

enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case overview
    case devices
    case detection
    case permissions
    case diagnostics
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return L("概览")
        case .devices: return L("随身设备")
        case .detection: return L("离开检测")
        case .permissions: return L("通用")
        case .diagnostics: return L("诊断与实验")
        case .about: return L("关于")
        }
    }

    var symbol: String {
        switch self {
        case .overview: return "house"
        case .devices: return "applewatch"
        case .detection: return "figure.walk"
        case .permissions: return "gearshape"
        case .diagnostics: return "stethoscope"
        case .about: return "info.circle"
        }
    }
}

/// 信号图上的一个点：每秒一个。raw 为 nil 表示这一秒没有样本。
struct SignalPoint: Identifiable {
    let id: Int
    let date: Date
    let raw: Int?
    let estimate: Int?
    /// 断线分段：中间有空档时换一段，折线不跨空档连接
    let segment: Int
}

enum SystemSettingsPane {
    case bluetooth
    case notifications
    case accessibility
    case loginItems

    var url: URL? {
        switch self {
        case .bluetooth: return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth")
        case .notifications: return URL(string: "x-apple.systempreferences:com.apple.preference.notifications")
        case .accessibility: return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        case .loginItems: return URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
        }
    }
}

/// 把三层状态接到系统上：
/// ① PresenceMachine（在场）→ LockGate（活动守卫）→ ② 执行前复核 + LockMethod → ③ SessionObserver（会话）
/// 所有逻辑都在主线程同步执行。
@MainActor
final class AppModel: ObservableObject {
    @MainActor
    struct Dependencies {
        var scanner: any ScannerControlling
        var sessionObserver: any SessionObserving
        var overlay: any WarningPresenting
        var notifier: any Notifying
        var makeLockMethod: @MainActor (LockMethodKind) -> any LockMethod
        var now: @MainActor () -> Instant
        var date: @MainActor () -> Date
        var lastInputAt: @MainActor (Instant) -> Instant?
        var secondsSinceLastInput: @MainActor () -> Double?
        var bluetoothPermission: @MainActor () -> PermissionStatus
        var accessibilityTrusted: @MainActor () -> Bool
        var loginItemEnabled: @MainActor () -> Bool
        var saveSettings: @MainActor (AppSettings) -> Void
        var saveLog: @MainActor (LockLog) -> Void
        var notificationCenter: NotificationCenter
        var isWindowVisible: @MainActor (NSWindow) -> Bool
        var starRepository: @Sendable () async -> Bool = { await GitHubStarrer.starCurrentRepository() }
        var openExternalURL: @MainActor (String) -> Void = { ExternalLink.open($0) }
        var starNoticeDuration: Duration? = .seconds(5)
        var makeUpdater: @MainActor () -> AppUpdater = { AppUpdater() }

        static func live(logStore: LogStore) -> Dependencies {
            Dependencies(
                scanner: Scanner(),
                sessionObserver: SessionObserver(),
                overlay: WarningOverlay(),
                notifier: Notifier(),
                makeLockMethod: { LockMethods.make($0) },
                now: { .now },
                date: { Date() },
                lastInputAt: { IdleClock.lastInputAt(now: $0) },
                secondsSinceLastInput: { IdleClock.secondsSinceLastInput() },
                bluetoothPermission: { Scanner.permission },
                accessibilityTrusted: { AXIsProcessTrusted() },
                loginItemEnabled: { LoginItem.isEnabled },
                saveSettings: { $0.save() },
                saveLog: { logStore.save($0) },
                notificationCenter: .default,
                isWindowVisible: { $0.isVisible && $0.occlusionState.contains(.visible) },
                starRepository: { await GitHubStarrer.starCurrentRepository() },
                openExternalURL: { ExternalLink.open($0) },
                starNoticeDuration: .seconds(5),
                makeUpdater: { AppUpdater() }
            )
        }
    }

    @Published var settings: AppSettings {
        didSet {
            guard !isNormalizingSettings else { return }
            let normalized = settings.normalized()
            if normalized != settings {
                isNormalizingSettings = true
                defer { isNormalizingSettings = false }
                settings = normalized
            }
            if settings != oldValue {
                applySettings(old: oldValue)
            }
        }
    }

    @Published var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != oldValue else { return }
            if let error = LoginItem.setEnabled(launchAtLogin) {
                loginItemError = error
                launchAtLogin = LoginItem.isEnabled
            } else {
                loginItemError = nil
            }
        }
    }

    @Published private(set) var loginItemError: String?
    @Published private(set) var presence: Presence
    @Published private(set) var productState: ProductState = .notReady(.noDeviceBound)
    @Published private(set) var gatePhase: LockGate.Phase = .closed
    @Published private(set) var attempt: LockAttemptStatus = .idle
    @Published private(set) var session: SessionState = .unknown
    @Published private(set) var lastRaw: Int?
    @Published private(set) var estimate: Int?
    @Published private(set) var idleSeconds: Double?
    @Published private(set) var paused = false
    @Published private(set) var autoLockCalls = 0
    @Published private(set) var discovered: [DiscoveredDevice] = []
    @Published private(set) var log: LockLog
    @Published private(set) var bluetooth: BluetoothAvailability = .unknown
    @Published private(set) var lastLockSummary = "—"
    @Published private(set) var lockMethodCanLock = false
    @Published var settingsSection: SettingsSection? = .overview
    @Published private(set) var pausedUntil: Date?
    @Published private(set) var lastLockDate: Date?
    @Published private(set) var lastLockLatency: Double?
    @Published private(set) var signalHistory: [SignalPoint] = []
    @Published private(set) var bluetoothPermission: PermissionStatus = .notDetermined
    @Published private(set) var notificationPermission: PermissionStatus = .notDetermined
    @Published private(set) var accessibilityPermission: PermissionStatus = .notNeeded
    @Published private(set) var isStarringSelf = false
    @Published private(set) var starSuccessNoticeVisible = false

    var starredSelf: Bool { settings.starredSelf }

    private var pendingRaw: Int?
    private var signalSegment = 0
    private var signalGapPending = false
    private var signalCounter = 0
    private var tickCount = 0
    private let signalHistoryLength = 120
    /// 信号历史一直在这里累积；只有界面可见时才同步到 @Published 的 signalHistory。
    private var signalBuffer: [SignalPoint] = []
    private let windowTracker: InterfaceWindowTracker
    private let signalGapThreshold: Duration = .seconds(3)

    private let dependencies: Dependencies
    private var presenceMachine: PresenceMachine
    private var gate: LockGate
    private var tracker: LockAttemptTracker
    private var lockMethod: any LockMethod
    let updater: AppUpdater
    private var updaterCancellable: AnyCancellable?
    private let scanner: any ScannerControlling
    private let sessionObserver: any SessionObserving
    private let overlay: any WarningPresenting
    private let notifier: any Notifying
    private var timer: Timer?
    private var starNoticeTask: Task<Void, Never>?
    private var departureAt: Instant?
    private var lastObservedLockAt: Date?
    private var discoveryClients = 0
    private var discoveryActive: Bool { discoveryClients > 0 }
    /// 当前登录会话是否在前台；快速切换到其他用户时为 false
    private var sessionActive = true
    /// 系统是否处于睡眠期间；收到 willSleep 即冻结检测与采样，直到 didWake 恢复
    private var isSleeping = false
    /// 防止 settings.didSet 写回归一化值时重入触发 applySettings
    private var isNormalizingSettings = false
    /// 当前这次蓝牙不可用是否已向用户发过提示通知，与在场状态解耦。
    private var notifiedBluetoothIssue: MonitorIssue?
    /// 截图模式下为 false：示例数据不写入用户设置
    private var persistenceEnabled = true

    /// 供测试检验当前在场状态机的 epoch 与窗口注册数量。
    var monitoringEpoch: Int { presenceMachine.epoch }
    var registeredInterfaceWindowCount: Int { windowTracker.registeredCount }

    convenience init() {
        let loaded = AppSettings.load()
        let logStore = LogStore()
        self.init(
            initialSettings: loaded,
            initialLog: logStore.load(),
            dependencies: .live(logStore: logStore),
            autoStart: true
        )
    }

    init(
        initialSettings: AppSettings,
        initialLog: LockLog = LockLog(),
        dependencies: Dependencies,
        autoStart: Bool = false
    ) {
        let normalized = initialSettings.normalized()
        self.dependencies = dependencies
        self.scanner = dependencies.scanner
        self.sessionObserver = dependencies.sessionObserver
        self.overlay = dependencies.overlay
        self.notifier = dependencies.notifier
        self.updater = dependencies.makeUpdater()
        self.windowTracker = InterfaceWindowTracker(
            center: dependencies.notificationCenter,
            isVisible: dependencies.isWindowVisible
        )

        L10n.current = normalized.language.resolved
        let config = normalized.config
        let now = dependencies.now()
        settings = normalized
        launchAtLogin = dependencies.loginItemEnabled()
        bluetoothPermission = dependencies.bluetoothPermission()
        presenceMachine = PresenceMachine(config: config, now: now)
        gate = LockGate(config: config)
        tracker = LockAttemptTracker(confirmTimeout: config.confirmTimeout)
        lockMethod = dependencies.makeLockMethod(normalized.lockMethod)
        presence = presenceMachine.state
        log = initialLog
        wire()
        if autoStart {
            start()
        } else {
            configureScanner()
            publish()
        }
    }

    // MARK: - 监控状态判定

    /// 当前是否处于活跃监控环境（未暂停、当前会话在前台、系统未睡眠）。
    private var isMonitoringEnvironmentActive: Bool {
        !paused && sessionActive && !isSleeping
    }

    private var isSessionLocked: Bool {
        sessionObserver.state == .locked
    }

    /// 仅蓝牙关闭、未授权、不支持三种持续不可用状态会阻塞监控。
    private var unavailableBluetoothIssue: MonitorIssue? {
        switch bluetooth {
        case .poweredOff: return .bluetoothOff
        case .unauthorized: return .bluetoothUnauthorized
        case .unsupported: return .bluetoothUnsupported
        case .unknown, .poweredOn, .resetting: return nil
        }
    }

    // MARK: - 用户操作

    /// 用户主动发起，不经过活动守卫。
    func lockNow() {
        guard lockMethod.canLock else {
            notifier.post(id: "manual", title: L("Doorman：无法自动锁屏"), body: L("当前锁屏方式不可用，请按 ⌃⌘Q 锁定。"))
            return
        }
        let round = LockRound(reason: .manual)
        let called = lockMethod.lock()
        tracker.begin(round, at: dependencies.now(), departureAt: nil)
        record(.manualLock, reason: .manual, note: lockMethod.kind.title)
        if !called {
            record(.lockCallFailed, reason: round.reason, note: L("锁屏调用返回失败，等待会话确认"))
        }
        publish()
    }

    func completeOnboarding() {
        settings.onboardingCompleted = true
    }

    func bind(_ device: DiscoveredDevice) {
        var s = settings
        s.boundDeviceID = device.id
        s.boundDeviceName = device.name
        s.deviceAlias = ""
        s.deviceKind = .auto
        settings = s
    }

    func unbind() {
        var s = settings
        s.boundDeviceID = nil
        s.boundDeviceName = nil
        settings = s
    }

    /// 设置窗口和首次引导都会打开设备列表，可能同时开着；按窗口计数，最后一个关掉时才停止发现。
    func startDiscovery() {
        discoveryClients += 1
        guard discoveryClients == 1 else { return }
        // 暂停、睡眠或会话切出期间不扫描、不连接；恢复时 restartMonitoring 会把扫描带起来
        if isMonitoringEnvironmentActive { scanner.start() }
        scanner.setDiscovery(true)
    }

    func stopDiscovery() {
        guard discoveryClients > 0 else { return }
        discoveryClients -= 1
        guard discoveryClients == 0 else { return }
        scanner.setDiscovery(false)
        if settings.boundDeviceID == nil || !isMonitoringEnvironmentActive { scanner.stop() }
    }

    func clearLog() {
        log.clear()
        dependencies.saveLog(log)
    }

    func requestAccessibility() {
        ShortcutLock.requestPermission()
    }

    // MARK: - GitHub Star

    /// 始终用系统默认浏览器打开当前项目仓库页。
    func openRepositoryInBrowser() {
        dependencies.openExternalURL(Product.current.repository)
    }

    /// 触发「给 Doorman 点个 Star」流程：
    /// - 已标记 `starredSelf`：直接用默认浏览器打开仓库页。
    /// - 未标记：优先尝试 `gh` 一键 Star；成功持久化 `starredSelf = true` 并给出温和感谢提示，
    ///   任意不可用情况静默降级到默认浏览器，不弹报错。
    func starOnGitHub(notifyOnSuccess: Bool = false) {
        if settings.starredSelf {
            openRepositoryInBrowser()
            return
        }
        guard !isStarringSelf else { return }
        isStarringSelf = true
        Task { @MainActor [weak self] in
            await self?.completeStarOnGitHub(notifyOnSuccess: notifyOnSuccess)
        }
    }

    @discardableResult
    func performStarOnGitHub(notifyOnSuccess: Bool = false) async -> Bool {
        if settings.starredSelf {
            openRepositoryInBrowser()
            return false
        }
        guard !isStarringSelf else { return false }
        isStarringSelf = true
        return await completeStarOnGitHub(notifyOnSuccess: notifyOnSuccess)
    }

    @discardableResult
    private func completeStarOnGitHub(notifyOnSuccess: Bool) async -> Bool {
        let succeeded = await dependencies.starRepository()
        isStarringSelf = false
        if succeeded {
            settings.starredSelf = true
            showStarSuccessNotice()
            if notifyOnSuccess {
                notifier.post(
                    id: "star-success",
                    title: Product.current.name,
                    body: L("感谢支持！已为 Doorman 点亮 Star")
                )
            }
            return true
        }
        openRepositoryInBrowser()
        return false
    }

    private func showStarSuccessNotice() {
        starNoticeTask?.cancel()
        starSuccessNoticeVisible = true
        guard let duration = dependencies.starNoticeDuration else { return }
        starNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.starSuccessNoticeVisible = false
        }
    }

    // MARK: - 权限

    /// 未请求过：创建 CBCentralManager 触发系统弹窗；已拒绝：打开系统设置。
    func requestBluetoothPermission() {
        if dependencies.bluetoothPermission() == .denied {
            openSystemSettings(.bluetooth)
        } else {
            scanner.start()
        }
        refreshPermissions()
    }

    func requestNotificationPermission() {
        if notificationPermission == .denied {
            openSystemSettings(.notifications)
        } else {
            notifier.requestAuthorization { [weak self] in self?.refreshPermissions() }
        }
    }

    func requestAccessibilityPermission() {
        ShortcutLock.requestPermission()
        openSystemSettings(.accessibility)
    }

    func openSystemSettings(_ pane: SystemSettingsPane) {
        if let url = pane.url { NSWorkspace.shared.open(url) }
    }

    /// 只在值变化时赋值：@Published 每次赋值都会触发界面刷新，重复刷新既浪费，
    /// 在布局过程中触发还会让 AppKit 抛出约束更新异常。
    func refreshPermissions() {
        updateIfChanged(\.bluetoothPermission, dependencies.bluetoothPermission())
        let accessibility: PermissionStatus =
            settings.lockMethod == .shortcut
            ? (dependencies.accessibilityTrusted() ? .granted : .notDetermined)
            : .notNeeded
        updateIfChanged(\.accessibilityPermission, accessibility)
        notifier.fetchPermission { [weak self] status in
            self?.updateIfChanged(\.notificationPermission, status)
        }
    }

    private func updateIfChanged<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<AppModel, T>, _ value: T) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    // MARK: - 启动与接线

    private func wire() {
        scanner.onSample = { [weak self] rssi, epoch in self?.receiveSample(rssi, epoch: epoch) }
        scanner.onAvailability = { [weak self] availability in self?.bluetoothChanged(availability) }
        scanner.onDiscoveredChange = { [weak self] list in self?.discovered = list }
        sessionObserver.onStateChange = { [weak self] state in self?.sessionChanged(state) }
        sessionObserver.onWillSleep = { [weak self] in self?.systemWillSleep() }
        sessionObserver.onDidWake = { [weak self] in self?.systemDidWake() }
        sessionObserver.onSessionResignActive = { [weak self] in self?.sessionResignActive() }
        sessionObserver.onSessionBecomeActive = { [weak self] in self?.sessionBecomeActive() }
        updaterCancellable = updater.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        updater.onUpdateReadyToPrompt = { [weak self] target in
            self?.notifier.post(
                id: "update-ready",
                title: L("Doorman %@ 已准备好安装", target.displayVersion),
                body: L("已在后台下载并校验完成。打开 Doorman 菜单确认后即可安装并重启。")
            )
        }
        updater.onUpdateAvailableToPrompt = { [weak self] target in
            self?.notifier.post(
                id: "update-available",
                title: L("发现 Doorman %@ 新版本", target.displayVersion),
                body: L("打开 Doorman 菜单或设置即可下载并确认安装。")
            )
        }
    }

    private func start() {
        // 调试截图模式：填充示例数据、渲染界面截图后退出，不启动蓝牙和计时器
        if let dir = ProcessInfo.processInfo.environment["DOORMAN_SNAPSHOT_DIR"] {
            persistenceEnabled = false
            Task { @MainActor [weak self] in
                guard let self else { return }
                SnapshotRenderer.renderAll(model: self, to: URL(fileURLWithPath: dir, isDirectory: true))
                exit(0)
            }
            return
        }
        updater.start()
        notifier.requestAuthorization()
        configureScanner()
        // 启动即创建 CBCentralManager：首次运行时系统会弹出蓝牙授权
        scanner.start()

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        refreshPermissions()
        publish()

        if !settings.onboardingCompleted {
            Task { @MainActor [weak self] in
                guard let self else { return }
                OnboardingWindowController.shared.show(model: self)
            }
        }
    }

    private func configureScanner() {
        scanner.mode = settings.samplingMode
        scanner.bind(settings.boundDeviceID)
        scanner.epoch = presenceMachine.epoch
    }

    private var isTimedPauseExpired: Bool {
        guard paused, let until = pausedUntil else { return false }
        return dependencies.date() >= until
    }

    // MARK: - 每秒一次

    func tick() {
        let now = dependencies.now()
        sessionObserver.poll()

        if !isSleeping, isTimedPauseExpired {
            resume()
        }

        let locked = isSessionLocked
        if locked {
            revokeActiveGateForLockedSession()
        }

        // 暂停、会话切出或睡眠期间扫描已停，冻结在场检测与活动守卫，不能把「没有样本」当成失联；
        // 蓝牙正在重置期间也不推进在场计时，避免短暂重置超时误报「唤醒后未找到设备」。
        if isMonitoringEnvironmentActive, settings.boundDeviceID != nil {
            if bluetooth != .resetting {
                handle(presenceMachine.onTick(at: now))
            }
            if !locked {
                if gate.isEndedByUser, presenceMachine.isStablyNear(at: now) {
                    gate.onStableNear()
                }
                handle(gate.onTick(at: now, lastInputAt: dependencies.lastInputAt(now)))
            }
        }

        if let outcome = tracker.onTick(at: now, session: sessionObserver.state) {
            handle(outcome)
        }
        overlay.update(now: now)
        recordSignalPoint(now: now)

        tickCount += 1
        if tickCount % 5 == 0 {
            refreshPermissions()
        } else {
            updateIfChanged(\.bluetoothPermission, dependencies.bluetoothPermission())
        }
        publish()
    }

    /// 信号图每秒一个点。采样计时器和这里的计时器各自每秒触发、并不同步，
    /// 某一秒恰好没收到新读数很正常；超过 signalGapThreshold 没有读数才算「无信号」并断线。
    private func recordSignalPoint(now: Instant) {
        let raw = pendingRaw
        pendingRaw = nil
        let fresh = presenceMachine.lastSampleAt.map { now - $0 <= signalGapThreshold } ?? false
        let estimate = fresh ? presenceMachine.estimate : nil
        if estimate == nil {
            signalGapPending = true
        } else if signalGapPending {
            signalGapPending = false
            signalSegment += 1
        }
        signalCounter += 1
        signalBuffer.append(
            SignalPoint(
                id: signalCounter,
                date: dependencies.date(),
                raw: raw,
                estimate: estimate,
                segment: signalSegment
            ))
        if signalBuffer.count > signalHistoryLength {
            signalBuffer.removeFirst(signalBuffer.count - signalHistoryLength)
        }
    }

    private func receiveSample(_ rssi: Int, epoch: Int) {
        guard isMonitoringEnvironmentActive, settings.boundDeviceID != nil else { return }
        let now = dependencies.now()
        let wasNear = presenceMachine.state == .near
        let effects = presenceMachine.onSample(rssi, at: now, epoch: epoch)
        if epoch == presenceMachine.epoch, rssi < 0, !presenceMachine.isSensorBlocked {
            pendingRaw = rssi
        }
        if wasNear, case .leaving(_) = presenceMachine.state {
            departureAt = now
        }
        handle(effects)
        publish()
    }

    // MARK: - ① 在场状态机的输出

    private func handle(_ effects: [PresenceEffect]) {
        for effect in effects {
            switch effect {
            case .lockWanted(let reason):
                if reason == .lost { departureAt = presenceMachine.lastSampleAt }
                requestAutoLock(reason)
            case .deviceReturned:
                departureAt = nil
                handle(gate.revoke(.deviceReturned))
            case .monitorNotReady(let issue):
                notifyNotReady(issue)
            }
        }
    }

    private func requestAutoLock(_ reason: LockReason) {
        guard settings.autoLockEnabled,
            isMonitoringEnvironmentActive,
            !isSessionLocked,
            !tracker.isPending
        else { return }
        gate.onLockWanted(reason)
    }

    private func revokeActiveGateForLockedSession() {
        switch gate.phase {
        case .holding, .warning:
            handle(gate.revoke(.sessionLocked))
            overlay.hide()
        case .closed, .released, .endedByUser:
            break
        }
    }

    // MARK: - 活动守卫的输出

    private func handle(_ effects: [GateEffect]) {
        for effect in effects {
            switch effect {
            case .showWarning(_, let until):
                overlay.show(until: until, total: settings.warningSeconds, deviceName: deviceName)
            case .hideWarning:
                overlay.hide()
            case .blockedByActivity(let round, let idle):
                record(
                    .blockedByActivity, reason: round.reason,
                    note: L("设备判定%1$@，但 %2$d 秒前有键鼠操作，未锁屏", round.reason.title, Int(idle.secondsValue)))
            case .cancelledByUser(let round):
                record(.warningCancelled, reason: round.reason, note: L("预警期间有键鼠输入，本轮结束"))
                notifySignalUnstable()
            case .revoked(let round, let why):
                record(.revoked, reason: round.reason, note: why.title)
            case .execute(let round, let warningStartedAt):
                executeLock(round, warningStartedAt: warningStartedAt)
            }
        }
    }

    /// ② 执行前复核 + 调用系统锁屏。
    /// 复核时现读键鼠空闲时长；复核与 lock() 在同一个同步调用里，中间不 await、不切线程。
    private func executeLock(_ round: LockRound, warningStartedAt: Instant) {
        sessionObserver.poll()
        let now = dependencies.now()
        let decision = ExecutionCheck.evaluate(
            round: round,
            currentRoundID: gate.currentRoundID,
            session: sessionObserver.state,
            lastInputAt: dependencies.lastInputAt(now),
            warningStartedAt: warningStartedAt
        )

        switch decision {
        case .proceed:
            if lockMethod.canLock {
                let called = lockMethod.lock()
                autoLockCalls += 1
                gate.finishExecution()
                tracker.begin(round, at: now, departureAt: departureAt)
                if !called {
                    record(.lockCallFailed, reason: round.reason, note: L("锁屏调用返回失败，等待会话确认"))
                }
            } else {
                gate.finishExecution()
                tracker.record(.reminded(round))
                record(.reminded, reason: round.reason)
                lastLockSummary = L("仅提醒")
                notifier.post(
                    id: "remind", title: L("Doorman：你好像离开了"),
                    body: L("这台 Mac 当前不支持自动锁屏，请按 ⌃⌘Q 锁定。"))
            }

        case .skipAlreadyLocked:
            gate.finishExecution()
            tracker.record(.skippedAlreadyLocked(round))
            record(.skippedAlreadyLocked, reason: round.reason, note: L("执行前会话已锁"))

        case .abort(let reason):
            tracker.record(.aborted(round, reason))
            if reason == .inputAfterWarning {
                gate.endByUser()
                notifySignalUnstable()
            } else {
                gate.finishExecution()
            }
            lastLockSummary = L("执行前放弃")
            record(.abortedBeforeExecution, reason: round.reason, note: L("%@，0 次锁屏调用", reason.title))
        }
        publish()
    }

    private func handle(_ outcome: AttemptOutcome) {
        switch outcome {
        case .observedLocked(let round, let latency):
            let now = dependencies.date()
            // 「锁屏后很快解锁」只对自动锁屏有意义；手动 / 测试锁屏不算误锁线索
            lastObservedLockAt = round.reason == .manual ? nil : now
            lastLockDate = now
            lastLockLatency = latency?.secondsValue
            if let latency {
                lastLockSummary = L("%1$@ · %2$.1f 秒", round.reason.title, latency.secondsValue)
            } else {
                lastLockSummary = round.reason.title
            }
            record(.observedLocked, reason: round.reason, latency: latency?.secondsValue)
        case .unconfirmed(let round):
            lastLockSummary = L("未确认")
            record(.unconfirmed, reason: round.reason, note: L("确认时限内两路会话信号不一致或缺失"))
            notifier.post(
                id: "unconfirmed", title: L("Doorman：锁屏未确认"),
                body: L("没能确认这台 Mac 已锁定。如果你还在附近，请按 ⌃⌘Q。"))
        case .lateConfirmation(let round, let after):
            record(.lateConfirmation, reason: round.reason, latency: after.secondsValue, note: L("确认迟到，请求结果仍为未确认"))
        }
    }

    // MARK: - ③ 会话与系统事件

    private func sessionChanged(_ state: SessionState) {
        let before = session
        session = state
        if state == .locked {
            revokeActiveGateForLockedSession()
            publish()
            return
        }
        guard state == .unlocked, before != .unlocked else {
            publish()
            return
        }
        if let at = lastObservedLockAt {
            let elapsed = dependencies.date().timeIntervalSince(at)
            if elapsed < 15 {
                record(.quickUnlockClue, note: L("锁屏后 %d 秒内解锁，误锁线索", Int(elapsed)))
            }
        }
        lastObservedLockAt = nil
        tracker.onUnlocked()
        publish()
    }

    private func systemWillSleep() {
        isSleeping = true
        handle(gate.revoke(.systemSleep))
        if let round = tracker.cancelPending(.systemSleep) {
            record(.revoked, reason: round.reason, note: L("睡眠，作废待确认请求"))
        }
        overlay.hide()
        scanner.stop()
        departureAt = nil
        publish()
    }

    private func sessionResignActive() {
        sessionActive = false
        handle(gate.revoke(.sessionSwitched))
        if let round = tracker.cancelPending(.sessionSwitched) {
            record(.revoked, reason: round.reason, note: L("切换会话，作废待确认请求"))
        }
        overlay.hide()
        scanner.stop()
        departureAt = nil
        publish()
    }

    private func sessionBecomeActive() {
        sessionActive = true
        handle(gate.revoke(.sessionSwitched))
        overlay.hide()
        restartMonitoring()
    }

    /// 唤醒时解除睡眠冻结，并按当前暂停、会话和蓝牙状态重建监控，从新 epoch 开始。
    private func systemDidWake() {
        isSleeping = false
        if isTimedPauseExpired {
            paused = false
            pausedUntil = nil
        }
        handle(gate.revoke(.systemSleep))
        overlay.hide()
        restartMonitoring()
    }

    /// 唤醒、切回会话、恢复监控、重新绑定：
    /// 始终作废旧 epoch；若已绑定设备且蓝牙持续不可用，则按当前蓝牙状态重建而不误入「重新采样中」；
    /// 仅当当前处于活跃监控环境且本次不可用尚未发过提示通知时补发一次，避免重复通知或漏通知。
    private func restartMonitoring() {
        let now = dependencies.now()
        if settings.boundDeviceID != nil, let issue = unavailableBluetoothIssue {
            presenceMachine.restartUnavailable(issue)
            if isMonitoringEnvironmentActive, notifiedBluetoothIssue != issue {
                notifyNotReady(issue)
            }
        } else {
            presenceMachine.restart(at: now)
        }
        scanner.epoch = presenceMachine.epoch
        departureAt = nil
        // 设备列表开着时，没绑定设备也要恢复扫描，否则切换用户回来后列表是空的；
        // 暂停、睡眠或会话切出期间不启动扫描。
        if isMonitoringEnvironmentActive, discoveryActive || settings.boundDeviceID != nil {
            scanner.start()
        }
        publish()
    }

    private func bluetoothChanged(_ availability: BluetoothAvailability) {
        let previous = bluetooth
        bluetooth = availability
        if unavailableBluetoothIssue == nil {
            notifiedBluetoothIssue = nil
        }
        // 暂停、切换会话或睡眠期间保留真实可用性，但抑制通知、日志和锁屏等策略副作用。
        guard isMonitoringEnvironmentActive else {
            publish()
            return
        }

        let now = dependencies.now()
        switch availability {
        case .poweredOn:
            if presenceMachine.isSensorBlocked {
                handle(gate.revoke(.sensorRestored))
                presenceMachine.sensorAvailable(at: now)
            } else if previous == .resetting || previous == .unknown {
                handle(gate.revoke(.sensorRestored))
                presenceMachine.restart(at: now)
            }
        case .resetting:
            guard settings.boundDeviceID != nil else { break }
            handle(gate.revoke(.sensorUnavailable))
            presenceMachine.restart(at: now)
            departureAt = nil
        case .poweredOff, .unauthorized, .unsupported:
            guard settings.boundDeviceID != nil, let issue = unavailableBluetoothIssue else { break }
            guard presenceMachine.state != .unavailable(issue) else { break }
            handle(gate.revoke(.sensorUnavailable))
            handle(presenceMachine.sensorUnavailable(issue))
            if availability == .poweredOff, settings.sensorPolicy == .lock {
                requestAutoLock(.sensorUnavailable)
            }
        case .unknown:
            break
        }
        scanner.epoch = presenceMachine.epoch
        publish()
    }

    /// minutes 为 nil 表示直到手动恢复。暂停期间停止扫描并断开连接。
    func pause(minutes: Int?) {
        paused = true
        pausedUntil = minutes.map { dependencies.date().addingTimeInterval(TimeInterval($0 * 60)) }
        handle(gate.revoke(.paused))
        overlay.hide()
        scanner.stop()
        departureAt = nil
        publish()
    }

    func resume() {
        paused = false
        pausedUntil = nil
        handle(gate.revoke(.paused))
        overlay.hide()
        restartMonitoring()
    }

    // MARK: - 设置

    private func applySettings(old: AppSettings) {
        if persistenceEnabled { dependencies.saveSettings(settings) }
        if settings.language != old.language {
            // 所有观察 AppModel 的视图会随 settings 变化重新渲染，文案即时切换
            L10n.current = settings.language.resolved
        }
        let config = settings.config
        if config != old.config {
            presenceMachine.updateConfig(config)
            gate.config = config
            tracker.confirmTimeout = config.confirmTimeout
        }
        if settings.samplingMode != old.samplingMode {
            scanner.mode = settings.samplingMode
        }
        if settings.lockMethod != old.lockMethod {
            lockMethod = dependencies.makeLockMethod(settings.lockMethod)
            refreshPermissions()
        }
        if settings.boundDeviceID != old.boundDeviceID {
            handle(gate.revoke(.rebound))
            gate.reset()
            overlay.hide()
            tracker.record(.idle)
            scanner.bind(settings.boundDeviceID)
            restartMonitoring()
            if settings.boundDeviceID == nil, !discoveryActive {
                scanner.stop()
            }
        }
        if !settings.autoLockEnabled, old.autoLockEnabled {
            handle(gate.revoke(.paused))
            gate.reset()
            overlay.hide()
        }
        publish()
    }

    // MARK: - 调试截图用的示例状态

    /// 只在 DOORMAN_SNAPSHOT_DIR 截图模式下调用，不写入用户设置和诊断记录文件。
    func applyPreviewState() {
        var s = AppSettings()
        s.onboardingCompleted = true
        s.boundDeviceID = UUID()
        s.boundDeviceName = L("我的 Apple Watch")
        settings = s

        presence = .near
        lastRaw = -57
        estimate = -58
        bluetooth = .poweredOn
        bluetoothPermission = .granted
        notificationPermission = .notDetermined
        accessibilityPermission = .notNeeded
        session = .unlocked
        idleSeconds = 2
        lockMethodCanLock = true
        productState = .autoLockAvailable
        lastLockDate = Date().addingTimeInterval(-3600)
        lastLockLatency = 16.2

        let now = Date()
        signalHistory = (0..<120).map { i in
            let t = Double(i)
            var value = -58.0 + sin(t / 5) * 3
            if (40..<70).contains(i) { value = -58 - min(30, Double(i - 40) * 2.2) }
            if (70..<80).contains(i) { value = -88 + Double(i - 70) * 3 }
            let raw = Int(value + (i % 7 == 0 ? 9 : Double(i % 3) - 1))
            // 第 92–98 秒模拟一段真正的无信号
            if (92..<99).contains(i) {
                return SignalPoint(id: i, date: now.addingTimeInterval(t - 120), raw: nil, estimate: nil, segment: 0)
            }
            return SignalPoint(id: i, date: now.addingTimeInterval(t - 120), raw: raw, estimate: Int(value), segment: i >= 99 ? 1 : 0)
        }

        let names = [(L("我的 Apple Watch"), -54), (L("我的 iPhone"), -61), ("MX Keys", -66), (L("会议室 Apple TV"), -78), ("Galaxy Buds", -82)]
        discovered = names.enumerated().map { i, item in
            DiscoveredDevice(
                id: i == 0 ? (s.boundDeviceID ?? UUID()) : UUID(), name: item.0, hasName: true,
                rssi: item.1, firstSeen: now.addingTimeInterval(Double(i)), lastSeen: now)
        }

        var sample = LockLog()
        sample.append(LockLogEntry(date: now.addingTimeInterval(-3600), kind: .observedLocked, reason: .away, latencySeconds: 16.2), now: now)
        sample.append(LockLogEntry(date: now.addingTimeInterval(-2400), kind: .blockedByActivity, reason: .away, note: L("2 秒前有键盘输入")), now: now)
        sample.append(LockLogEntry(date: now.addingTimeInterval(-1200), kind: .warningCancelled, reason: .away), now: now)
        sample.append(LockLogEntry(date: now.addingTimeInterval(-300), kind: .observedLocked, reason: .lost, latencySeconds: 64.8), now: now)
        log = sample
    }

    // MARK: - 通知与记录

    private func notifySignalUnstable() {
        notifier.post(
            id: "signal-unstable", title: L("Doorman：主设备信号不稳定"),
            body: L("已取消这次锁屏。设备回到你身边并稳定 10 秒后，自动锁屏会重新启用。"))
    }

    private func notifyNotReady(_ issue: MonitorIssue) {
        if issue != .notFoundAfterWake {
            notifiedBluetoothIssue = issue
        }
        let name = settings.boundDeviceName ?? L("随身设备")
        switch issue {
        case .bluetoothOff:
            notifier.post(id: "not-ready", title: L("Doorman：蓝牙已关闭"), body: L("离开时不会自动锁屏。打开蓝牙后自动恢复。"))
        case .bluetoothUnauthorized:
            notifier.post(
                id: "not-ready", title: L("Doorman 没有蓝牙权限"),
                body: L("请在「系统设置 › 隐私与安全性 › 蓝牙」中允许 Doorman。"))
        case .bluetoothUnsupported:
            notifier.post(
                id: "not-ready", title: L("Doorman：不支持低功耗蓝牙"),
                body: L("这台 Mac 不支持低功耗蓝牙，无法自动锁屏。"))
        case .notFoundAfterWake:
            notifier.post(
                id: "not-ready", title: L("Doorman：监控未就绪"),
                body: L("没有找到 %@，离开时不会自动锁屏。设备回到附近后自动恢复；一直找不到请重新绑定。", name))
        }
        record(.monitorNotReady, note: issue.title)
    }

    private func record(_ kind: LockLogEntry.Kind, reason: LockReason? = nil, latency: Double? = nil, note: String? = nil) {
        let now = dependencies.date()
        log.append(LockLogEntry(date: now, kind: kind, reason: reason, latencySeconds: latency, note: note), now: now)
        dependencies.saveLog(log)
    }

    /// @Published 每次赋值都会让所有观察 AppModel 的视图重新求值，窗口关着也一样。
    /// 所以状态只在变化时赋值；每秒都在变的读数（信号、空闲时长、曲线）只在界面可见时才发布。
    private func publish() {
        updateIfChanged(\.presence, presenceMachine.state)
        updateIfChanged(\.gatePhase, gate.phase)
        updateIfChanged(\.attempt, tracker.status)
        updateIfChanged(\.session, sessionObserver.state)
        updateIfChanged(\.lockMethodCanLock, lockMethod.canLock)
        updateIfChanged(
            \.productState,
            ProductState.derive(
                hasDevice: settings.boundDeviceID != nil,
                autoLockEnabled: settings.autoLockEnabled,
                paused: paused,
                presence: presenceMachine.state,
                gateEndedByUser: gate.isEndedByUser,
                canLock: lockMethod.canLock
            ))
        publishLiveReadings()
    }

    private func publishLiveReadings() {
        guard windowTracker.hasVisibleWindow else { return }
        updateIfChanged(\.lastRaw, presenceMachine.lastRaw)
        updateIfChanged(\.estimate, presenceMachine.estimate)
        updateIfChanged(\.idleSeconds, dependencies.secondsSinceLastInput())
        if signalHistory.last?.id != signalBuffer.last?.id { signalHistory = signalBuffer }
    }

    /// 设置窗口、首次引导和菜单栏弹出窗口各登记一次。
    func registerInterfaceWindow(_ window: NSWindow) {
        windowTracker.register(window) { [weak self] in
            self?.publishLiveReadings()
        }
    }
}
