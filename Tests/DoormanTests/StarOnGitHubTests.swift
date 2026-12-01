import AppKit
import DoormanCore
import Foundation
import Testing

@testable import Doorman

// MARK: - 轻量测试替身

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

@MainActor
private final class StarHarness {
    let notifier = FakeNotifier()
    let starCounter = CounterBox()
    private(set) var openedURLs: [String] = []
    private(set) var savedSettings: [AppSettings] = []
    let model: AppModel

    init(
        starredSelf: Bool = false,
        language: AppLanguage = .zhHans,
        noticeDuration: Duration? = nil,
        starBehavior: @escaping @Sendable () async -> Bool
    ) {
        var settings = AppSettings()
        settings.onboardingCompleted = true
        settings.language = language
        settings.starredSelf = starredSelf

        let notifier = self.notifier
        let starCounter = self.starCounter
        var harnessBox: StarHarness?

        let deps = AppModel.Dependencies(
            scanner: FakeScanner(),
            sessionObserver: FakeSessionObserver(),
            overlay: FakeOverlay(),
            notifier: notifier,
            makeLockMethod: { _ in FakeLockMethod() },
            now: { .now },
            date: { Date(timeIntervalSince1970: 1_700_000_000) },
            lastInputAt: { $0 },
            secondsSinceLastInput: { 0 },
            bluetoothPermission: { .granted },
            accessibilityTrusted: { true },
            loginItemEnabled: { false },
            saveSettings: { harnessBox?.savedSettings.append($0) },
            saveLog: { _ in },
            notificationCenter: NotificationCenter(),
            isWindowVisible: { _ in false },
            starRepository: {
                _ = starCounter.increment()
                return await starBehavior()
            },
            openExternalURL: { url in
                harnessBox?.openedURLs.append(url)
            },
            starNoticeDuration: noticeDuration
        )

        self.model = AppModel(initialSettings: settings, dependencies: deps, autoStart: false)
        harnessBox = self
    }
}

// MARK: - 测试套件

@Suite("Star on GitHub", .serialized)
struct StarOnGitHubTests {
    // MARK: 白名单与 gh 命令构造

