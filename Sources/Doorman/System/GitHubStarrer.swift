import Darwin
import Foundation

/// 通过本机已登录的 GitHub CLI（`gh`）为当前项目一键点 Star。
///
/// 安全约定：
/// - 仓库目标严格来自内置 `Product.current` 白名单，不接收任意外部仓库名。
/// - 纯 argv 数组调用 `gh`，不经过任何 shell 拼接。
/// - 标准输入/输出/错误全部重定向到空设备，不打印或透传任何凭证。
/// - 带短超时（默认 5 秒）；任意不可用情况都返回 `false`，由调用方静默降级到默认浏览器。
enum GitHubStarrer {
    static let defaultTimeout: TimeInterval = 5

    static let standardSearchPaths = [
        "/opt/homebrew/bin/gh",
        "/usr/local/bin/gh",
    ]

    /// 构造传给 `gh` 的纯 argv 参数列表（仅接受内置 Product 白名单）。
    static func arguments(for product: Product = .current) -> [String] {
        ["api", "-X", "PUT", "user/starred/\(product.repositorySlug)", "--silent"]
    }

    /// 按固定常见路径 + `PATH` 查找可执行的 `gh`。
    static func findGHBinary(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isExecutable: (String) -> Bool = defaultIsExecutable
    ) -> URL? {
        var seen = Set<String>()
        var candidates = standardSearchPaths
        if let pathValue = environment["PATH"] {
            for entry in pathValue.split(separator: ":", omittingEmptySubsequences: true) {
                let trimmed = String(entry)
                let joined = trimmed.hasSuffix("/") ? "\(trimmed)gh" : "\(trimmed)/gh"
                candidates.append(joined)
            }
        }
        for path in candidates where seen.insert(path).inserted {
            if isExecutable(path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    /// 为当前项目（`Product.current`）尝试执行 `gh` 一键 Star。
    /// 返回 `true` 表示 `gh` 正常退出且退出码为 0；其余所有情况（未装、未登录、缺权限、超时、网络错误等）返回 `false`。
    static func starCurrentRepository(
        timeout: TimeInterval = defaultTimeout,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isExecutable: (String) -> Bool = defaultIsExecutable
    ) async -> Bool {
        guard let binary = findGHBinary(environment: environment, isExecutable: isExecutable) else {
            return false
        }
        var childEnv = environment
        childEnv["GH_PROMPT_DISABLED"] = "1"
        childEnv["NO_COLOR"] = "1"
        return await runProcess(
            executableURL: binary,
            arguments: arguments(for: .current),
            environment: childEnv,
            timeout: timeout
        )
    }

    /// 以纯 argv 运行子进程，带超时保护。超时或任意启动/退出异常均返回 `false`。
    static func runProcess(
        executableURL: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval = defaultTimeout
    ) async -> Bool {
        guard timeout > 0 else { return false }
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let state = ProcessRunState()
        return await withCheckedContinuation { continuation in
            let timeoutWork = DispatchWorkItem {
                guard state.markTimedOutAndCheckShouldTerminate() else { return }
                if process.isRunning {
                    process.terminate()
                    let pid = process.processIdentifier
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                        if process.isRunning, pid > 0 {
                            kill(pid, SIGKILL)
                        }
                    }
                }
            }
            state.attach(continuation: continuation, timeoutWork: timeoutWork)

            process.terminationHandler = { finished in
                let succeeded = finished.terminationReason == .exit && finished.terminationStatus == 0
                state.finish(succeeded: succeeded)
            }

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout, execute: timeoutWork)

            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                state.finish(succeeded: false)
            }
        }
    }

    private static func defaultIsExecutable(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }
}

/// 保证异步进程结果只 resume 一次，并在正常结束与超时之间互斥。
private final class ProcessRunState: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<Bool, Never>?
    private var timeoutWork: DispatchWorkItem?

    func attach(continuation: CheckedContinuation<Bool, Never>, timeoutWork: DispatchWorkItem) {
        lock.lock()
        self.continuation = continuation
        self.timeoutWork = timeoutWork
        lock.unlock()
    }

    func finish(succeeded: Bool) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        let work = timeoutWork
        timeoutWork = nil
        lock.unlock()

        work?.cancel()
        cont?.resume(returning: succeeded)
    }

    func markTimedOutAndCheckShouldTerminate() -> Bool {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return false
        }
        finished = true
        let cont = continuation
        continuation = nil
        timeoutWork = nil
        lock.unlock()

        cont?.resume(returning: false)
        return true
    }
}
