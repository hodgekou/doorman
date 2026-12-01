import DoormanCore
import Foundation
import Sparkle

// MARK: - 依赖抽象（便于确定性单测）

/// 网络传输抽象：拉取 appcast XML 与下载完整更新包。
protocol UpdateTransporting: Sendable {
    func fetchAppcastData(from url: URL) async -> Result<Data, UpdateFeedError>
    func downloadFile(
        from url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws
}

/// 持久化更新偏好抽象（直接复用 Sparkle 既有 UserDefaults 键，尊重用户原有设置）。
@MainActor
protocol UpdatePreferencesStoring: AnyObject {
    var automaticChecks: Bool { get set }
    var automaticallyPredownloads: Bool { get set }
    var lastCheckDate: Date? { get set }
    var skippedVersion: String? { get set }
}

/// 默认基于 `UserDefaults` 的偏好存储：
/// - `SUEnableAutomaticChecks`：与 Sparkle 完全共用，升级后自动继承用户既有开关状态
/// - `SULastCheckTime`：与 Sparkle 共用上次检查时间
/// - `SUSkippedVersion`：与 Sparkle 共用跳过版本号
/// - `DoormanAutomaticallyPredownloadUpdates`：默认开启后台预下载（仅在自动检查开启时生效）
@MainActor
final class UserDefaultsUpdatePreferences: UpdatePreferencesStoring {
    private let defaults: UserDefaults
    private let defaultAutomaticChecks: Bool

    static let automaticChecksKey = "SUEnableAutomaticChecks"
    static let automaticPredownloadKey = "DoormanAutomaticallyPredownloadUpdates"
    static let lastCheckTimeKey = "SULastCheckTime"
    static let skippedVersionKey = "SUSkippedVersion"

    init(defaults: UserDefaults = .standard, defaultAutomaticChecks: Bool = true) {
        self.defaults = defaults
        self.defaultAutomaticChecks = defaultAutomaticChecks
    }

    var automaticChecks: Bool {
        get {
            if defaults.object(forKey: Self.automaticChecksKey) == nil {
                return defaultAutomaticChecks
            }
            return defaults.bool(forKey: Self.automaticChecksKey)
        }
        set {
            defaults.set(newValue, forKey: Self.automaticChecksKey)
        }
    }

    var automaticallyPredownloads: Bool {
        get {
            if defaults.object(forKey: Self.automaticPredownloadKey) == nil {
                return true
            }
            return defaults.bool(forKey: Self.automaticPredownloadKey)
        }
        set {
            defaults.set(newValue, forKey: Self.automaticPredownloadKey)
        }
    }

    var lastCheckDate: Date? {
        get { defaults.object(forKey: Self.lastCheckTimeKey) as? Date }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Self.lastCheckTimeKey)
            } else {
                defaults.removeObject(forKey: Self.lastCheckTimeKey)
            }
        }
    }

    var skippedVersion: String? {
        get { defaults.string(forKey: Self.skippedVersionKey) }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue, forKey: Self.skippedVersionKey)
            } else {
                defaults.removeObject(forKey: Self.skippedVersionKey)
            }
        }
    }
}

// MARK: - 真实 URLSession 传输实现

final class URLSessionUpdateTransport: UpdateTransporting, @unchecked Sendable {
    private let allowInsecureLoopback: Bool
    private let sessionConfiguration: URLSessionConfiguration
    private let feedTimeout: TimeInterval

    init(allowInsecureLoopback: Bool = false, feedTimeout: TimeInterval = 20) {
        self.allowInsecureLoopback = allowInsecureLoopback
        self.feedTimeout = feedTimeout
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        self.sessionConfiguration = config
    }