    @Test("仅使用内置白名单仓库并生成纯 argv 参数")
    func whitelistAndPureArgv() {
        #expect(Product.current == .doorman)
        #expect(Product.current.repositorySlug == "hodgekou/doorman")
        #expect(Product.current.repository == "https://github.com/hodgekou/doorman")
        #expect(
            GitHubStarrer.arguments() == [
                "api", "-X", "PUT", "user/starred/hodgekou/doorman", "--silent",
            ]
        )
    }

    @Test("按 Homebrew -> /usr/local -> PATH 顺序查找可执行 gh")
    func findGHBinarySearchOrder() {
        let env = ["PATH": "/custom/bin/:/usr/bin"]

        let homebrew = GitHubStarrer.findGHBinary(environment: env) {
            $0 == "/opt/homebrew/bin/gh" || $0 == "/usr/local/bin/gh" || $0 == "/custom/bin/gh"
        }
        #expect(homebrew?.path == "/opt/homebrew/bin/gh")

        let usrLocal = GitHubStarrer.findGHBinary(environment: env) {
            $0 == "/usr/local/bin/gh" || $0 == "/custom/bin/gh"
        }
        #expect(usrLocal?.path == "/usr/local/bin/gh")

        let fromPath = GitHubStarrer.findGHBinary(environment: env) {
            $0 == "/custom/bin/gh"
        }
        #expect(fromPath?.path == "/custom/bin/gh")

        let missing = GitHubStarrer.findGHBinary(environment: env) { _ in false }
        #expect(missing == nil)
    }

    @Test("子进程运行器：退出码 0 成功，非 0 失败，超时终止并失败")
    func runProcessExitAndTimeout() async {
        let ok = await GitHubStarrer.runProcess(
            executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            arguments: [],
            timeout: 2
        )
        #expect(ok == true)

        let failed = await GitHubStarrer.runProcess(
            executableURL: URL(fileURLWithPath: "/usr/bin/false"),
            arguments: [],
            timeout: 2
        )
        #expect(failed == false)

        let start = ContinuousClock.now
        let timedOut = await GitHubStarrer.runProcess(
            executableURL: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["10"],
            timeout: 0.15
        )
        let elapsed = ContinuousClock.now - start
        #expect(timedOut == false)
        #expect(elapsed < .seconds(2))

        let missingBinary = await GitHubStarrer.runProcess(
            executableURL: URL(fileURLWithPath: "/nonexistent/doorman-gh-missing"),
            arguments: [],
            timeout: 1
        )
        #expect(missingBinary == false)
    }

    // MARK: 持久化与初始态

    @Test("starredSelf 默认为 false，兼容老版本 JSON 并正确持久化")
    func settingsStarredSelfPersistence() throws {
        let fresh = AppSettings()
        #expect(fresh.starredSelf == false)

        let legacyJSON = Data(#"{"onboardingCompleted":true,"presentRSSI":-60}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(AppSettings.self, from: legacyJSON)
        #expect(decodedLegacy.starredSelf == false)
        #expect(decodedLegacy.onboardingCompleted == true)

        let suiteName = "dev.doorman.tests.star.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var toSave = AppSettings()
        toSave.starredSelf = true
        toSave.save(to: defaults)

        let reloaded = AppSettings.load(from: defaults)
        #expect(reloaded.starredSelf == true)
    }

    @Test("打开 About 页初始态不发起任何网络/gh 请求，仅读取本地 starredSelf")
    @MainActor
    func openingAboutDoesNotFetchNetwork() {
        let harness = StarHarness(starredSelf: true) { true }
        harness.model.settingsSection = .about

        #expect(harness.model.starredSelf == true)
        #expect(harness.model.isStarringSelf == false)
        #expect(harness.starCounter.count == 0)
        #expect(harness.openedURLs.isEmpty)
    }

    // MARK: 核心交互流程

    @Test("未 Star 时一键 Star 成功：切为已点 Star、持久化并展示感谢提示，不打开浏览器")
    @MainActor
    func starSuccessPersistsAndShowsFeedback() async {
        let harness = StarHarness(starredSelf: false) { true }

        let result = await harness.model.performStarOnGitHub()

        #expect(result == true)
        #expect(harness.model.isStarringSelf == false)
        #expect(harness.model.starredSelf == true)
        #expect(harness.model.starSuccessNoticeVisible == true)
        #expect(harness.starCounter.count == 1)
        #expect(harness.savedSettings.last?.starredSelf == true)
        #expect(harness.openedURLs.isEmpty)
        #expect(harness.notifier.posted.isEmpty)
    }

    @Test("从原生顶部菜单一键 Star 成功时额外发送温和通知（中英文）")
    @MainActor
    func starSuccessFromNativeMenuPostsNotification() async {
        let previous = L10n.current
        defer { L10n.current = previous }

        let zhHarness = StarHarness(starredSelf: false, language: .zhHans) { true }
        let zhResult = await zhHarness.model.performStarOnGitHub(notifyOnSuccess: true)

        #expect(zhResult == true)
        #expect(zhHarness.model.starredSelf == true)
        #expect(zhHarness.notifier.posted.count == 1)
        #expect(zhHarness.notifier.posted.first?.id == "star-success")
        #expect(zhHarness.notifier.posted.first?.body == "感谢支持！已为 Doorman 点亮 Star")

        let enHarness = StarHarness(starredSelf: false, language: .en) { true }
        let enResult = await enHarness.model.performStarOnGitHub(notifyOnSuccess: true)

        #expect(enResult == true)
        #expect(enHarness.notifier.posted.count == 1)
        #expect(enHarness.notifier.posted.first?.body == "Thanks! Starred Doorman on GitHub.")
    }

    @Test("gh 不可用/失败时静默降级打开浏览器，不弹报错也不标记 starredSelf")
    @MainActor
    func starFailureSilentlyFallsBackToBrowser() async {
        let harness = StarHarness(starredSelf: false) { false }

        let result = await harness.model.performStarOnGitHub(notifyOnSuccess: true)

        #expect(result == false)
        #expect(harness.model.isStarringSelf == false)
        #expect(harness.model.starredSelf == false)
        #expect(harness.model.starSuccessNoticeVisible == false)
        #expect(harness.starCounter.count == 1)
        #expect(harness.openedURLs == [Product.current.repository])
        #expect(harness.notifier.posted.isEmpty)
        #expect(harness.savedSettings.isEmpty)
    }

    @Test("执行中防重复点击：并发触发只调用一次 gh")
    @MainActor
    func preventsDuplicateClickWhileStarring() async {
        let gate = AsyncGate()
        let harness = StarHarness(starredSelf: false) {
            await gate.wait()
            return true
        }

        harness.model.starOnGitHub()
        #expect(harness.model.isStarringSelf == true)

        // 执行中再次点击主按钮或菜单均应被忽略
        harness.model.starOnGitHub()
        let duplicateResult = await harness.model.performStarOnGitHub()
        #expect(duplicateResult == false)

        await gate.open()
        // 等待后台 Task 在 MainActor 完成
        for _ in 0..<50 where harness.model.isStarringSelf {
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(harness.model.isStarringSelf == false)
        #expect(harness.model.starredSelf == true)
        #expect(harness.starCounter.count == 1)
    }

    @Test("已 Star 状态下再次点击直接用浏览器打开仓库，不调用 gh 且不取消 Star")
    @MainActor
    func clickingWhenAlreadyStarredOpensBrowserDirectly() async {
        let harness = StarHarness(starredSelf: true) { true }

        let result = await harness.model.performStarOnGitHub()

        #expect(result == false)
        #expect(harness.model.starredSelf == true)
        #expect(harness.starCounter.count == 0)
        #expect(harness.openedURLs == [Product.current.repository])
    }

    @Test("右侧外链按钮始终直接打开浏览器，无论是否已 Star")
    @MainActor
    func openRepositoryButtonAlwaysOpensBrowser() {
        let unstarred = StarHarness(starredSelf: false) { true }
        unstarred.model.openRepositoryInBrowser()
        #expect(unstarred.starCounter.count == 0)
        #expect(unstarred.openedURLs == [Product.current.repository])

        let starred = StarHarness(starredSelf: true) { true }
        starred.model.openRepositoryInBrowser()
        #expect(starred.starCounter.count == 0)
        #expect(starred.openedURLs == [Product.current.repository])
    }

    @Test("成功感谢提示在设定时长后自动收起")
    @MainActor
    func successNoticeAutoHidesAfterDuration() async {
        let harness = StarHarness(starredSelf: false, noticeDuration: .milliseconds(30)) { true }

        _ = await harness.model.performStarOnGitHub()
        #expect(harness.model.starSuccessNoticeVisible == true)

        for _ in 0..<50 where harness.model.starSuccessNoticeVisible {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(harness.model.starSuccessNoticeVisible == false)
    }

    // MARK: 双语及日语文案规范

    @Test("中英双语文案与设计规范逐字一致，且日文表齐全")
    func bilingualAndJapaneseCopyMatchesSpec() {
        let expected: [(zh: String, en: String)] = [
            ("给 Doorman 点个 Star", "Star Doorman on GitHub"),
            ("支持 Doorman", "Support Doorman"),
            ("觉得好用？在 GitHub 点个 Star，帮助更多人发现它", "Enjoying Doorman? A GitHub star helps others discover it."),
            ("点个 Star", "Star on GitHub"),
            ("正在点 Star…", "Starring…"),
            ("已点 Star", "Starred"),
            ("在浏览器中打开 GitHub 仓库", "Open repository in browser"),
            ("感谢支持！已为 Doorman 点亮 Star", "Thanks! Starred Doorman on GitHub."),
        ]

        let previous = L10n.current
        defer { L10n.current = previous }

        for item in expected {
            L10n.current = .zh
            #expect(L(item.zh) == item.zh)

            L10n.current = .en
            #expect(L(item.zh) == item.en)

            L10n.current = .ja
            let ja = L(item.zh)
            #expect(!ja.isEmpty)
            #expect(ja != item.zh)
        }

        // 旧文案已替换，不应残留在翻译表中
        #expect(L10nTables.en["GitHub 仓库"] == nil)
        #expect(L10nTables.ja["GitHub 仓库"] == nil)
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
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
