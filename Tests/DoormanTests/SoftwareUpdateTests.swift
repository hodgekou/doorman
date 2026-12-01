import CryptoKit
import DoormanCore
import Foundation
import Sparkle
import Testing

@testable import Doorman

// MARK: - 更新测试替身

private struct SignedArtifact {
    let target: UpdateTarget
    let data: Data
}

private final class FakeUpdatePreferences: UpdatePreferencesStoring {
    var automaticChecks: Bool
    var automaticallyPredownloads: Bool
    var lastCheckDate: Date?
    var skippedVersion: String?

    init(
        automaticChecks: Bool = true,
        automaticallyPredownloads: Bool = true,
        lastCheckDate: Date? = nil,
        skippedVersion: String? = nil
    ) {
        self.automaticChecks = automaticChecks
        self.automaticallyPredownloads = automaticallyPredownloads
        self.lastCheckDate = lastCheckDate
        self.skippedVersion = skippedVersion
    }
}

private final class FakeUpdateTransport: UpdateTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var feedResults: [Result<Data, UpdateFeedError>] = []
    private var defaultFeedResult: Result<Data, UpdateFeedError> = .failure(.offline("unconfigured"))
    private var payloads: [URL: Data] = [:]
    private var downloadErrors: [URL: Error] = [:]
    private var feedDelay: Duration?
    private var feedGates: [UpdateAsyncGate] = []
    private var downloadGates: [UpdateAsyncGate] = []
    private var downloadGate: UpdateAsyncGate?
    private var ignoreCancellationOnNextDownload = false

    private(set) var feedFetchCount = 0
    private(set) var downloadCount = 0
    private(set) var downloadedURLs: [URL] = []
    private(set) var capturedProgressCallbacks: [@Sendable (Double?) -> Void] = []

    func setFeedXML(_ xml: String) {
        lock.withLock {
            defaultFeedResult = .success(Data(xml.utf8))
        }
    }

    func setFeedResult(_ result: Result<Data, UpdateFeedError>) {
        lock.withLock {
            defaultFeedResult = result
        }
    }

    func enqueueFeedResults(_ results: [Result<Data, UpdateFeedError>]) {
        lock.withLock {
            feedResults.append(contentsOf: results)
        }
    }

    func enqueueFeedGate(_ gate: UpdateAsyncGate) {
        lock.withLock {
            feedGates.append(gate)
        }
    }

    func enqueueDownloadGate(_ gate: UpdateAsyncGate, ignoreCancellation: Bool = false) {
        lock.withLock {
            downloadGates.append(gate)
            if ignoreCancellation {
                ignoreCancellationOnNextDownload = true
            }
        }
    }

    func registerPayload(_ data: Data, for url: URL) {
        lock.withLock {
            payloads[url] = data
            downloadErrors.removeValue(forKey: url)
        }
    }

    func registerDownloadError(_ error: Error, for url: URL) {
        lock.withLock {
            downloadErrors[url] = error
        }
    }

    func setDownloadGate(_ gate: UpdateAsyncGate?) {
        lock.withLock {
            downloadGate = gate
        }
    }

    func setFeedDelay(_ delay: Duration?) {
        lock.withLock {
            feedDelay = delay
        }
    }

    func fetchAppcastData(from url: URL) async -> Result<Data, UpdateFeedError> {
        let (delay, gate, result): (Duration?, UpdateAsyncGate?, Result<Data, UpdateFeedError>) = lock.withLock {
            feedFetchCount += 1
            let nextGate = feedGates.isEmpty ? nil : feedGates.removeFirst()
            let next = feedResults.isEmpty ? defaultFeedResult : feedResults.removeFirst()
            return (feedDelay, nextGate, next)
        }
        if let gate {
            await gate.wait()
        }
        if let delay {
            try? await Task.sleep(for: delay)
        }
        return result
    }

    func downloadFile(
        from url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws {
        let (gate, ignoreCancel, error, data): (UpdateAsyncGate?, Bool, Error?, Data?) = lock.withLock {
            downloadCount += 1
            downloadedURLs.append(url)
            capturedProgressCallbacks.append(onProgress)
            let nextGate = downloadGates.isEmpty ? downloadGate : downloadGates.removeFirst()
            let ignore = ignoreCancellationOnNextDownload
            ignoreCancellationOnNextDownload = false
            return (nextGate, ignore, downloadErrors[url], payloads[url])
        }
        onProgress(0.25)
        if let gate {
            await gate.wait()
        }
        if !ignoreCancel {
            try Task.checkCancellation()
        }
        if let error {
            throw error
        }
        guard let data else {
            throw UpdateFeedError.httpStatus(404)
        }
        try data.write(to: destinationURL, options: .atomic)
        onProgress(1.0)
    }
}

@MainActor
private final class FakeSparkleInstaller: SparkleInstalling {
    struct Call: Equatable {
        let target: UpdateTarget
        let archiveURL: URL
    }

    var outcome: SparkleInstallOutcome = .handedOffForRelaunch
    var installGate: UpdateAsyncGate?
    private(set) var calls: [Call] = []

    func installPreparedUpdate(
        target: UpdateTarget,
        archiveURL: URL,
        onProgress: @escaping @MainActor (Double?) -> Void
    ) async -> SparkleInstallOutcome {
        calls.append(Call(target: target, archiveURL: archiveURL))
        onProgress(0.5)
        if let installGate {
            await installGate.wait()
        }
        onProgress(1.0)
        return outcome
    }
}

private actor UpdateAsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

@MainActor
private final class UpdateTestFixture {
    let tempDir: URL
    let privateKey = Curve25519.Signing.PrivateKey()
    let publicKeyBase64: String
    let feedURL = URL(string: "https://updates.doorman.test/appcast.xml")!
    let cacheStore: UpdateCacheStore
    let transport = FakeUpdateTransport()
    let installer = FakeSparkleInstaller()
    let preferences: FakeUpdatePreferences
    let updater: AppUpdater
    var readyPrompts: [UpdateTarget] = []
    var availablePrompts: [UpdateTarget] = []
    var currentDate = Date(timeIntervalSince1970: 1_750_000_000)