    func fetchAppcastData(from url: URL) async -> Result<Data, UpdateFeedError> {
        guard UpdateSelection.isAllowedURL(url, allowInsecureLoopback: allowInsecureLoopback) else {
            return .failure(.insecureFeedURL(url.absoluteString))
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: feedTimeout)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let session = URLSession(configuration: sessionConfiguration)
        defer { session.invalidateAndCancel() }

        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return .failure(.httpStatus(http.statusCode))
            }
            return .success(data)
        } catch {
            return .failure(Self.classify(error: error))
        }
    }

    func downloadFile(
        from url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws {
        guard UpdateSelection.isAllowedURL(url, allowInsecureLoopback: allowInsecureLoopback) else {
            throw UpdateFeedError.insecureFeedURL(url.absoluteString)
        }

        let delegate = DownloadDelegate(destinationURL: destinationURL, onProgress: onProgress)
        let session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        let task = session.downloadTask(with: request)
        try await withTaskCancellationHandler {
            try await delegate.awaitCompletion(of: task)
        } onCancel: {
            task.cancel()
        }
    }

    static func classify(error: Error) -> UpdateFeedError {
        if let feedError = error as? UpdateFeedError {
            return feedError
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorNotConnectedToInternet,
                NSURLErrorDataNotAllowed,
                NSURLErrorInternationalRoamingOff,
                NSURLErrorCallIsActive:
                return .offline(nsError.localizedDescription)
            case NSURLErrorTimedOut,
                NSURLErrorCannotFindHost,
                NSURLErrorCannotConnectToHost,
                NSURLErrorNetworkConnectionLost,
                NSURLErrorDNSLookupFailed,
                NSURLErrorResourceUnavailable,
                NSURLErrorCannotLoadFromNetwork:
                return .networkFailure(nsError.localizedDescription)
            default:
                return .networkFailure(nsError.localizedDescription)
            }
        }
        return .networkFailure(nsError.localizedDescription)
    }

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let destinationURL: URL
        private let onProgress: @Sendable (Double?) -> Void
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var finished = false
        private var moveError: Error?

        init(destinationURL: URL, onProgress: @escaping @Sendable (Double?) -> Void) {
            self.destinationURL = destinationURL
            self.onProgress = onProgress
        }

        func awaitCompletion(of task: URLSessionDownloadTask) async throws {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    continuation = cont
                }
                task.resume()
            }
        }

        private func finish(with result: Result<Void, Error>) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let cont = continuation
            continuation = nil
            lock.unlock()

            switch result {
            case .success:
                cont?.resume(returning: ())
            case .failure(let error):
                cont?.resume(throwing: error)
            }
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            if totalBytesExpectedToWrite > 0 {
                let ratio = min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0), 1)
                onProgress(ratio)
            } else {
                onProgress(nil)
            }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                moveError = UpdateFeedError.httpStatus(http.statusCode)
                return
            }
            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: destinationURL.path) {
                    try fm.removeItem(at: destinationURL)
                }
                try fm.moveItem(at: location, to: destinationURL)
            } catch {
                moveError = error
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            if let error {
                try? FileManager.default.removeItem(at: destinationURL)
                finish(with: .failure(URLSessionUpdateTransport.classify(error: error)))
                return
            }
            if let moveError {
                try? FileManager.default.removeItem(at: destinationURL)
                finish(with: .failure(moveError))
                return
            }
            finish(with: .success(()))
        }
    }
}

// MARK: - 更新状态机定义

enum UpdatePrepareReason: Equatable, Sendable {
    case initial
    /// 安装前复查或后台刷新发现缓存已过期，正在后台准备新版。
    case cacheExpiredNewerVersion
    /// 本地缓存校验失败（损坏/缺失），正在自动重新下载恢复。
    case cacheRecovery
}

enum UpdateReadyNotice: Equatable, Sendable {
    /// 安装前复查时处于离线/无网络状态：已保留本地缓存，提示稍后重试。
    case offlineRetryLater
    /// 安装前复查遇到临时服务端/解析错误：已保留本地缓存，提示稍后重试。
    case recheckFailedRetryLater(String)
    /// Sparkle 安装阶段失败（如权限或从 DMG 运行）：已保留本地缓存，可重试。
    case installFailed(String)
}

enum UpdateAvailableNotice: Equatable, Sendable {
    case downloadFailed(String)
    case verificationFailed(String)
}

enum UpdateStatus: Equatable, Sendable {
    case idle
    case checking(userInitiated: Bool)
    case updateAvailable(target: UpdateTarget, notice: UpdateAvailableNotice?)
    case preparing(target: UpdateTarget, progress: Double?, userInitiated: Bool, reason: UpdatePrepareReason)
    case readyToInstall(target: UpdateTarget, notice: UpdateReadyNotice?)
    case verifyingBeforeInstall(target: UpdateTarget)
    case installing(target: UpdateTarget, progress: Double?)
    case upToDate
    case failed(String)

    var readyTarget: UpdateTarget? {
        if case .readyToInstall(let target, _) = self { return target }
        return nil
    }

    var isBusy: Bool {
        switch self {
        case .checking, .preparing, .verifyingBeforeInstall, .installing:
            return true
        case .idle, .updateAvailable, .readyToInstall, .upToDate, .failed:
            return false
        }
    }
}

// MARK: - 软件更新协调器

