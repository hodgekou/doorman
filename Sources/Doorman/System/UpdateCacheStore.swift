import DoormanCore
import Foundation

/// 持久化在本地缓存目录中的预下载更新元数据。
struct CachedUpdateManifest: Codable, Equatable, Sendable {
    let target: UpdateTarget
    let fileName: String
    let sha256: String
    let cachedAt: Date
}

/// 已通过完整性与 Ed25519 签名校验的本地缓存更新。
struct CachedPreparedUpdate: Equatable, Sendable {
    let target: UpdateTarget
    let archiveURL: URL
    let sha256: String
    let cachedAt: Date
}

/// 管理后台预下载完整更新包的本地缓存、原子提交、签名复核与孤儿/过期文件清理。
///
/// 磁盘布局（默认 `~/Library/Caches/<bundle-id>/PreparedUpdates/`）：
/// - `manifest.json`：唯一已提交缓存的原子清单
/// - `update-<version>-<sha256前12位>.dmg`：已验签的完整归档
/// - `staging-<uuid>.tmp`：下载中的临时文件，未验签前绝不进入 manifest
final class UpdateCacheStore: @unchecked Sendable {
    let directoryURL: URL
    private let fileManager: FileManager
    private let lock = NSLock()

    private static let manifestFileName = "manifest.json"
    private static let stagingPrefix = "staging-"
    private static let archivePrefix = "update-"

