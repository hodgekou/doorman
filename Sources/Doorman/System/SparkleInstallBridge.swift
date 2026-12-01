import AppKit
import DoormanCore
import Foundation
import Sparkle

/// Sparkle 本地交接安装结果。
enum SparkleInstallOutcome: Equatable, Sendable {
    /// Sparkle 已接管安装并触发退出重启（正常情况下进程会随即终止）。
    case handedOffForRelaunch
    /// 用户取消了系统授权弹窗等交互，保留缓存供稍后重试。
    case cancelled
    /// 签名、归档或版本校验失败：调用方应清除本地缓存并允许重新下载。
    case invalidArchive(String)
    /// 其他安装失败（如权限不足、从 DMG 运行、App Translocation 等）：保留缓存并提示用户。
    case failed(String)
}

@MainActor
protocol SparkleInstalling: AnyObject {
    func installPreparedUpdate(
        target: UpdateTarget,
        archiveURL: URL,
        onProgress: @escaping @MainActor (Double?) -> Void
    ) async -> SparkleInstallOutcome
}

/// 复用原 Sparkle 框架（`SPUUpdater` + 自定义 `SPUUserDriver` + `SPUUpdaterDelegate`）
/// 完成本地预下载归档的二次验签、解压、提权、原子替换与重启。
///
/// 关键约束：
/// - 绝不修改 `SUEnableAutomaticChecks` / `SUAutomaticallyUpdate` 等用户持久化偏好；
/// - 非交接期间通过 `updater(_:mayPerformUpdateCheck:error:)` 拦截一切 Sparkle 自发检查与静默安装；
/// - 仅在用户显式确认且通过安装前复查后，启动一次性 `127.0.0.1` 本地交接服务驱动 Sparkle 安装。
@MainActor
final class LiveSparkleInstallBridge: NSObject, SparkleInstalling, SPUUpdaterDelegate {
    private let hostBundle: Bundle
    private var updater: SPUUpdater?
    private var userDriver: AutoConfirmSparkleUserDriver?

    private var activeServer: LocalSparkleHandoffServer?
    private var activeContinuation: CheckedContinuation<SparkleInstallOutcome, Never>?
    private var progressHandler: (@MainActor (Double?) -> Void)?
    private var didInvokeRelaunch = false
    private var lastReportedError: NSError?

    init(hostBundle: Bundle = .main) {
        self.hostBundle = hostBundle
        super.init()
    }

    func installPreparedUpdate(
        target: UpdateTarget,
        archiveURL: URL,
        onProgress: @escaping @MainActor (Double?) -> Void
    ) async -> SparkleInstallOutcome {
        guard activeContinuation == nil else {
            return .failed(L("已有更新安装正在进行中。"))
        }

        let server: LocalSparkleHandoffServer
        do {
            server = try LocalSparkleHandoffServer(target: target, archiveURL: archiveURL)
            try await server.start()
        } catch {
            return .failed(L("无法启动本地更新交接服务：%@", error.localizedDescription))
        }

        let sparkleUpdater: SPUUpdater
        do {
            sparkleUpdater = try ensureUpdaterStarted()
        } catch {
            server.stop()
            return .failed(L("无法启动 Sparkle 更新引擎：%@", error.localizedDescription))
        }

        activeServer = server
        progressHandler = onProgress
        didInvokeRelaunch = false
        lastReportedError = nil

        return await withCheckedContinuation { continuation in
            activeContinuation = continuation
            sparkleUpdater.checkForUpdates()
        }
    }

    private func ensureUpdaterStarted() throws -> SPUUpdater {
        if let updater {
            return updater
        }
        let driver = AutoConfirmSparkleUserDriver(
            onProgress: { [weak self] progress in
                self?.progressHandler?(progress)
            },
            onError: { [weak self] error in
                self?.lastReportedError = error as NSError
            },
            onRelaunchTriggered: { [weak self] in
                self?.didInvokeRelaunch = true
            }
        )
        let newUpdater = SPUUpdater(
            hostBundle: hostBundle,
            applicationBundle: hostBundle,
            userDriver: driver,
            delegate: self
        )
        try newUpdater.start()
        self.userDriver = driver
        self.updater = newUpdater
        return newUpdater
    }