/// 软件更新协调器：
/// - 后台默认自动检查并预下载最新兼容完整目标（支持 v1 直达 v4），全程不中断蓝牙监控；
/// - 仅在用户显式确认后才安装和重启，杜绝退出时静默安装；
/// - 安装前必做在线新鲜度复查：仍是最新则本地验签并交接 Sparkle 安装；缓存过期则清旧并在后台准备新版再提示；
///   离线或网络异常则保留有效缓存并提示稍后重试；
/// - 做好单飞并发控制、签名验证、缓存清理、指数退避失败恢复，并严格尊重用户设置。
@MainActor
final class AppUpdater: ObservableObject {
    struct Configuration: Sendable {
        let feedURL: URL?
        let publicKeyBase64: String?
        let host: UpdateHostEnvironment
        let checkInterval: TimeInterval
        let startupDelay: TimeInterval
        let baseRetryDelay: TimeInterval

        static func live(bundle: Bundle = .main) -> Configuration {
            let info = bundle.infoDictionary ?? [:]
            let feedString = info["SUFeedURL"] as? String
            let feedURL = feedString.flatMap { URL(string: $0) }
            let publicKey = info["SUPublicEDKey"] as? String
            let version = (info["CFBundleVersion"] as? String) ?? "0"
            let shortVersion = (info["CFBundleShortVersionString"] as? String) ?? version
            let interval = (info["SUScheduledCheckInterval"] as? NSNumber)?.doubleValue ?? 86_400

            let os = ProcessInfo.processInfo.operatingSystemVersion
            let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"

            let host = UpdateHostEnvironment(
                currentVersion: version,
                currentShortVersion: shortVersion,
                osVersion: osVersion,
                supportsARM64: Self.hostSupportsARM64(),
                allowedChannels: [],
                allowInsecureLoopbackURLs: false
            )

            return Configuration(
                feedURL: feedURL,
                publicKeyBase64: publicKey,
                host: host,
                checkInterval: max(300, interval),
                startupDelay: 8,
                baseRetryDelay: 900
            )
        }

        private static func hostSupportsARM64() -> Bool {
            #if arch(arm64)
                return true
            #else
                var value: Int32 = 0
                var size = MemoryLayout<Int32>.size
                if sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 {
                    return value == 1
                }
                return false
            #endif
        }
    }

    @Published private(set) var status: UpdateStatus = .idle

    /// 当新版本完成预下载并校验通过、可供用户确认安装时触发（同一版本只温和提示一次）。
    var onUpdateReadyToPrompt: (@MainActor (UpdateTarget) -> Void)?
    /// 当用户关闭自动预下载但后台检测到新版本时触发。
    var onUpdateAvailableToPrompt: (@MainActor (UpdateTarget) -> Void)?

    private let config: Configuration
    private let transport: any UpdateTransporting
    private let cacheStore: UpdateCacheStore
    private let sparkleInstaller: any SparkleInstalling
    private let preferences: any UpdatePreferencesStoring
    private let now: @MainActor () -> Date
    private let enableTimers: Bool

    private var started = false
    private(set) var preparedUpdate: CachedPreparedUpdate?
    private var notifiedVersion: String?
    private var consecutiveBackgroundFailures = 0

    // 并发控制：全生命周期单飞任务 + 单调递增任务身份（防止已取消旧任务或其迟到回调覆盖新任务状态/锁）
    private var nextOperationID: UInt64 = 0
    private var activeOperationID: UInt64?
    private var activeTask: Task<Void, Never>?
    private var activeTaskKind: ActiveTaskKind?
    private var activeTaskUserInitiated = false
    private var scheduledTimer: Timer?

    private enum ActiveTaskKind: Equatable {
        case checkOrPrepare
        case verifyAndInstall
    }

    var isConfigured: Bool {
        config.feedURL != nil && !(config.publicKeyBase64 ?? "").isEmpty
    }

    var automaticChecks: Bool {
        get { preferences.automaticChecks }
        set {
            guard preferences.automaticChecks != newValue else { return }
            preferences.automaticChecks = newValue
            objectWillChange.send()
            if newValue {
                scheduleNextCheck()
            } else {
                cancelScheduledTimer()
                // 若当前有非用户主动触发的后台任务在跑，立即尊重用户设置将其取消
                if activeTaskKind == .checkOrPrepare && !activeTaskUserInitiated {
                    cancelActiveBackgroundTask()
                }
            }
        }
    }

    var automaticallyPredownloads: Bool {
        get { preferences.automaticallyPredownloads }
        set {
            guard preferences.automaticallyPredownloads != newValue else { return }
            preferences.automaticallyPredownloads = newValue
            objectWillChange.send()
            // 用户关闭后台预下载时，停止正在进行的静默后台预下载（不删除已完成的完整缓存）
            if !newValue, case .preparing(_, _, let userInitiated, _) = status, !userInitiated {
                cancelActiveBackgroundTask()
            }
        }
    }

    var lastCheckDate: Date? {
        preferences.lastCheckDate
    }

    var skippedVersion: String? {
        preferences.skippedVersion
    }