    init(directoryURL: URL? = nil, bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "dev.doorman.Doorman", fileManager: FileManager = .default) {
        self.fileManager = fileManager
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let caches =
                fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
            self.directoryURL =
                caches
                .appendingPathComponent(bundleIdentifier, isDirectory: true)
                .appendingPathComponent("PreparedUpdates", isDirectory: true)
        }
    }

    /// 创建独立的临时下载路径，确保并发或中断下载不会污染已提交缓存。
    func makeStagingFileURL() throws -> URL {
        try withLock {
            try ensureDirectory()
            return directoryURL.appendingPathComponent("\(Self.stagingPrefix)\(UUID().uuidString).tmp")
        }
    }

    /// 删除单次失败或取消下载产生的临时文件。
    func removeStagingFile(_ url: URL) {
        withLock {
            try? fileManager.removeItem(at: url)
        }
    }

    /// 清理残留临时文件与未被引用的旧版归档。
    /// 若传入 `keepManifestFile = true`，仅保留当前有效 manifest 引用的归档。
    func cleanupOrphans() {
        withLock {
            guard fileManager.fileExists(atPath: directoryURL.path) else { return }
            let keptArchive = readManifestUnlocked()?.fileName
            removeUnreferencedFilesUnlocked(keepingArchiveName: keptArchive, removeAllStaging: true)
        }
    }

    /// 读取并完整校验本地缓存（版本是否仍新于当前版本、是否兼容当前系统、文件大小、SHA-256、Ed25519 签名）。
    /// - 过期（≤ 当前版本）或损坏/验签失败时自动清理，返回 `nil`。
    func loadValidUpdate(
        host: UpdateHostEnvironment,
        publicKeyBase64: String
    ) -> CachedPreparedUpdate? {
        withLock {
            guard let manifest = readManifestUnlocked() else {
                // 清单缺失或损坏：清理孤立归档
                removeUnreferencedFilesUnlocked(keepingArchiveName: nil, removeAllStaging: false)
                return nil
            }

            // 已升级到该版本或更高版本，或与当前宿主机不兼容：清理过期缓存
            guard UpdateSelection.isCompatible(manifest.target, host: host),
                UpdateVersion.isNewer(manifest.target.version, than: host.currentVersion)
            else {
                clearAllUnlocked()
                return nil
            }

            let archiveURL = directoryURL.appendingPathComponent(manifest.fileName)
            do {
                _ = try UpdateSignatureVerifier.verify(
                    fileURL: archiveURL,
                    expectedLength: manifest.target.contentLength,
                    signatureBase64: manifest.target.edSignature,
                    publicKeyBase64: publicKeyBase64,
                    expectedSHA256: manifest.sha256
                )
                return CachedPreparedUpdate(
                    target: manifest.target,
                    archiveURL: archiveURL,
                    sha256: manifest.sha256,
                    cachedAt: manifest.cachedAt
                )
            } catch {
                // 缓存被篡改、截断或缺失：立刻清除损坏缓存，允许后续重新下载恢复
                clearAllUnlocked()
                return nil
            }
        }
    }

    /// 在安装前对指定已缓存更新再次执行磁盘存在性、大小、SHA-256 与 Ed25519 签名复核。
    func revalidateCachedUpdate(
        _ cached: CachedPreparedUpdate,
        publicKeyBase64: String
    ) throws {
        try withLock {
            _ = try UpdateSignatureVerifier.verify(
                fileURL: cached.archiveURL,
                expectedLength: cached.target.contentLength,
                signatureBase64: cached.target.edSignature,
                publicKeyBase64: publicKeyBase64,
                expectedSHA256: cached.sha256
            )
        }
    }

    /// 对临时下载文件做完整大小 + Ed25519 签名验证，通过后原子提交为最新缓存并清理旧版归档。
    /// 验签失败时立即删除临时文件且不破坏已有缓存。
    func commitDownload(
        stagingURL: URL,
        target: UpdateTarget,
        publicKeyBase64: String,
        now: Date = Date()
    ) throws -> CachedPreparedUpdate {
        try withLock {
            try ensureDirectory()
            let digest: String
            do {
                digest = try UpdateSignatureVerifier.verify(
                    fileURL: stagingURL,
                    expectedLength: target.contentLength,
                    signatureBase64: target.edSignature,
                    publicKeyBase64: publicKeyBase64
                )
            } catch {
                try? fileManager.removeItem(at: stagingURL)
                throw error
            }

            let sanitizedVersion = Self.sanitizeFileComponent(target.version)
            let ext = target.downloadURL.pathExtension.isEmpty ? "dmg" : Self.sanitizeFileComponent(target.downloadURL.pathExtension)
            let fileName = "\(Self.archivePrefix)\(sanitizedVersion)-\(digest.prefix(12)).\(ext)"
            let finalURL = directoryURL.appendingPathComponent(fileName)

            if finalURL.standardizedFileURL != stagingURL.standardizedFileURL {
                if fileManager.fileExists(atPath: finalURL.path) {
                    _ = try fileManager.replaceItemAt(finalURL, withItemAt: stagingURL)
                } else {
                    try fileManager.moveItem(at: stagingURL, to: finalURL)
                }
            }

            let manifest = CachedUpdateManifest(
                target: target,
                fileName: fileName,
                sha256: digest,
                cachedAt: now
            )
            let encoded = try JSONEncoder().encode(manifest)
            try encoded.write(to: manifestURL, options: .atomic)

            // 清理所有旧版归档（保留刚提交的归档与正在进行中的其他 staging 文件之外的残留）
            removeUnreferencedFilesUnlocked(keepingArchiveName: fileName, removeAllStaging: false)

            return CachedPreparedUpdate(
                target: target,
                archiveURL: finalURL,
                sha256: digest,
                cachedAt: now
            )
        }
    }

    /// 清空全部已提交缓存与残留文件（例如确认已过时或已是最新时调用）。
    func clearAll() {
        withLock {
            clearAllUnlocked()
        }
    }

    // MARK: - 内部辅助

    private var manifestURL: URL {
        directoryURL.appendingPathComponent(Self.manifestFileName)
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func ensureDirectory() throws {
        if !fileManager.fileExists(atPath: directoryURL.path) {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
    }

    private func readManifestUnlocked() -> CachedUpdateManifest? {
        guard let data = try? Data(contentsOf: manifestURL) else { return nil }
        return try? JSONDecoder().decode(CachedUpdateManifest.self, from: data)
    }

    private func clearAllUnlocked() {
        guard fileManager.fileExists(atPath: directoryURL.path) else { return }
        if let items = try? fileManager.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) {
            for item in items {
                try? fileManager.removeItem(at: item)
            }
        }
    }

    private func removeUnreferencedFilesUnlocked(keepingArchiveName: String?, removeAllStaging: Bool) {
        guard let items = try? fileManager.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) else {
            return
        }
        for item in items {
            let name = item.lastPathComponent
            if name == Self.manifestFileName, keepingArchiveName != nil {
                continue
            }
            if let keepingArchiveName, name == keepingArchiveName {
                continue
            }
            if name.hasPrefix(Self.stagingPrefix), !removeAllStaging {
                continue
            }
            try? fileManager.removeItem(at: item)
        }
    }

    private static func sanitizeFileComponent(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return result.isEmpty ? "archive" : String(result.prefix(48))
    }
}