    private func finishActiveInstall(with outcome: SparkleInstallOutcome) {
        activeServer?.stop()
        activeServer = nil
        progressHandler = nil
        let continuation = activeContinuation
        activeContinuation = nil
        continuation?.resume(returning: outcome)
    }

    private func classify(error: NSError) -> SparkleInstallOutcome {
        if error.domain == SUSparkleErrorDomain {
            switch SUError(rawValue: OSStatus(error.code)) {
            case .installationCanceledError:
                return .cancelled
            case .signatureError, .validationError, .unarchivingError, .downgradeError, .notValidUpdateError:
                return .invalidArchive(error.localizedDescription)
            default:
                return .failed(error.localizedDescription)
            }
        }
        return .failed(error.localizedDescription)
    }

    // MARK: - SPUUpdaterDelegate

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        // 仅允许我们显式发起的本地交接安装；拦截所有 Sparkle 后台自动检查，防止静默安装或重复请求
        guard activeServer != nil, updateCheck == .updates else {
            throw NSError(
                domain: "dev.doorman.Doorman.Updater",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Background checks are managed by Doorman AppUpdater"]
            )
        }
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        activeServer?.appcastURL.absoluteString
    }

    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        false
    }

    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate item: SUAppcastItem) -> Bool {
        false
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void)
        -> Bool
    {
        false
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        didInvokeRelaunch = true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        lastReportedError = error as NSError
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        guard activeContinuation != nil else { return }
        if didInvokeRelaunch && error == nil {
            finishActiveInstall(with: .handedOffForRelaunch)
            return
        }
        if let nsError = (error as NSError?) ?? lastReportedError {
            finishActiveInstall(with: classify(error: nsError))
            return
        }
        if didInvokeRelaunch {
            finishActiveInstall(with: .handedOffForRelaunch)
        } else {
            finishActiveInstall(with: .cancelled)
        }
    }
}

/// 专用于「用户已确认安装」后的无多余弹窗 Sparkle UserDriver：
/// 自动确认下载/解压/安装重启并回调进度，不拦截系统授权对话框，不产生额外冗余确认窗口。
@MainActor
private final class AutoConfirmSparkleUserDriver: NSObject, SPUUserDriver {
    private let onProgress: @MainActor (Double?) -> Void
    private let onError: @MainActor (Error) -> Void
    private let onRelaunchTriggered: @MainActor () -> Void
    private var expectedLength: UInt64 = 0
    private var receivedLength: UInt64 = 0

    init(
        onProgress: @escaping @MainActor (Double?) -> Void,
        onError: @escaping @MainActor (Error) -> Void,
        onRelaunchTriggered: @escaping @MainActor () -> Void
    ) {
        self.onProgress = onProgress
        self.onError = onError
        self.onRelaunchTriggered = onRelaunchTriggered
        super.init()
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        onProgress(nil)
    }

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard !appcastItem.isInformationOnlyUpdate else {
            reply(.dismiss)
            return
        }
        reply(.install)
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}

    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        onError(error)
        acknowledgement()
    }

    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        onError(error)
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        expectedLength = 0
        receivedLength = 0
        onProgress(0)
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        expectedLength = expectedContentLength
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        receivedLength += length
        if expectedLength > 0 {
            let ratio = min(0.5, Double(receivedLength) / Double(expectedLength) * 0.5)
            onProgress(ratio)
        }
    }

    func showDownloadDidStartExtractingUpdate() {
        onProgress(0.5)
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        let clamped = min(max(progress, 0), 1)
        onProgress(0.5 + clamped * 0.45)
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        onProgress(1.0)
        onRelaunchTriggered()
        NSApp.activate(ignoringOtherApps: true)
        reply(.install)
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        onProgress(1.0)
        onRelaunchTriggered()
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        onRelaunchTriggered()
        acknowledgement()
    }

    func dismissUpdateInstallation() {}
}