    init(
        currentVersion: String = "1",
        currentShortVersion: String = "0.1.0",
        osVersion: String = "14.5.0",
        automaticChecks: Bool = true,
        automaticallyPredownloads: Bool = true
    ) throws {
        self.tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("doorman-upd-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        self.publicKeyBase64 = privateKey.publicKey.rawRepresentation.base64EncodedString()
        self.cacheStore = UpdateCacheStore(directoryURL: tempDir.appendingPathComponent("PreparedUpdates", isDirectory: true))
        self.preferences = FakeUpdatePreferences(
            automaticChecks: automaticChecks,
            automaticallyPredownloads: automaticallyPredownloads
        )

        let host = UpdateHostEnvironment(
            currentVersion: currentVersion,
            currentShortVersion: currentShortVersion,
            osVersion: osVersion,
            supportsARM64: true
        )
        let config = AppUpdater.Configuration(
            feedURL: feedURL,
            publicKeyBase64: publicKeyBase64,
            host: host,
            checkInterval: 86_400,
            startupDelay: 5,
            baseRetryDelay: 900
        )

        var box: UpdateTestFixture?
        self.updater = AppUpdater(
            configuration: config,
            transport: transport,
            cacheStore: cacheStore,
            sparkleInstaller: installer,
            preferences: preferences,
            now: { box?.currentDate ?? Date() },
            enableTimers: false
        )
        box = self
        updater.onUpdateReadyToPrompt = { [weak self] target in
            self?.readyPrompts.append(target)
        }
        updater.onUpdateAvailableToPrompt = { [weak self] target in
            self?.availablePrompts.append(target)
        }
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func makeSignedArtifact(
        version: String,
        shortVersion: String,
        minimumSystemVersion: String = "13.0",
        payloadText: String? = nil
    ) throws -> SignedArtifact {
        let data = Data((payloadText ?? "Doorman full DMG v\(shortVersion) build \(version)").utf8)
        let sig = try privateKey.signature(for: data).base64EncodedString()
        let url = URL(string: "https://updates.doorman.test/releases/v\(shortVersion)/Doorman.dmg")!
        let target = UpdateTarget(
            version: version,
            shortVersion: shortVersion,
            title: "Doorman \(shortVersion)",
            downloadURL: url,
            contentLength: UInt64(data.count),
            edSignature: sig,
            minimumSystemVersion: minimumSystemVersion
        )
        transport.registerPayload(data, for: url)
        return SignedArtifact(target: target, data: data)
    }

    func makeAppcastXML(artifacts: [SignedArtifact]) -> String {
        let items = artifacts.map { artifact -> String in
            let t = artifact.target
            let minOS = t.minimumSystemVersion ?? "13.0"
            return """
                <item>
                  <title>\(t.title ?? "Doorman \(t.shortVersion)")</title>
                  <sparkle:version>\(t.version)</sparkle:version>
                  <sparkle:shortVersionString>\(t.shortVersion)</sparkle:shortVersionString>
                  <sparkle:minimumSystemVersion>\(minOS)</sparkle:minimumSystemVersion>
                  <enclosure url="\(t.downloadURL.absoluteString)" length="\(t.contentLength)" sparkle:edSignature="\(t.edSignature)" type="application/octet-stream"/>
                </item>
                """
        }.joined(separator: "\n")

        return """
            <?xml version="1.0" encoding="utf-8"?>
            <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
              <channel>
                <title>Doorman</title>
            \(items)
              </channel>
            </rss>
            """
    }
}

// MARK: - 测试套件

@Suite("软件更新优化与 Sparkle 交接", .serialized)
struct SoftwareUpdateTests {
    @Test("版本比较器与 Sparkle SUStandardVersionComparator 保持一致")
    func versionComparatorMatchesSparkle() {
        let sparkle = SUStandardVersionComparator.default
        let pairs: [(String, String)] = [
            ("1", "4"),
            ("2", "10"),
            ("0.3.2", "0.4.0"),
            ("1.0.0", "1.0.0"),
            ("1.0", "1.0.0"),
            ("1.0", "1.0.1"),
            ("1.0.0beta1", "1.0.0"),
            ("13.0", "13.0.0"),
            ("13.0", "14.5"),
            ("42", "41"),
        ]
        for (a, b) in pairs {
            #expect(UpdateVersion.compare(a, b) == sparkle.compareVersion(a, toVersion: b))
        }
    }

    @Test("后台默认自动检查并预下载最新兼容完整目标（v1 直达 v4），用户确认前不安装也不重启")
    @MainActor
    func backgroundAutoCheckPredownloadsV4WithoutInstalling() async throws {
        let fixture = try UpdateTestFixture(currentVersion: "1", currentShortVersion: "0.1.0", osVersion: "14.5")
        defer { fixture.cleanup() }

        let v2 = try fixture.makeSignedArtifact(version: "2", shortVersion: "0.2.0")
        let v3 = try fixture.makeSignedArtifact(version: "3", shortVersion: "0.3.0")
        let v4 = try fixture.makeSignedArtifact(version: "4", shortVersion: "0.4.0")
        let v5FutureOS = try fixture.makeSignedArtifact(version: "5", shortVersion: "0.5.0", minimumSystemVersion: "99.0")
        fixture.transport.setFeedXML(fixture.makeAppcastXML(artifacts: [v2, v3, v4, v5FutureOS]))

        fixture.updater.start()
        let status = await fixture.updater.performCheck(userInitiated: false)

        #expect(status == .readyToInstall(target: v4.target, notice: nil))
        #expect(fixture.transport.downloadedURLs == [v4.target.downloadURL])
        #expect(fixture.installer.calls.isEmpty)
        #expect(fixture.readyPrompts == [v4.target])
        #expect(fixture.updater.preparedUpdate?.target == v4.target)

        // 再次后台检查相同最新版本：直接复用已验签本地缓存，不重复下载、不重复打扰
        let second = await fixture.updater.performCheck(userInitiated: false)
        #expect(second == .readyToInstall(target: v4.target, notice: nil))
        #expect(fixture.transport.downloadCount == 1)
        #expect(fixture.readyPrompts.count == 1)
        #expect(fixture.installer.calls.isEmpty)

        // 用户确认后：先在线复查确认 v4 仍是最新，再用本地缓存交接 Sparkle（零二次下载）
        let installed = await fixture.updater.performConfirmInstallAndRestart()
        #expect(installed == .installing(target: v4.target, progress: 1.0))
        #expect(fixture.transport.downloadCount == 1)
        #expect(fixture.installer.calls.count == 1)
        #expect(fixture.installer.calls.first?.target == v4.target)
    }

    @Test("安装前复查发现缓存过期（已缓存 v2，线上已有 v4）：清旧缓存、后台准备 v4 并再次提示，不直接安装")
    @MainActor
    func preInstallRecheckDetectsStaleCacheAndPreparesNewerVersion() async throws {
        let fixture = try UpdateTestFixture(currentVersion: "1", currentShortVersion: "0.1.0")
        defer { fixture.cleanup() }

        let v2 = try fixture.makeSignedArtifact(version: "2", shortVersion: "0.2.0")
        let v4 = try fixture.makeSignedArtifact(version: "4", shortVersion: "0.4.0")

        // 先在后台准备好 v2
        fixture.transport.setFeedXML(fixture.makeAppcastXML(artifacts: [v2]))
        fixture.updater.start()
        _ = await fixture.updater.performCheck(userInitiated: false)
        let v2ArchiveURL = try #require(fixture.updater.preparedUpdate?.archiveURL)
        #expect(FileManager.default.fileExists(atPath: v2ArchiveURL.path))

        // 线上此时升级到 v4，用户点「安装并重启」准备安装旧的 v2
        fixture.transport.setFeedXML(fixture.makeAppcastXML(artifacts: [v2, v4]))
        let afterConfirm = await fixture.updater.performConfirmInstallAndRestart()

        // 不会安装过期的 v2，也不会未经新确认直接安装 v4；而是后台准备好 v4 并重新提示
        #expect(afterConfirm == .readyToInstall(target: v4.target, notice: nil))
        #expect(fixture.installer.calls.isEmpty)
        #expect(fixture.readyPrompts == [v2.target, v4.target])
        #expect(!FileManager.default.fileExists(atPath: v2ArchiveURL.path))
        #expect(fixture.updater.preparedUpdate?.target == v4.target)

        // 用户确认新版 v4 后才真正交接 Sparkle 安装
        let finalStatus = await fixture.updater.performConfirmInstallAndRestart()
        #expect(finalStatus == .installing(target: v4.target, progress: 1.0))
        #expect(fixture.installer.calls.count == 1)
        #expect(fixture.installer.calls.first?.target == v4.target)
    }

    @Test("离线确认安装：保留有效本地缓存并提示稍后重试，联网后零重下直接完成安装")
    @MainActor
    func offlinePreInstallRecheckKeepsCacheAndRetriesLater() async throws {
        let fixture = try UpdateTestFixture(currentVersion: "1", currentShortVersion: "0.1.0")
        defer { fixture.cleanup() }

        let v2 = try fixture.makeSignedArtifact(version: "2", shortVersion: "0.2.0")
        fixture.transport.setFeedXML(fixture.makeAppcastXML(artifacts: [v2]))
        fixture.updater.start()
        _ = await fixture.updater.performCheck(userInitiated: false)

        let cachedURL = try #require(fixture.updater.preparedUpdate?.archiveURL)
        #expect(FileManager.default.fileExists(atPath: cachedURL.path))

        // 断网后用户点击安装并重启
        fixture.transport.setFeedResult(.failure(.offline("The Internet connection appears to be offline.")))
        let offlineStatus = await fixture.updater.performConfirmInstallAndRestart()

        #expect(offlineStatus == .readyToInstall(target: v2.target, notice: .offlineRetryLater))
        #expect(fixture.installer.calls.isEmpty)
        #expect(FileManager.default.fileExists(atPath: cachedURL.path))
        #expect(fixture.updater.preparedUpdate?.target == v2.target)

        // 恢复联网后再次点击安装并重启：复查通过并复用缓存，不重新下载
        fixture.transport.setFeedXML(fixture.makeAppcastXML(artifacts: [v2]))
        let onlineStatus = await fixture.updater.performConfirmInstallAndRestart()
        #expect(onlineStatus == .installing(target: v2.target, progress: 1.0))
        #expect(fixture.transport.downloadCount == 1)
        #expect(fixture.installer.calls.count == 1)
    }

    @Test("签名校验失败拒绝落盘并清理临时文件；磁盘缓存损坏时安装前自动重建恢复")
    @MainActor
    func signatureFailureAndCorruptedCacheRecovery() async throws {
        let fixture = try UpdateTestFixture(currentVersion: "1", currentShortVersion: "0.1.0")
        defer { fixture.cleanup() }

        let v2 = try fixture.makeSignedArtifact(version: "2", shortVersion: "0.2.0")
        fixture.transport.setFeedXML(fixture.makeAppcastXML(artifacts: [v2]))

        // 篡改下载内容（保持长度一致但字节不同）
        var badData = v2.data
        badData[0] ^= 0xFF
        fixture.transport.registerPayload(badData, for: v2.target.downloadURL)

        fixture.updater.start()
        let failedStatus = await fixture.updater.performCheck(userInitiated: true)
        if case .updateAvailable(let target, .verificationFailed) = failedStatus {
            #expect(target == v2.target)
        } else {
            Issue.record("预期验签失败进入 updateAvailable(.verificationFailed)，实际：\(failedStatus)")
        }
        #expect(fixture.updater.preparedUpdate == nil)
        let leftovers = (try? FileManager.default.contentsOfDirectory(at: fixture.cacheStore.directoryURL, includingPropertiesForKeys: nil)) ?? []
        #expect(leftovers.isEmpty)

        // 修复远端文件后下载并落盘
        fixture.transport.registerPayload(v2.data, for: v2.target.downloadURL)
        let readyStatus = await fixture.updater.performDownloadAvailableUpdate()
        #expect(readyStatus == .readyToInstall(target: v2.target, notice: nil))

        // 模拟本地缓存文件被外部篡改后用户点击安装：安装前复核拦截并自动重新下载恢复
        let cachedURL = try #require(fixture.updater.preparedUpdate?.archiveURL)
        try badData.write(to: cachedURL)
        let recovered = await fixture.updater.performConfirmInstallAndRestart()
        #expect(recovered == .readyToInstall(target: v2.target, notice: nil))
        #expect(fixture.installer.calls.isEmpty)
        #expect(fixture.transport.downloadCount == 3)

        // 恢复后的缓存完好，再次确认即可成功交接 Sparkle
        let installed = await fixture.updater.performConfirmInstallAndRestart()
        #expect(installed == .installing(target: v2.target, progress: 1.0))
        #expect(fixture.installer.calls.count == 1)
    }

    @Test("缓存清理：启动时自动清除残留临时文件与已升级后的过期缓存")
    @MainActor
    func cacheCleanupOnStartupPurgesOrphansAndInstalledVersion() async throws {
        let fixtureV1 = try UpdateTestFixture(currentVersion: "1", currentShortVersion: "0.1.0")
        defer { fixtureV1.cleanup() }

        let v2 = try fixtureV1.makeSignedArtifact(version: "2", shortVersion: "0.2.0")
        fixtureV1.transport.setFeedXML(fixtureV1.makeAppcastXML(artifacts: [v2]))
        fixtureV1.updater.start()
        _ = await fixtureV1.updater.performCheck(userInitiated: false)

        // 写入残留 .tmp 和孤立旧 .dmg
        let orphanTmp = fixtureV1.cacheStore.directoryURL.appendingPathComponent("staging-crash.tmp")
        let orphanDmg = fixtureV1.cacheStore.directoryURL.appendingPathComponent("update-old.dmg")
        try Data("partial".utf8).write(to: orphanTmp)
        try Data("old".utf8).write(to: orphanDmg)

        // 模拟已升级到 v2 后重新启动：过期缓存（v2 <= v2）与孤儿文件一并清理
        let v2Config = AppUpdater.Configuration(
            feedURL: fixtureV1.feedURL,
            publicKeyBase64: fixtureV1.publicKeyBase64,
            host: UpdateHostEnvironment(currentVersion: "2", currentShortVersion: "0.2.0", osVersion: "14.5"),
            checkInterval: 86_400,
            startupDelay: 5,
            baseRetryDelay: 900
        )
        let upgradedUpdater = AppUpdater(
            configuration: v2Config,
            transport: fixtureV1.transport,
            cacheStore: fixtureV1.cacheStore,
            sparkleInstaller: fixtureV1.installer,
            preferences: FakeUpdatePreferences(automaticChecks: false),
            enableTimers: false
        )
        upgradedUpdater.start()

        #expect(upgradedUpdater.preparedUpdate == nil)
        #expect(upgradedUpdater.status == .idle)
        let remaining = (try? FileManager.default.contentsOfDirectory(at: fixtureV1.cacheStore.directoryURL, includingPropertiesForKeys: nil)) ?? []
        #expect(remaining.isEmpty)
    }

    @Test("并发控制：后台检查与手动检查合并单飞；重复确认安装不会重复触发 Sparkle")
    @MainActor
    func concurrencySingleFlightForCheckAndInstall() async throws {
        let fixture = try UpdateTestFixture(currentVersion: "1", currentShortVersion: "0.1.0")
        defer { fixture.cleanup() }

        let v4 = try fixture.makeSignedArtifact(version: "4", shortVersion: "0.4.0")
        fixture.transport.setFeedXML(fixture.makeAppcastXML(artifacts: [v4]))
        let dlGate = UpdateAsyncGate()
        fixture.transport.setDownloadGate(dlGate)

        fixture.updater.start()
        let bgTask = Task { await fixture.updater.performCheck(userInitiated: false) }
        // 等待进入下载阶段
        for _ in 0..<50 where fixture.transport.downloadCount == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(fixture.transport.downloadCount == 1)

        // 并发触发另一次后台检查与一次用户手动检查：必须全部合并，不发第二次请求
        let bgDup = Task { await fixture.updater.performCheck(userInitiated: false) }
        let manualTask = Task { await fixture.updater.performCheck(userInitiated: true) }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(fixture.transport.feedFetchCount == 1)
        #expect(fixture.transport.downloadCount == 1)

        await dlGate.open()
        let r1 = await bgTask.value
        let r2 = await bgDup.value
        let r3 = await manualTask.value
        #expect(r1 == .readyToInstall(target: v4.target, notice: nil))
        #expect(r2 == .readyToInstall(target: v4.target, notice: nil))
        #expect(r3 == .readyToInstall(target: v4.target, notice: nil))

        // 并发双击「安装并重启」：仅触发一次 Sparkle 安装
        fixture.transport.setDownloadGate(nil)
        let installGate = UpdateAsyncGate()
        fixture.installer.installGate = installGate

        let confirm1 = Task { await fixture.updater.performConfirmInstallAndRestart() }
        for _ in 0..<50 where fixture.installer.calls.isEmpty {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let confirm2 = Task { await fixture.updater.performConfirmInstallAndRestart() }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(fixture.installer.calls.count == 1)

        await installGate.open()
        _ = await confirm1.value
        _ = await confirm2.value
        #expect(fixture.installer.calls.count == 1)
    }

    @Test("尊重用户设置：关闭自动检查、关闭后台预下载、跳过版本后更高版本仍可提示")
    @MainActor
    func respectsUserSettings() async throws {
        // 1. 关闭自动检查：后台检查零网络请求，手动检查仍可用
        let noAuto = try UpdateTestFixture(automaticChecks: false, automaticallyPredownloads: true)
        defer { noAuto.cleanup() }
        let v2 = try noAuto.makeSignedArtifact(version: "2", shortVersion: "0.2.0")
        noAuto.transport.setFeedXML(noAuto.makeAppcastXML(artifacts: [v2]))
        noAuto.updater.start()

        let bgStatus = await noAuto.updater.performCheck(userInitiated: false)
        #expect(bgStatus == .idle)
        #expect(noAuto.transport.feedFetchCount == 0)

        let manualStatus = await noAuto.updater.performCheck(userInitiated: true)
        #expect(manualStatus == .readyToInstall(target: v2.target, notice: nil))
        #expect(noAuto.transport.feedFetchCount == 1)

        // 2. 开启自动检查但关闭后台预下载：只检查并提示有新版，不在后台下载 DMG
        let noPredownload = try UpdateTestFixture(automaticChecks: true, automaticallyPredownloads: false)
        defer { noPredownload.cleanup() }
        let v3 = try noPredownload.makeSignedArtifact(version: "3", shortVersion: "0.3.0")
        let v4 = try noPredownload.makeSignedArtifact(version: "4", shortVersion: "0.4.0")
        noPredownload.transport.setFeedXML(noPredownload.makeAppcastXML(artifacts: [v3]))
        noPredownload.updater.start()

        let availStatus = await noPredownload.updater.performCheck(userInitiated: false)
        #expect(availStatus == .updateAvailable(target: v3.target, notice: nil))
        #expect(noPredownload.transport.downloadCount == 0)
        #expect(noPredownload.availablePrompts == [v3.target])

        // 跳过 v3 后后台不再提示 v3；出现更高版本 v4 时正常提示 v4
        noPredownload.updater.skipCurrentUpdate()
        #expect(noPredownload.preferences.skippedVersion == "3")
        let skippedCheck = await noPredownload.updater.performCheck(userInitiated: false)
        #expect(skippedCheck == .idle)

        noPredownload.transport.setFeedXML(noPredownload.makeAppcastXML(artifacts: [v3, v4]))
        let newerCheck = await noPredownload.updater.performCheck(userInitiated: false)
        #expect(newerCheck == .updateAvailable(target: v4.target, notice: nil))
    }

    @Test("更新检查、后台预下载与等待用户确认期间，AppModel 蓝牙监控与自动锁屏全程不中断")
    @MainActor
    func monitoringRemainsActiveUntilUserConfirms() async throws {
        let fixture = try UpdateTestFixture(currentVersion: "1", currentShortVersion: "0.1.0")
        defer { fixture.cleanup() }

        let v4 = try fixture.makeSignedArtifact(version: "4", shortVersion: "0.4.0")
        fixture.transport.setFeedXML(fixture.makeAppcastXML(artifacts: [v4]))

        let clock = TestClock()
        let scanner = FakeScanner()
        let session = FakeSessionObserver()
        let overlay = FakeOverlay()
        let notifier = FakeNotifier()
        let lockMethod = FakeLockMethod()

        var settings = AppSettings()
        settings.onboardingCompleted = true
        settings.boundDeviceID = UUID()
        settings.boundDeviceName = "Watch"
        settings.autoLockEnabled = true

        let deps = AppModel.Dependencies(
            scanner: scanner,
            sessionObserver: session,
            overlay: overlay,
            notifier: notifier,
            makeLockMethod: { _ in lockMethod },
            now: { clock.now },
            date: { clock.date },
            lastInputAt: { $0 - .seconds(30) },
            secondsSinceLastInput: { 30 },
            bluetoothPermission: { .granted },
            accessibilityTrusted: { true },
            loginItemEnabled: { false },
            saveSettings: { _ in },
            saveLog: { _ in },
            notificationCenter: NotificationCenter(),
            isWindowVisible: { _ in false },
            makeUpdater: { fixture.updater }
        )

        let model = AppModel(initialSettings: settings, dependencies: deps, autoStart: false)
        scanner.start()
        scanner.emitAvailability(.poweredOn)
        scanner.emitSample(-55)
        model.tick()
        #expect(model.presence == .near)
        #expect(scanner.isRunning == true)

        // 后台检查 + 预下载 + 发出温和就绪通知，期间监控完全不受影响
        fixture.updater.start()
        _ = await model.updater.performCheck(userInitiated: false)
        #expect(model.updater.status == .readyToInstall(target: v4.target, notice: nil))
        #expect(notifier.count(id: "update-ready") == 1)
        #expect(scanner.isRunning == true)
        #expect(model.paused == false)
        #expect(fixture.installer.calls.isEmpty)

        // 即使有待确认更新，人离开工位后 Doorman 依然照常触发自动锁屏
        for _ in 0..<11 {
            clock.advance(seconds: 1)
            scanner.emitSample(-90)
            model.tick()
        }
        // 度过 5 秒预警倒计时
        for _ in 0..<6 {
            clock.advance(seconds: 1)
            model.tick()
        }
        #expect(lockMethod.lockCalls == 1)
        #expect(fixture.installer.calls.isEmpty)
    }

    @Test("Sparkle 安装取消与异常恢复：取消/普通失败保留缓存，归档异常清理缓存")
    @MainActor
    func sparkleInstallFailureAndCancellationRecovery() async throws {
        let fixture = try UpdateTestFixture(currentVersion: "1", currentShortVersion: "0.1.0")
        defer { fixture.cleanup() }

        let v4 = try fixture.makeSignedArtifact(version: "4", shortVersion: "0.4.0")
        fixture.transport.setFeedXML(fixture.makeAppcastXML(artifacts: [v4]))
        fixture.updater.start()
        _ = await fixture.updater.performCheck(userInitiated: false)

        let cachedURL = try #require(fixture.updater.preparedUpdate?.archiveURL)

        // 取消授权：保留缓存，回到就绪态
        fixture.installer.outcome = .cancelled
        let cancelled = await fixture.updater.performConfirmInstallAndRestart()
        #expect(cancelled == .readyToInstall(target: v4.target, notice: nil))
        #expect(FileManager.default.fileExists(atPath: cachedURL.path))

        // 权限或运行位置受限失败：保留缓存并提示
        fixture.installer.outcome = .failed("Running from disk image")
        let failed = await fixture.updater.performConfirmInstallAndRestart()
        #expect(failed == .readyToInstall(target: v4.target, notice: .installFailed("Running from disk image")))
        #expect(FileManager.default.fileExists(atPath: cachedURL.path))

        // Sparkle 侧报告归档/签名异常：清空缓存并退回可重新下载态
        fixture.installer.outcome = .invalidArchive("Bad signature")
        let invalid = await fixture.updater.performConfirmInstallAndRestart()
        #expect(invalid == .updateAvailable(target: v4.target, notice: .verificationFailed("Bad signature")))
        #expect(fixture.updater.preparedUpdate == nil)
        #expect(!FileManager.default.fileExists(atPath: cachedURL.path))
    }

    @Test("本地 127.0.0.1 Sparkle 交接服务：可提供带令牌的 appcast 与完整归档，并拒绝非法路径")
    func localSparkleHandoffServerServesSignedArchive() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("doorman-handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let key = Curve25519.Signing.PrivateKey()
        let payload = Data((0..<150_000).map { UInt8($0 % 251) })
        let sig = try key.signature(for: payload).base64EncodedString()
        let dmgURL = tempDir.appendingPathComponent("Doorman.dmg")
        try payload.write(to: dmgURL)

        let target = UpdateTarget(
            version: "4",
            shortVersion: "0.4.0",
            title: "Doorman 0.4.0",
            downloadURL: URL(string: "https://example.com/Doorman.dmg")!,
            contentLength: UInt64(payload.count),
            edSignature: sig,
            minimumSystemVersion: "13.0"
        )

        let server = try LocalSparkleHandoffServer(target: target, archiveURL: dmgURL)
        try await server.start()
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. 拉取 appcast.xml 并解析
        let (xmlData, xmlResp) = try await session.data(from: server.appcastURL)
        #expect((xmlResp as? HTTPURLResponse)?.statusCode == 200)
        let parsed = try AppcastParser.parse(data: xmlData)
        #expect(parsed.count == 1)
        #expect(parsed[0].version == "4")
        #expect(parsed[0].edSignature == sig)
        #expect(parsed[0].downloadURL == server.archiveServeURL)

        // 2. 拉取 DMG 完整字节并做 Ed25519 验签
        let (downloaded, dmgResp) = try await session.data(from: server.archiveServeURL)
        #expect((dmgResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(downloaded == payload)
        let sigData = try #require(Data(base64Encoded: sig))
        #expect(key.publicKey.isValidSignature(sigData, for: downloaded))

        // 3. 非法路径返回 404
        let badURL = URL(string: "http://127.0.0.1:\(server.port)/wrong-token/appcast.xml")!
        let (_, badResp) = try await session.data(from: badURL)
        #expect((badResp as? HTTPURLResponse)?.statusCode == 404)
    }

    @Test("curl 安装脚本 install.sh 语法正确、先等待旧进程完全退出再替换并清理更新缓存")
    func curlInstallScriptQuitsOldProcessBeforeReplacing() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let installScript = repoRoot.appendingPathComponent("install.sh")
        let content = try String(contentsOf: installScript, encoding: .utf8)

        // bash -n 语法校验
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = ["-n", installScript.path]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        // 顺序校验：在替换 $DEST 和 open "$DEST" 之前先调用 quit_running_app，且等待进程真正退出
        let quitCallRange = try #require(content.range(of: "quit_running_app\n  if [ -e \"$DEST\" ]"))
        let moveDestRange = try #require(content.range(of: "run_privileged mv \"$STAGE/Doorman.app\" \"$DEST\""))
        let openDestRange = try #require(content.range(of: "open \"$DEST\""))
        #expect(quitCallRange.lowerBound < moveDestRange.lowerBound)
        #expect(moveDestRange.lowerBound < openDestRange.lowerBound)
        #expect(content.contains("pkill -TERM -u \"$(id -u)\" -x Doorman"))
        #expect(content.contains("pkill -KILL -u \"$(id -u)\" -x Doorman"))
        #expect(content.contains("wait_for_app_exit"))
        #expect(content.contains("PreparedUpdates"))
    }

    @Test("取消旧后台任务 → 启动新安装 → 旧任务异步恢复与迟到 progress 回调不覆盖新状态/锁且不触发重复安装")
    @MainActor
    func cancelledBackgroundTaskLateCallbacksNeverCorruptNewInstallOrProgress() async throws {
        // 场景 A：已缓存 v2，后台刷新卡在 fetch；用户点「安装并重启」取消旧任务并进入安装；
        // 随后旧任务异步恢复（触发取消清理与 defer），新安装状态与锁不得被覆盖，二次点击不得重复安装。
        let fixture = try UpdateTestFixture(currentVersion: "1", currentShortVersion: "0.1.0")
        defer { fixture.cleanup() }

        let v2 = try fixture.makeSignedArtifact(version: "2", shortVersion: "0.2.0")
        fixture.transport.setFeedXML(fixture.makeAppcastXML(artifacts: [v2]))
        fixture.updater.start()
        _ = await fixture.updater.performCheck(userInitiated: false)
        #expect(fixture.updater.status == .readyToInstall(target: v2.target, notice: nil))

        let oldFetchGate = UpdateAsyncGate()
        fixture.transport.enqueueFeedGate(oldFetchGate)
        let oldBgTask = Task { await fixture.updater.performCheck(userInitiated: false) }
        for _ in 0..<50 where fixture.transport.feedFetchCount < 2 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(fixture.transport.feedFetchCount == 2)

        // 用户确认安装：取消旧后台任务并立即接管安装锁；让新安装停在 Sparkle 执行中
        let installGate = UpdateAsyncGate()
        fixture.installer.installGate = installGate
        let installTask = Task { await fixture.updater.performConfirmInstallAndRestart() }
        for _ in 0..<50 where fixture.installer.calls.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(fixture.installer.calls.count == 1)
        #expect(fixture.updater.status == .installing(target: v2.target, progress: 0.5))

        // 此时放行被取消的旧后台任务，使其异步恢复并执行完取消路径与 defer
        await oldFetchGate.open()
        _ = await oldBgTask.value

        // 新安装的状态与锁必须毫发无损
        #expect(fixture.updater.status == .installing(target: v2.target, progress: 0.5))

        // 再次点击「安装并重启」必须复用当前安装任务，绝不触发第二次 Sparkle 安装
        let duplicateInstallTask = Task { await fixture.updater.performConfirmInstallAndRestart() }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(fixture.installer.calls.count == 1)

        await installGate.open()
        let installResult = await installTask.value
        let dupResult = await duplicateInstallTask.value
        #expect(installResult == .installing(target: v2.target, progress: 1.0))
        #expect(dupResult == .installing(target: v2.target, progress: 1.0))
        #expect(fixture.installer.calls.count == 1)

        // 场景 B：被取消旧下载任务（同目标 v4）的迟到 progress 回调与异步结束，不得覆盖新下载任务的进度与锁
        let fixtureB = try UpdateTestFixture(currentVersion: "1", currentShortVersion: "0.1.0")
        defer { fixtureB.cleanup() }

        let v4 = try fixtureB.makeSignedArtifact(version: "4", shortVersion: "0.4.0")
        fixtureB.transport.setFeedXML(fixtureB.makeAppcastXML(artifacts: [v4]))
        fixtureB.updater.start()

        let oldDownloadGate = UpdateAsyncGate()
        fixtureB.transport.enqueueDownloadGate(oldDownloadGate, ignoreCancellation: true)
        let oldDownloadTask = Task { await fixtureB.updater.performCheck(userInitiated: false) }
        for _ in 0..<50 where fixtureB.transport.downloadCount < 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let staleProgressCallback = try #require(fixtureB.transport.capturedProgressCallbacks.first)

        // 关闭自动检查触发 cancelActiveBackgroundTask，随后立刻发起手动检查下载同一目标 v4
        fixtureB.updater.automaticChecks = false
        let newDownloadGate = UpdateAsyncGate()
        fixtureB.transport.enqueueDownloadGate(newDownloadGate)
        let newDownloadTask = Task { await fixtureB.updater.performCheck(userInitiated: true) }
        for _ in 0..<50 where fixtureB.transport.downloadCount < 2 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let freshProgressCallback = try #require(fixtureB.transport.capturedProgressCallbacks.last)

        // 先推进新任务进度到 0.8
        freshProgressCallback(0.8)
        for _ in 0..<50 {
            if case .preparing(_, let progress, true, _) = fixtureB.updater.status, progress == 0.8 {
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(fixtureB.updater.status == .preparing(target: v4.target, progress: 0.8, userInitiated: true, reason: .initial))

        // 注入旧下载任务的迟到 progress(0.12) 并放行旧任务（触发旧任务写盘后被身份校验拦截、删除自身 staging、defer clearActiveTask）
        staleProgressCallback(0.12)
        await oldDownloadGate.open()
        _ = await oldDownloadTask.value
        try? await Task.sleep(for: .milliseconds(20))

        // 新任务的 progress(0.8) 与单飞锁必须完全不受旧回调与旧 defer 影响
        #expect(fixtureB.updater.status == .preparing(target: v4.target, progress: 0.8, userInitiated: true, reason: .initial))
        let coalescedCheck = Task { await fixtureB.updater.performCheck(userInitiated: true) }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(fixtureB.transport.downloadCount == 2)

        await newDownloadGate.open()
        let finalB = await newDownloadTask.value
        let coalescedResult = await coalescedCheck.value
        #expect(finalB == .readyToInstall(target: v4.target, notice: nil))
        #expect(coalescedResult == .readyToInstall(target: v4.target, notice: nil))
        #expect(fixtureB.transport.downloadCount == 2)
    }

    @Test("发布侧 make-appcast.sh 保留旧系统/旧架构适用历史条目、绝不重发已撤回包，并与客户端真实选择打通")
    @MainActor
    func releaseAppcastRetainsCompatibleHistoryExcludesWithdrawnAndDrivesSelection() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let signTool = repoRoot.appendingPathComponent(".build/artifacts/sparkle/Sparkle/bin/sign_update")
        #expect(FileManager.default.isExecutableFile(atPath: signTool.path))

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("doorman-release-appcast-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let privateKeyB64 = privateKey.rawRepresentation.base64EncodedString()
        let publicKeyB64 = privateKey.publicKey.rawRepresentation.base64EncodedString()
        let downloadBase = "https://updates.doorman.test/releases/download"

        func runMakeAppcast(
            shortVersion: String,
            build: String,
            minOS: String,
            payloadText: String,
            hardware: String? = nil,
            previousAppcast: URL? = nil,
            publishedURLsFile: URL? = nil,
            withdrawnVersions: String? = nil
        ) throws -> (appcastURL: URL, dmgURL: URL, dmgData: Data, downloadURL: URL) {
            let releaseDir = workDir.appendingPathComponent("v\(shortVersion)-b\(build)", isDirectory: true)
            try FileManager.default.createDirectory(at: releaseDir, withIntermediateDirectories: true)

            let plistURL = releaseDir.appendingPathComponent("Info.plist")
            let plist: [String: Any] = [
                "CFBundleIdentifier": "dev.doorman.Doorman",
                "CFBundleShortVersionString": shortVersion,
                "CFBundleVersion": build,
                "LSMinimumSystemVersion": minOS,
                "SUPublicEDKey": publicKeyB64,
            ]
            let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try plistData.write(to: plistURL)

            let dmgURL = releaseDir.appendingPathComponent("Doorman.dmg")
            let dmgData = Data(payloadText.utf8)
            try dmgData.write(to: dmgURL)

            let outputURL = releaseDir.appendingPathComponent("appcast.xml")

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.currentDirectoryURL = repoRoot
            proc.arguments = [repoRoot.appendingPathComponent("scripts/make-appcast.sh").path]

            var env = ProcessInfo.processInfo.environment
            env["SPARKLE_PRIVATE_KEY"] = privateKeyB64
            env["PLIST_PATH"] = plistURL.path
            env["IMAGE_PATH"] = dmgURL.path
            env["OUTPUT_PATH"] = outputURL.path
            env["SIGN_UPDATE_TOOL"] = signTool.path
            env["DOWNLOAD_URL_BASE"] = downloadBase
            if let hardware { env["HARDWARE_REQUIREMENTS"] = hardware } else { env.removeValue(forKey: "HARDWARE_REQUIREMENTS") }
            if let previousAppcast { env["PREVIOUS_APPCAST"] = previousAppcast.path } else { env.removeValue(forKey: "PREVIOUS_APPCAST") }
            if let publishedURLsFile {
                env["PUBLISHED_ASSET_URLS_FILE"] = publishedURLsFile.path
            } else {
                env.removeValue(forKey: "PUBLISHED_ASSET_URLS_FILE")
            }
            if let withdrawnVersions {
                env["WITHDRAWN_VERSIONS"] = withdrawnVersions
            } else {
                env.removeValue(forKey: "WITHDRAWN_VERSIONS")
            }
            proc.environment = env

            let stderrPipe = Pipe()
            proc.standardError = stderrPipe
            proc.standardOutput = Pipe()
            try proc.run()
            proc.waitUntilExit()

            let stderrText = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            #expect(proc.terminationStatus == 0, "make-appcast.sh 失败：\(stderrText)")

            let downloadURL = URL(string: "\(downloadBase)/v\(shortVersion)/Doorman.dmg")!
            return (outputURL, dmgURL, dmgData, downloadURL)
        }

        // 1. 发布 v0.2.0 (build 2, minOS 13.0)
        let r2 = try runMakeAppcast(shortVersion: "0.2.0", build: "2", minOS: "13.0", payloadText: "DMG-v0.2.0-build2")

        // 2. 发布 v0.3.0 (build 3, minOS 13.0) — 原样保留已发布的 v0.2.0 并去重，由客户端挑选最高兼容版
        let publishedAfter3 = workDir.appendingPathComponent("published-3.txt")
        try [r2.downloadURL.absoluteString].joined(separator: "\n").write(to: publishedAfter3, atomically: true, encoding: .utf8)
        let r3 = try runMakeAppcast(
            shortVersion: "0.3.0",
            build: "3",
            minOS: "13.0",
            payloadText: "DMG-v0.3.0-build3",
            previousAppcast: r2.appcastURL,
            publishedURLsFile: publishedAfter3
        )
        let itemsAfter3 = try AppcastParser.parse(data: Data(contentsOf: r3.appcastURL))
        #expect(itemsAfter3.map(\.version) == ["3", "2"])

        // 3. 构造含历史包（v0.3.0 在架且带额外 Sparkle 标签、v0.3.1 将被显式撤回、v0.3.2 已被删除下架）的上一版 appcast
        let r31 = try runMakeAppcast(shortVersion: "0.3.1", build: "4", minOS: "13.0", payloadText: "DMG-v0.3.1-withdrawn")
        let r32 = try runMakeAppcast(shortVersion: "0.3.2", build: "5", minOS: "13.0", payloadText: "DMG-v0.3.2-deleted")
        let parsed3 = try AppcastParser.parse(data: Data(contentsOf: r3.appcastURL)).first!
        let parsed31 = try AppcastParser.parse(data: Data(contentsOf: r31.appcastURL)).first!
        let parsed32 = try AppcastParser.parse(data: Data(contentsOf: r32.appcastURL)).first!

        // 模拟一份历史 appcast 同时包含 v0.3.0（含未知/额外 Sparkle 标签）、v0.3.1、v0.3.2 及重复的 v0.3.0
        let combinedPrevXML = """
            <?xml version="1.0" encoding="utf-8"?>
            <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
              <channel>
                <title>Doorman</title>
                <item>
                  <title>Doorman 0.3.2</title>
                  <sparkle:version>5</sparkle:version>
                  <sparkle:shortVersionString>0.3.2</sparkle:shortVersionString>
                  <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
                  <enclosure url="\(parsed32.downloadURL.absoluteString)" length="\(parsed32.contentLength)" sparkle:edSignature="\(parsed32.edSignature)" type="application/octet-stream"/>
                </item>
                <item>
                  <title>Doorman 0.3.1</title>
                  <sparkle:version>4</sparkle:version>
                  <sparkle:shortVersionString>0.3.1</sparkle:shortVersionString>
                  <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
                  <enclosure url="\(parsed31.downloadURL.absoluteString)" length="\(parsed31.contentLength)" sparkle:edSignature="\(parsed31.edSignature)" type="application/octet-stream"/>
                </item>
                <item>
                  <title>Doorman 0.3.0</title>
                  <sparkle:version>3</sparkle:version>
                  <sparkle:shortVersionString>0.3.0</sparkle:shortVersionString>
                  <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
                  <sparkle:phasedRolloutInterval>86400</sparkle:phasedRolloutInterval>
                  <sparkle:futureCompatibilityFlag>preserve-me</sparkle:futureCompatibilityFlag>
                  <enclosure url="\(parsed3.downloadURL.absoluteString)" length="\(parsed3.contentLength)" sparkle:edSignature="\(parsed3.edSignature)" type="application/octet-stream"/>
                </item>
                <item>
                  <title>Doorman 0.3.0 duplicate</title>
                  <sparkle:version>3</sparkle:version>
                  <sparkle:shortVersionString>0.3.0</sparkle:shortVersionString>
                  <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
                  <enclosure url="\(parsed3.downloadURL.absoluteString)" length="\(parsed3.contentLength)" sparkle:edSignature="\(parsed3.edSignature)" type="application/octet-stream"/>
                </item>
              </channel>
            </rss>
            """
        let combinedPrevURL = workDir.appendingPathComponent("prev-combined.xml")
        try combinedPrevXML.write(to: combinedPrevURL, atomically: true, encoding: .utf8)

        // 线上在架列表不含已删除的 v0.3.2；且显式撤回 v0.3.1；只剩 v0.3.0 有效在架
        let publishedBefore4 = workDir.appendingPathComponent("published-before-4.txt")
        try [r2.downloadURL.absoluteString, r3.downloadURL.absoluteString, r31.downloadURL.absoluteString]
            .joined(separator: "\n")
            .write(to: publishedBefore4, atomically: true, encoding: .utf8)

        // 4. 发布 v0.4.0 (build 6, 提高最低系统到 macOS 14.0)
        let r4 = try runMakeAppcast(
            shortVersion: "0.4.0",
            build: "6",
            minOS: "14.0",
            payloadText: "DMG-v0.4.0-build6-macOS14",
            previousAppcast: combinedPrevURL,
            publishedURLsFile: publishedBefore4,
            withdrawnVersions: "v0.3.1"
        )

        let appcastV4Data = try Data(contentsOf: r4.appcastURL)
        let appcastV4Text = String(decoding: appcastV4Data, as: UTF8.self)
        let itemsAfter4 = try AppcastParser.parse(data: appcastV4Data)
        // 必须仅包含 v0.4.0 (build 6, minOS 14.0) 与去重后仍有效在架的 v0.3.0 (build 3, minOS 13.0)，
        // 绝不重发已删 v0.3.2 或已撤回 v0.3.1，且原样保留历史条目中的未知/额外 Sparkle 标签
        #expect(itemsAfter4.map(\.version) == ["6", "3"])
        #expect(itemsAfter4.map(\.shortVersion) == ["0.4.0", "0.3.0"])
        #expect(appcastV4Text.contains("<sparkle:phasedRolloutInterval>86400</sparkle:phasedRolloutInterval>"))
        #expect(appcastV4Text.contains("<sparkle:futureCompatibilityFlag>preserve-me</sparkle:futureCompatibilityFlag>"))

        // 5. 再发布 v0.5.0 (build 7, minOS 14.0 + 仅 arm64)：同时保留 v0.5.0 (arm64/14)、v0.4.0 (universal/14)、v0.3.0 (universal/13)
        let publishedBefore5 = workDir.appendingPathComponent("published-before-5.txt")
        try [r3.downloadURL.absoluteString, r4.downloadURL.absoluteString]
            .joined(separator: "\n")
            .write(to: publishedBefore5, atomically: true, encoding: .utf8)
        let r5 = try runMakeAppcast(
            shortVersion: "0.5.0",
            build: "7",
            minOS: "14.0",
            payloadText: "DMG-v0.5.0-build7-arm64",
            hardware: "arm64",
            previousAppcast: r4.appcastURL,
            publishedURLsFile: publishedBefore5
        )
        let appcastV5Data = try Data(contentsOf: r5.appcastURL)
        let itemsAfter5 = try AppcastParser.parse(data: appcastV5Data)
        #expect(itemsAfter5.map(\.version) == ["7", "6", "3"])

        // 6. 端到端真实客户端选择 + 预下载 + Ed25519 验签（直接消费脚本生成的 appcastV5Data）
        func runClientUpdater(osVersion: String, supportsARM64: Bool) async -> UpdateStatus {
            let transport = FakeUpdateTransport()
            transport.setFeedResult(.success(appcastV5Data))
            transport.registerPayload(r3.dmgData, for: r3.downloadURL)
            transport.registerPayload(r4.dmgData, for: r4.downloadURL)
            transport.registerPayload(r5.dmgData, for: r5.downloadURL)

            let cacheDir = workDir.appendingPathComponent("cache-\(osVersion)-\(supportsARM64)", isDirectory: true)
            let updater = AppUpdater(
                configuration: AppUpdater.Configuration(
                    feedURL: URL(string: "https://updates.doorman.test/appcast.xml")!,
                    publicKeyBase64: publicKeyB64,
                    host: UpdateHostEnvironment(
                        currentVersion: "1",
                        currentShortVersion: "0.1.0",
                        osVersion: osVersion,
                        supportsARM64: supportsARM64
                    ),
                    checkInterval: 86_400,
                    startupDelay: 5,
                    baseRetryDelay: 900
                ),
                transport: transport,
                cacheStore: UpdateCacheStore(directoryURL: cacheDir),
                sparkleInstaller: FakeSparkleInstaller(),
                preferences: FakeUpdatePreferences(automaticChecks: true, automaticallyPredownloads: true),
                enableTimers: false
            )
            updater.start()
            return await updater.performCheck(userInitiated: false)
        }

        // macOS 13.6 旧系统：直达仍兼容且未撤回的 v0.3.0 (build 3)
        let statusMacOS13 = await runClientUpdater(osVersion: "13.6.0", supportsARM64: true)
        #expect(statusMacOS13.readyTarget?.version == "3")
        #expect(statusMacOS13.readyTarget?.shortVersion == "0.3.0")

        // Intel macOS 14.5：跳过 arm64-only 的 v0.5.0，直达通用版 v0.4.0 (build 6)
        let statusIntel14 = await runClientUpdater(osVersion: "14.5.0", supportsARM64: false)
        #expect(statusIntel14.readyTarget?.version == "6")
        #expect(statusIntel14.readyTarget?.shortVersion == "0.4.0")

        // Apple Silicon macOS 14.5：直达最新版 v0.5.0 (build 7)
        let statusArm14 = await runClientUpdater(osVersion: "14.5.0", supportsARM64: true)
        #expect(statusArm14.readyTarget?.version == "7")
        #expect(statusArm14.readyTarget?.shortVersion == "0.5.0")
    }
}