    convenience init(bundle: Bundle = .main) {
        let config = Configuration.live(bundle: bundle)
        let defaultAuto = (bundle.infoDictionary?["SUEnableAutomaticChecks"] as? Bool) ?? true
        self.init(
            configuration: config,
            transport: URLSessionUpdateTransport(allowInsecureLoopback: config.host.allowInsecureLoopbackURLs),
            cacheStore: UpdateCacheStore(bundleIdentifier: bundle.bundleIdentifier ?? "dev.doorman.Doorman"),
            sparkleInstaller: LiveSparkleInstallBridge(hostBundle: bundle),
            preferences: UserDefaultsUpdatePreferences(defaultAutomaticChecks: defaultAuto),
            now: { Date() },
            enableTimers: true
        )
    }

    init(
        configuration: Configuration,
        transport: any UpdateTransporting,
        cacheStore: UpdateCacheStore,
        sparkleInstaller: any SparkleInstalling,
        preferences: any UpdatePreferencesStoring,
        now: @escaping @MainActor () -> Date = { Date() },
        enableTimers: Bool = false
    ) {
        self.config = configuration
        self.transport = transport
        self.cacheStore = cacheStore
        self.sparkleInstaller = sparkleInstaller
        self.preferences = preferences
        self.now = now
        self.enableTimers = enableTimers
    }

    // MARK: - 生命周期

    func start() {
        guard !started else { return }
        started = true

        // 启动时先清理残留临时文件与无效归档
        cacheStore.cleanupOrphans()

        guard isConfigured, let publicKey = config.publicKeyBase64 else { return }

        // 恢复上次已预下载且依然有效/未安装/验签通过的本地缓存
        if let valid = cacheStore.loadValidUpdate(host: config.host, publicKeyBase64: publicKey) {
            if preferences.skippedVersion == valid.target.version {
                cacheStore.clearAll()
            } else {
                preparedUpdate = valid
                status = .readyToInstall(target: valid.target, notice: nil)
            }
        }

        if automaticChecks {
            scheduleInitialCheck()
        }
    }

    func stop() {
        cancelScheduledTimer()
        let previousTask = activeTask
        activeTask = nil
        activeTaskKind = nil
        activeOperationID = nil
        activeTaskUserInitiated = false
        previousTask?.cancel()
    }

    // MARK: - 用户操作入口

    /// 用户手动触发「检查更新…」。即使关闭了自动检查，手动检查始终可用。
    func checkNow() {
        Task { @MainActor [weak self] in
            await self?.performCheck(userInitiated: true)
        }
    }

    /// 供自动调度或测试直接等待完成的检查与预下载入口。
    @discardableResult
    func performCheck(userInitiated: Bool) async -> UpdateStatus {
        guard isConfigured else {
            if userInitiated {
                status = .failed(L("当前运行环境未配置更新源，请从正式打包的 Doorman.app 运行。"))
            }
            return status
        }

        if !userInitiated && !automaticChecks {
            return status
        }

        // 正在复查或安装中：不打断、不并发
        if activeTaskKind == .verifyAndInstall {
            return status
        }

        // 已有检查/预下载在途：后台触发直接合并忽略；用户手动触发则升级为前台可见并等待同一任务完成
        if let existing = activeTask, activeTaskKind == .checkOrPrepare {
            if userInitiated {
                activeTaskUserInitiated = true
                promoteActiveStatusToUserInitiated()
            }
            await existing.value
            return status
        }

        let opID = beginOperation(kind: .checkOrPrepare, userInitiated: userInitiated)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runCheckAndPreparePipeline(operationID: opID)
        }
        activeTask = task
        await task.value
        return status
    }

    /// 当用户关闭自动预下载、看到 `.updateAvailable` 后主动点击下载准备时调用。
    func downloadAvailableUpdate() {
        Task { @MainActor [weak self] in
            await self?.performDownloadAvailableUpdate()
        }
    }

    @discardableResult
    func performDownloadAvailableUpdate() async -> UpdateStatus {
        guard isConfigured else { return status }
        guard activeTask == nil else {
            await activeTask?.value
            return status
        }
        guard case .updateAvailable(let target, _) = status else {
            return await performCheck(userInitiated: true)
        }

        let opID = beginOperation(kind: .checkOrPrepare, userInitiated: true)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.clearActiveTask(for: opID) }
            await self.downloadAndCommit(target: target, reason: .initial, operationID: opID)
        }
        activeTask = task
        await task.value
        return status
    }

    /// 用户显式点击「安装并重启」：先在线复查最新版本，再本地复核签名，最后交接 Sparkle 安装并重启。
    func confirmInstallAndRestart() {
        Task { @MainActor [weak self] in
            await self?.performConfirmInstallAndRestart()
        }
    }

    @discardableResult
    func performConfirmInstallAndRestart() async -> UpdateStatus {
        guard isConfigured, let feedURL = config.feedURL, let publicKey = config.publicKeyBase64 else {
            return status
        }

        // 防止重复点击导致并发安装或并发复查
        if activeTaskKind == .verifyAndInstall {
            await activeTask?.value
            return status
        }

        // 若有在途检查/预下载任务，立即取消并剥夺其任务身份，随后同步接管安装锁（零让出窗口）
        if activeTaskKind == .checkOrPrepare {
            cancelActiveBackgroundTask(restoreState: false)
        }

        guard let cached = preparedUpdate else {
            // 若缓存意外为空，转入手动检查流程恢复
            return await performCheck(userInitiated: true)
        }

        let opID = beginOperation(kind: .verifyAndInstall, userInitiated: true)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.clearActiveTask(for: opID) }
            await self.runPreInstallRecheckAndInstall(
                cached: cached,
                feedURL: feedURL,
                publicKey: publicKey,
                operationID: opID
            )
        }
        activeTask = task
        await task.value
        return status
    }

    /// 跳过当前提示的版本：清理该版本缓存，并记录到 `SUSkippedVersion`（更高版本到来时会自动解除）。
    func skipCurrentUpdate() {
        guard !status.isBusy else { return }
        let versionToSkip: String?
        switch status {
        case .readyToInstall(let target, _), .updateAvailable(let target, _):
            versionToSkip = target.version
        default:
            versionToSkip = nil
        }
        guard let versionToSkip else { return }
        preferences.skippedVersion = versionToSkip
        cacheStore.clearAll()
        preparedUpdate = nil
        status = .idle
    }

    /// 清除一次性提示文案（保留已下载的有效本地缓存）。
    func clearTransientNotice() {
        switch status {
        case .readyToInstall(let target, _):
            status = .readyToInstall(target: target, notice: nil)
        case .upToDate, .failed:
            if let cached = preparedUpdate {
                status = .readyToInstall(target: cached.target, notice: nil)
            } else {
                status = .idle
            }
        default:
            break
        }
    }

    // MARK: - 核心流水线：检查 + 后台预下载

    private func runCheckAndPreparePipeline(operationID: UInt64) async {
        defer { clearActiveTask(for: operationID) }

        guard isCurrentOperation(operationID),
            let feedURL = config.feedURL,
            let publicKey = config.publicKeyBase64
        else { return }

        // 先刷新已存在缓存的完整性（若磁盘文件被外力删改，及时感知）
        if let existing = preparedUpdate {
            if (try? cacheStore.revalidateCachedUpdate(existing, publicKeyBase64: publicKey)) == nil {
                cacheStore.clearAll()
                preparedUpdate = nil
            }
        }

        // 若没有已就绪缓存，或用户主动检查，则展示 checking 状态；后台静默刷新已有缓存时不闪烁 UI
        if preparedUpdate == nil || activeTaskUserInitiated {
            status = .checking(userInitiated: activeTaskUserInitiated)
        }

        let liveResult = await fetchParsedFeed(from: feedURL)
        guard isCurrentOperation(operationID) else { return }
        guard !Task.isCancelled else {
            restoreIdleOrReadyState(for: operationID)
            return
        }

        switch liveResult {
        case .failure(let error):
            handleFeedCheckFailure(error, operationID: operationID)
            return

        case .success(let items):
            preferences.lastCheckDate = now()
            consecutiveBackgroundFailures = 0
            scheduleNextCheck()

            guard let latest = UpdateSelection.selectLatestCompatibleTarget(from: items, host: config.host) else {
                // 线上已无更新版本：清理可能残留的过期缓存
                if preparedUpdate != nil {
                    cacheStore.clearAll()
                    preparedUpdate = nil
                }
                status = activeTaskUserInitiated ? .upToDate : .idle
                return
            }

            // 后台自动检查尊重用户「跳过此版本」设置；若出现更高版本（latest.version != skipped），自动提示新版
            if !activeTaskUserInitiated, preferences.skippedVersion == latest.version {
                if preparedUpdate != nil {
                    cacheStore.clearAll()
                    preparedUpdate = nil
                }
                status = .idle
                return
            }

            // 用户主动检查找到曾跳过的版本时，清除跳过标记以响应显式意愿
            if activeTaskUserInitiated, preferences.skippedVersion == latest.version {
                preferences.skippedVersion = nil
            }

            // 已存在与最新兼容完整目标完全匹配且验签通过的本地缓存：直接复用，绝不重复下载
            if let cached = preparedUpdate,
                cached.target.matchesArtifact(of: latest),
                (try? cacheStore.revalidateCachedUpdate(cached, publicKeyBase64: publicKey)) != nil
            {
                status = .readyToInstall(target: latest, notice: nil)
                notifyReadyIfNeeded(latest)
                return
            }

            // 发现旧缓存已过期（例如缓存 v2，线上已是 v4）：清理旧缓存，避免误装过期版本
            let hadStaleCache = preparedUpdate != nil
            if hadStaleCache {
                cacheStore.clearAll()
                preparedUpdate = nil
            }

            // 尊重「后台自动预下载」用户开关：关闭时仅通知有新版，不自动下载完整包
            if !activeTaskUserInitiated && !automaticallyPredownloads {
                status = .updateAvailable(target: latest, notice: nil)
                notifyAvailableIfNeeded(latest)
                return
            }

            // 再次检查用户是否在等待期间关闭了自动检查
            if !activeTaskUserInitiated && !automaticChecks {
                status = .idle
                return
            }

            let reason: UpdatePrepareReason = hadStaleCache ? .cacheExpiredNewerVersion : .initial
            await downloadAndCommit(target: latest, reason: reason, operationID: operationID)
        }
    }

    private func downloadAndCommit(target: UpdateTarget, reason: UpdatePrepareReason, operationID: UInt64) async {
        guard isCurrentOperation(operationID), let publicKey = config.publicKeyBase64 else { return }

        status = .preparing(target: target, progress: 0, userInitiated: activeTaskUserInitiated, reason: reason)

        let stagingURL: URL
        do {
            stagingURL = try cacheStore.makeStagingFileURL()
        } catch {
            handleDownloadFailure(target: target, error: error, isVerification: false, operationID: operationID)
            return
        }

        do {
            try await transport.downloadFile(from: target.downloadURL, to: stagingURL) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentOperation(operationID) else { return }
                    if case .preparing(let currentTarget, _, let userInitiated, let currentReason) = self.status,
                        currentTarget == target
                    {
                        self.status = .preparing(target: target, progress: progress, userInitiated: userInitiated, reason: currentReason)
                    }
                }
            }

            guard isCurrentOperation(operationID) else {
                cacheStore.removeStagingFile(stagingURL)
                return
            }
            guard !Task.isCancelled else {
                cacheStore.removeStagingFile(stagingURL)
                restoreIdleOrReadyState(for: operationID)
                return
            }

            // 若在后台下载结束瞬间用户关闭了自动检查或预下载，丢弃临时文件并尊重用户设置
            if !activeTaskUserInitiated && (!automaticChecks || !automaticallyPredownloads) {
                cacheStore.removeStagingFile(stagingURL)
                status = .idle
                return
            }

            let committed = try cacheStore.commitDownload(
                stagingURL: stagingURL,
                target: target,
                publicKeyBase64: publicKey,
                now: now()
            )
            preparedUpdate = committed
            consecutiveBackgroundFailures = 0
            status = .readyToInstall(target: target, notice: nil)
            notifyReadyIfNeeded(target)
        } catch let verifyError as UpdateVerificationError {
            cacheStore.removeStagingFile(stagingURL)
            guard isCurrentOperation(operationID) else { return }
            handleDownloadFailure(target: target, error: verifyError, isVerification: true, operationID: operationID)
        } catch {
            cacheStore.removeStagingFile(stagingURL)
            guard isCurrentOperation(operationID) else { return }
            if Task.isCancelled {
                restoreIdleOrReadyState(for: operationID)
            } else {
                handleDownloadFailure(target: target, error: error, isVerification: false, operationID: operationID)
            }
        }
    }

    // MARK: - 核心流水线：安装前复查 + Sparkle 安装

    private func runPreInstallRecheckAndInstall(
        cached: CachedPreparedUpdate,
        feedURL: URL,
        publicKey: String,
        operationID: UInt64
    ) async {
        guard isCurrentOperation(operationID) else { return }
        status = .verifyingBeforeInstall(target: cached.target)

        let liveResult = await fetchParsedFeed(from: feedURL)
        guard isCurrentOperation(operationID) else { return }
        guard !Task.isCancelled else {
            status = .readyToInstall(target: cached.target, notice: nil)
            return
        }

        let decision = PreInstallRecheck.evaluate(
            cached: cached.target,
            host: config.host,
            liveFeedResult: liveResult
        )

        switch decision {
        case .offlineKeepCache:
            // 离线保留本地缓存并提示稍后重试，绝不删除缓存、绝不盲目安装
            status = .readyToInstall(target: cached.target, notice: .offlineRetryLater)

        case .transientErrorKeepCache(let error):
            status = .readyToInstall(
                target: cached.target,
                notice: .recheckFailedRetryLater(Self.describe(feedError: error))
            )

        case .alreadyUpToDateClearCache:
            preferences.lastCheckDate = now()
            cacheStore.clearAll()
            preparedUpdate = nil
            status = .upToDate

        case .prepareNewer(let newerTarget):
            // 缓存过期：清除旧缓存，后台准备新版并验签完成后再次提示用户确认（不未经确认直接安装）
            preferences.lastCheckDate = now()
            cacheStore.clearAll()
            preparedUpdate = nil
            notifiedVersion = nil
            await downloadAndCommit(target: newerTarget, reason: .cacheExpiredNewerVersion, operationID: operationID)

        case .proceedWithCache(let confirmedTarget):
            preferences.lastCheckDate = now()

            // 安装前再次核对本地缓存文件存在性、大小、SHA-256 与 Ed25519 签名
            do {
                try cacheStore.revalidateCachedUpdate(cached, publicKeyBase64: publicKey)
            } catch {
                // 缓存被外部损坏或删除：自动清理并重新准备同一版本再提示
                cacheStore.clearAll()
                preparedUpdate = nil
                notifiedVersion = nil
                await downloadAndCommit(target: confirmedTarget, reason: .cacheRecovery, operationID: operationID)
                return
            }

            // 交接原 Sparkle 框架完成二次验签、解压、提权、原子替换与重启
            status = .installing(target: confirmedTarget, progress: 0)
            let outcome = await sparkleInstaller.installPreparedUpdate(
                target: confirmedTarget,
                archiveURL: cached.archiveURL
            ) { [weak self] progress in
                guard let self, self.isCurrentOperation(operationID) else { return }
                if case .installing(let currentTarget, _) = self.status, currentTarget == confirmedTarget {
                    self.status = .installing(target: confirmedTarget, progress: progress)
                }
            }

            guard isCurrentOperation(operationID) else { return }

            switch outcome {
            case .handedOffForRelaunch:
                // 正常情况下 Sparkle 会随即终止旧进程并拉起新版；保持 installing 状态避免 UI 闪烁
                status = .installing(target: confirmedTarget, progress: 1.0)
            case .cancelled:
                // 用户取消授权或关闭安装：保留完好缓存，可再次点击安装
                status = .readyToInstall(target: confirmedTarget, notice: nil)
            case .invalidArchive(let reason):
                // Sparkle 侧二次校验发现归档或签名异常：清理缓存并允许重新下载恢复
                cacheStore.clearAll()
                preparedUpdate = nil
                status = .updateAvailable(target: confirmedTarget, notice: .verificationFailed(reason))
            case .failed(let reason):
                status = .readyToInstall(target: confirmedTarget, notice: .installFailed(reason))
            }
        }
    }

    // MARK: - 失败恢复、调度与辅助

    private func fetchParsedFeed(from url: URL) async -> Result<[UpdateTarget], UpdateFeedError> {
        let dataResult = await transport.fetchAppcastData(from: url)
        switch dataResult {
        case .failure(let error):
            return .failure(error)
        case .success(let data):
            do {
                let items = try AppcastParser.parse(data: data)
                return .success(items)
            } catch let feedError as UpdateFeedError {
                return .failure(feedError)
            } catch {
                return .failure(.invalidFeed(error.localizedDescription))
            }
        }
    }

    private func handleFeedCheckFailure(_ error: UpdateFeedError, operationID: UInt64) {
        guard isCurrentOperation(operationID) else { return }
        if let cached = preparedUpdate {
            // 已有有效本地缓存：离线或检查失败时绝不删除缓存
            if activeTaskUserInitiated {
                let notice: UpdateReadyNotice =
                    error.isOfflineOrNetworkUnavailable
                    ? .offlineRetryLater
                    : .recheckFailedRetryLater(Self.describe(feedError: error))
                status = .readyToInstall(target: cached.target, notice: notice)
            } else {
                scheduleBackgroundRetryWithBackoff()
            }
            return
        }

        if activeTaskUserInitiated {
            status = .failed(Self.describe(feedError: error))
        } else {
            status = .idle
            scheduleBackgroundRetryWithBackoff()
        }
    }

    private func handleDownloadFailure(target: UpdateTarget, error: Error, isVerification: Bool, operationID: UInt64) {
        guard isCurrentOperation(operationID) else { return }
        if activeTaskUserInitiated {
            let notice: UpdateAvailableNotice =
                isVerification
                ? .verificationFailed(Self.describe(verificationError: error))
                : .downloadFailed(Self.describe(anyError: error))
            status = .updateAvailable(target: target, notice: notice)
        } else {
            status = .idle
            scheduleBackgroundRetryWithBackoff()
        }
    }

    private func promoteActiveStatusToUserInitiated() {
        switch status {
        case .checking(false):
            status = .checking(userInitiated: true)
        case .preparing(let target, let progress, false, let reason):
            status = .preparing(target: target, progress: progress, userInitiated: true, reason: reason)
        default:
            break
        }
    }

    private func beginOperation(kind: ActiveTaskKind, userInitiated: Bool) -> UInt64 {
        nextOperationID += 1
        let id = nextOperationID
        activeOperationID = id
        activeTaskKind = kind
        activeTaskUserInitiated = userInitiated
        return id
    }

    private func isCurrentOperation(_ operationID: UInt64) -> Bool {
        activeOperationID == operationID
    }

    private func cancelActiveBackgroundTask(restoreState: Bool = true) {
        let previousTask = activeTask
        activeTask = nil
        activeTaskKind = nil
        activeOperationID = nil
        activeTaskUserInitiated = false
        previousTask?.cancel()
        if restoreState {
            restoreIdleOrReadyState()
        }
    }

    private func clearActiveTask(for operationID: UInt64) {
        guard activeOperationID == operationID else { return }
        activeTask = nil
        activeTaskKind = nil
        activeOperationID = nil
        activeTaskUserInitiated = false
    }

    private func restoreIdleOrReadyState(for operationID: UInt64? = nil) {
        if let operationID, !isCurrentOperation(operationID) {
            return
        }
        if let cached = preparedUpdate {
            status = .readyToInstall(target: cached.target, notice: nil)
        } else {
            status = .idle
        }
    }

    private func notifyReadyIfNeeded(_ target: UpdateTarget) {
        guard notifiedVersion != target.version else { return }
        notifiedVersion = target.version
        onUpdateReadyToPrompt?(target)
    }

    private func notifyAvailableIfNeeded(_ target: UpdateTarget) {
        guard notifiedVersion != target.version else { return }
        notifiedVersion = target.version
        onUpdateAvailableToPrompt?(target)
    }

    // MARK: - 定时调度与指数退避

    private func scheduleInitialCheck() {
        guard enableTimers, automaticChecks else { return }
        let elapsed = preferences.lastCheckDate.map { now().timeIntervalSince($0) } ?? .infinity
        let delay: TimeInterval
        if elapsed >= config.checkInterval {
            delay = config.startupDelay
        } else {
            delay = max(config.startupDelay, config.checkInterval - elapsed)
        }
        scheduleTimer(after: delay)
    }

    private func scheduleNextCheck() {
        guard enableTimers, automaticChecks else { return }
        scheduleTimer(after: config.checkInterval)
    }

    private func scheduleBackgroundRetryWithBackoff() {
        consecutiveBackgroundFailures += 1
        guard enableTimers, automaticChecks else { return }
        let exponent = min(consecutiveBackgroundFailures - 1, 4)
        let delay = min(config.checkInterval, config.baseRetryDelay * pow(2.0, Double(exponent)))
        scheduleTimer(after: delay)
    }

    private func scheduleTimer(after delay: TimeInterval) {
        cancelScheduledTimer()
        let clamped = max(1, delay)
        let timer = Timer(timeInterval: clamped, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.automaticChecks else { return }
                Task { @MainActor [weak self] in
                    await self?.performCheck(userInitiated: false)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        scheduledTimer = timer
    }

    private func cancelScheduledTimer() {
        scheduledTimer?.invalidate()
        scheduledTimer = nil
    }

    // MARK: - 错误文案

    private static func describe(feedError: UpdateFeedError) -> String {
        switch feedError {
        case .offline:
            return L("当前无网络连接，请联网后稍后重试。")
        case .networkFailure:
            return L("无法连接更新服务器，请稍后重试。")
        case .httpStatus(let code):
            return L("更新服务器返回异常状态（HTTP %d），请稍后重试。", code)
        case .invalidFeed:
            return L("更新信息格式异常，请稍后重试。")
        case .insecureFeedURL:
            return L("更新源未使用安全连接，已拒绝访问。")
        }
    }

    private static func describe(verificationError: Error) -> String {
        if let err = verificationError as? UpdateVerificationError {
            switch err {
            case .signatureMismatch, .invalidSignatureEncoding, .invalidPublicKey:
                return L("更新包签名校验未通过，已自动丢弃。")
            case .sizeMismatch, .digestMismatch, .fileMissing:
                return L("更新包完整性校验未通过，已自动丢弃。")
            }
        }
        return L("更新包校验失败，已自动丢弃。")
    }

    private static func describe(anyError: Error) -> String {
        if let feedError = anyError as? UpdateFeedError {
            return describe(feedError: feedError)
        }
        return L("下载更新失败，请稍后重试。")
    }
}
