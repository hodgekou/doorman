import CryptoKit
import Foundation

// MARK: - 版本比较（与 Sparkle SUStandardVersionComparator 语义对齐）

/// 纯逻辑版本比较器：支持纯数字、点分数字与带字母/预发布后缀的版本号。
/// 对齐 Sparkle 标准比较规则（如 `1` < `4`、`2` < `10`、`0.3.2` < `0.4.0`、`1.0.0-beta.1` < `1.0.0`）。
public enum UpdateVersion {
    private enum PartType {
        case number
        case string
        case separator
    }

    private struct Part {
        let type: PartType
        let text: String
    }

    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let leftParts = split(lhs)
        let rightParts = split(rhs)
        let commonCount = min(leftParts.count, rightParts.count)

        for index in 0..<commonCount {
            let left = leftParts[index]
            let right = rightParts[index]

            if left.type == right.type {
                switch left.type {
                case .number:
                    let cmp = compareNumericStrings(left.text, right.text)
                    if cmp != .orderedSame { return cmp }
                case .string:
                    let cmp = left.text.compare(right.text, options: .caseInsensitive)
                    if cmp != .orderedSame { return cmp }
                case .separator:
                    continue
                }
            } else {
                // 数字段优先于非数字后缀（例如 1.0.0 > 1.0.0beta1）
                if left.type == .number, right.type == .string { return .orderedDescending }
                if left.type == .string, right.type == .number { return .orderedAscending }
                if left.type != .separator, right.type == .separator { return .orderedDescending }
                if left.type == .separator, right.type != .separator { return .orderedAscending }
            }
        }

        if leftParts.count == rightParts.count {
            return .orderedSame
        }

        let longer = leftParts.count > rightParts.count ? leftParts : rightParts
        let remaining = longer[commonCount...]
        let isLeftLonger = leftParts.count > rightParts.count

        // 如果剩余部分以非数字/连字符预发布标签开始（如 -beta.1、rc1），则更短的版本更大
        if let firstMeaningful = remaining.first(where: { $0.type != .separator || $0.text == "-" }) {
            if firstMeaningful.type == .string || firstMeaningful.text == "-" {
                return isLeftLonger ? .orderedAscending : .orderedDescending
            }
            // 剩余全为 0（如 13.0 与 13.0.0）视为相等
            let allZeros = remaining.allSatisfy { part in
                part.type == .separator || (part.type == .number && part.text.allSatisfy { $0 == "0" })
            }
            if allZeros {
                return .orderedSame
            }
            return isLeftLonger ? .orderedDescending : .orderedAscending
        }

        return .orderedSame
    }

    public static func isNewer(_ candidate: String, than baseline: String) -> Bool {
        compare(candidate, baseline) == .orderedDescending
    }

    public static func isAtLeast(_ current: String, minimum: String) -> Bool {
        compare(current, minimum) != .orderedAscending
    }

    public static func isAtMost(_ current: String, maximum: String) -> Bool {
        compare(current, maximum) != .orderedDescending
    }

    private static func split(_ raw: String) -> [Part] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var parts: [Part] = []
        var currentText = ""
        var currentType: PartType?

        func flush() {
            if let type = currentType, !currentText.isEmpty {
                parts.append(Part(type: type, text: currentText))
            }
            currentText = ""
            currentType = nil
        }

        for scalar in trimmed.unicodeScalars {
            let nextType: PartType
            if CharacterSet.decimalDigits.contains(scalar) {
                nextType = .number
            } else if CharacterSet.letters.contains(scalar) {
                nextType = .string
            } else {
                nextType = .separator
            }

            if nextType == .separator {
                flush()
                parts.append(Part(type: .separator, text: String(scalar)))
            } else if currentType == nextType {
                currentText.unicodeScalars.append(scalar)
            } else {
                flush()
                currentType = nextType
                currentText = String(scalar)
            }
        }
        flush()
        return parts
    }

    private static func compareNumericStrings(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = lhs.drop(while: { $0 == "0" })
        let b = rhs.drop(while: { $0 == "0" })
        if a.count != b.count {
            return a.count < b.count ? .orderedAscending : .orderedDescending
        }
        if a == b { return .orderedSame }
        return a < b ? .orderedAscending : .orderedDescending
    }
}

// MARK: - 更新目标与运行环境

/// Appcast 中的一个完整可安装目标（始终指向完整归档，不选用增量补丁）。
public struct UpdateTarget: Codable, Equatable, Sendable {
    public let version: String
    public let shortVersion: String
    public let title: String?
    public let downloadURL: URL
    public let contentLength: UInt64
    public let edSignature: String
    public let minimumSystemVersion: String?
    public let maximumSystemVersion: String?
    public let minimumUpdateVersion: String?
    public let hardwareRequirements: Set<String>
    public let channel: String?
    public let os: String?
    public let releaseNotesURL: URL?
    public let isCritical: Bool

    public init(
        version: String,
        shortVersion: String,
        title: String? = nil,
        downloadURL: URL,
        contentLength: UInt64,
        edSignature: String,
        minimumSystemVersion: String? = nil,
        maximumSystemVersion: String? = nil,
        minimumUpdateVersion: String? = nil,
        hardwareRequirements: Set<String> = [],
        channel: String? = nil,
        os: String? = nil,
        releaseNotesURL: URL? = nil,
        isCritical: Bool = false
    ) {
        self.version = version
        self.shortVersion = shortVersion
        self.title = title
        self.downloadURL = downloadURL
        self.contentLength = contentLength
        self.edSignature = edSignature
        self.minimumSystemVersion = minimumSystemVersion
        self.maximumSystemVersion = maximumSystemVersion
        self.minimumUpdateVersion = minimumUpdateVersion
        self.hardwareRequirements = hardwareRequirements
        self.channel = channel
        self.os = os
        self.releaseNotesURL = releaseNotesURL
        self.isCritical = isCritical
    }

    /// 面向用户展示的版本号（优先短版本号，如 `0.4.0`）。
    public var displayVersion: String {
        shortVersion.isEmpty ? version : shortVersion
    }

    /// 判断两个目标是否指向完全相同的版本与已签名归档。
    public func matchesArtifact(of other: UpdateTarget) -> Bool {
        version == other.version
            && shortVersion == other.shortVersion
            && downloadURL == other.downloadURL
            && contentLength == other.contentLength
            && edSignature == other.edSignature
    }
}

/// 当前宿主机与已安装 App 的兼容性上下文。
public struct UpdateHostEnvironment: Equatable, Sendable {
    public let currentVersion: String
    public let currentShortVersion: String
    public let osVersion: String
    public let supportsARM64: Bool
    public let allowedChannels: Set<String>
    /// 仅本地测试 fixture 允许 loopback HTTP；生产环境始终为 false（强制 HTTPS）。
    public let allowInsecureLoopbackURLs: Bool

    public init(
        currentVersion: String,
        currentShortVersion: String,
        osVersion: String,
        supportsARM64: Bool = true,
        allowedChannels: Set<String> = [],
        allowInsecureLoopbackURLs: Bool = false
    ) {
        self.currentVersion = currentVersion
        self.currentShortVersion = currentShortVersion
        self.osVersion = osVersion
        self.supportsARM64 = supportsARM64
        self.allowedChannels = allowedChannels
        self.allowInsecureLoopbackURLs = allowInsecureLoopbackURLs
    }
}

// MARK: - Appcast 解析与兼容目标选择

public enum UpdateFeedError: Error, Equatable, Sendable {
    case offline(String)
    case networkFailure(String)
    case httpStatus(Int)
    case invalidFeed(String)
    case insecureFeedURL(String)

    /// 离线或典型瞬时网络不可达：安装前复查遇到此类错误时保留本地缓存并提示稍后重试。
    public var isOfflineOrNetworkUnavailable: Bool {
        switch self {
        case .offline, .networkFailure:
            return true
        case .httpStatus, .invalidFeed, .insecureFeedURL:
            return false
        }
    }
}

/// 解析 Sparkle RSS 2.0 appcast XML，忽略 `<sparkle:deltas>` 增量节点，只提取完整目标。
public enum AppcastParser {
    public static func parse(data: Data) throws -> [UpdateTarget] {
        let delegate = ParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(), delegate.parseError == nil else {
            let reason = delegate.parseError?.localizedDescription ?? parser.parserError?.localizedDescription ?? "XML parse error"
            throw UpdateFeedError.invalidFeed(reason)
        }
        guard delegate.sawRSSOrChannel else {
            throw UpdateFeedError.invalidFeed("Missing RSS channel element")
        }
        return delegate.targets
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        var targets: [UpdateTarget] = []
        var parseError: Error?
        var sawRSSOrChannel = false

        private var inItem = false
        private var deltaDepth = 0
        private var currentElement = ""
        private var currentText = ""

        // 当前 <item> 收集到的字段
        private var title: String?
        private var version: String?
        private var shortVersion: String?
        private var minimumSystemVersion: String?
        private var maximumSystemVersion: String?
        private var minimumUpdateVersion: String?
        private var hardwareRequirements: Set<String> = []
        private var channel: String?
        private var releaseNotesURL: URL?
        private var isCritical = false
        private var isInformationOnly = false

        // 当前 <enclosure> 字段
        private var enclosureURL: URL?
        private var enclosureLength: UInt64 = 0
        private var enclosureSignature: String?
        private var enclosureOS: String?
        private var enclosureVersion: String?
        private var enclosureShortVersion: String?

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let lower = elementName.lowercased()
            if lower == "rss" || lower == "channel" {
                sawRSSOrChannel = true
            }
            if lower == "item" {
                inItem = true
                resetItem()
                return
            }
            guard inItem else { return }

            if lower == "sparkle:deltas" || lower == "deltas" {
                deltaDepth += 1
                return
            }
            guard deltaDepth == 0 else { return }

            currentElement = lower
            currentText = ""

            switch lower {
            case "sparkle:criticalupdate", "criticalupdate":
                isCritical = true
            case "sparkle:informationalupdate", "informationalupdate":
                isInformationOnly = true
            case "enclosure":
                if let urlStr = attributeDict["url"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                    let url = URL(string: urlStr)
                {
                    enclosureURL = url
                }
                if let lenStr = attributeDict["length"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                    let len = UInt64(lenStr)
                {
                    enclosureLength = len
                }
                enclosureSignature = attributeDict["sparkle:edSignature"] ?? attributeDict["edSignature"]
                enclosureOS = attributeDict["sparkle:os"] ?? attributeDict["os"]
                enclosureVersion = attributeDict["sparkle:version"] ?? attributeDict["version"]
                enclosureShortVersion = attributeDict["sparkle:shortVersionString"] ?? attributeDict["shortVersionString"]
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard inItem, deltaDepth == 0 else { return }
            currentText.append(string)
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let lower = elementName.lowercased()
            if lower == "item" {
                finalizeItem()
                inItem = false
                return
            }
            guard inItem else { return }

            if lower == "sparkle:deltas" || lower == "deltas" {
                deltaDepth = max(0, deltaDepth - 1)
                return
            }
            guard deltaDepth == 0 else { return }

            let value = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                switch lower {
                case "title":
                    title = value
                case "sparkle:version", "version":
                    version = value
                case "sparkle:shortversionstring", "shortversionstring":
                    shortVersion = value
                case "sparkle:minimumsystemversion", "minimumsystemversion":
                    minimumSystemVersion = value
                case "sparkle:maximumsystemversion", "maximumsystemversion":
                    maximumSystemVersion = value
                case "sparkle:minimumupdateversion", "minimumupdateversion":
                    minimumUpdateVersion = value
                case "sparkle:hardwarerequirements", "hardwarerequirements":
                    let parsed =
                        value
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                        .filter { !$0.isEmpty }
                    hardwareRequirements.formUnion(parsed)
                case "sparkle:channel", "channel":
                    channel = value
                case "sparkle:releasenoteslink", "releasenoteslink":
                    releaseNotesURL = URL(string: value)
                default:
                    break
                }
            }
            currentElement = ""
            currentText = ""
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            self.parseError = parseError
        }

        private func resetItem() {
            deltaDepth = 0
            currentElement = ""
            currentText = ""
            title = nil
            version = nil
            shortVersion = nil
            minimumSystemVersion = nil
            maximumSystemVersion = nil
            minimumUpdateVersion = nil
            hardwareRequirements = []
            channel = nil
            releaseNotesURL = nil
            isCritical = false
            isInformationOnly = false
            enclosureURL = nil
            enclosureLength = 0
            enclosureSignature = nil
            enclosureOS = nil
            enclosureVersion = nil
            enclosureShortVersion = nil
        }

        private func finalizeItem() {
            guard !isInformationOnly,
                let url = enclosureURL,
                let resolvedVersion = (version ?? enclosureVersion)?.trimmingCharacters(in: .whitespacesAndNewlines),
                !resolvedVersion.isEmpty,
                let signature = enclosureSignature?.trimmingCharacters(in: .whitespacesAndNewlines),
                !signature.isEmpty
            else { return }

            let resolvedShort = (shortVersion ?? enclosureShortVersion ?? resolvedVersion)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            targets.append(
                UpdateTarget(
                    version: resolvedVersion,
                    shortVersion: resolvedShort.isEmpty ? resolvedVersion : resolvedShort,
                    title: title,
                    downloadURL: url,
                    contentLength: enclosureLength,
                    edSignature: signature,
                    minimumSystemVersion: minimumSystemVersion,
                    maximumSystemVersion: maximumSystemVersion,
                    minimumUpdateVersion: minimumUpdateVersion,
                    hardwareRequirements: hardwareRequirements,
                    channel: channel,
                    os: enclosureOS,
                    releaseNotesURL: releaseNotesURL,
                    isCritical: isCritical
                )
            )
        }
    }
}

// MARK: - 兼容性筛选与安装前复查决策

/// 负责从 appcast 列表中选择「最新兼容完整目标」，以及在用户确认安装前做新鲜度复查决策。
public enum UpdateSelection {
    /// 校验下载/Feed URL 安全性：生产环境严格仅允许 https；测试模式额外允许 127.0.0.1 / localhost。
    public static func isAllowedURL(_ url: URL, allowInsecureLoopback: Bool) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if scheme == "https" {
            return true
        }
        if allowInsecureLoopback, scheme == "http", host == "127.0.0.1" || host == "localhost" {
            return true
        }
        return false
    }

    /// 判断候选目标是否与当前宿主系统、架构、频道及安全要求兼容。
    public static func isCompatible(_ target: UpdateTarget, host: UpdateHostEnvironment) -> Bool {
        guard isAllowedURL(target.downloadURL, allowInsecureLoopback: host.allowInsecureLoopbackURLs) else {
            return false
        }
        guard Data(base64Encoded: target.edSignature) != nil else {
            return false
        }
        if let os = target.os?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !os.isEmpty, os != "macos"
        {
            return false
        }
        if let channel = target.channel?.trimmingCharacters(in: .whitespacesAndNewlines),
            !channel.isEmpty, !host.allowedChannels.contains(channel)
        {
            return false
        }
        if let minOS = target.minimumSystemVersion, !minOS.isEmpty,
            !UpdateVersion.isAtLeast(host.osVersion, minimum: minOS)
        {
            return false
        }
        if let maxOS = target.maximumSystemVersion, !maxOS.isEmpty,
            !UpdateVersion.isAtMost(host.osVersion, maximum: maxOS)
        {
            return false
        }
        if let minUpdate = target.minimumUpdateVersion, !minUpdate.isEmpty,
            !UpdateVersion.isAtLeast(host.currentVersion, minimum: minUpdate)
        {
            return false
        }
        if target.hardwareRequirements.contains("arm64"), !host.supportsARM64 {
            return false
        }
        return true
    }

    /// 选出比当前版本更新的「最高版本兼容完整目标」，实现 v1 → v4 直达。
    public static func selectLatestCompatibleTarget(
        from items: [UpdateTarget],
        host: UpdateHostEnvironment
    ) -> UpdateTarget? {
        items
            .filter { isCompatible($0, host: host) && UpdateVersion.isNewer($0.version, than: host.currentVersion) }
            .max { lhs, rhs in
                let cmp = UpdateVersion.compare(lhs.version, rhs.version)
                if cmp != .orderedSame {
                    return cmp == .orderedAscending
                }
                return UpdateVersion.compare(lhs.shortVersion, rhs.shortVersion) == .orderedAscending
            }
    }
}

/// 安装前联网复查后的决策结果。
public enum PreInstallRecheckDecision: Equatable, Sendable {
    /// 缓存仍是最新兼容完整目标，可直接校验本地归档后进入安装与重启。
    case proceedWithCache(UpdateTarget)
    /// 缓存已过期（线上出现更新兼容目标，或同版本签名/归档已更换）：放弃旧缓存并在后台准备新版后重新提示。
    case prepareNewer(UpdateTarget)
    /// 线上已无更新版本（例如已通过其他方式升级或线上撤回）：清理过期缓存并告知已是最新。
    case alreadyUpToDateClearCache
    /// 离线或网络不可达：保留本地有效缓存，提示用户稍后重试，不盲目安装也不清空缓存。
    case offlineKeepCache
    /// 非离线类的复查失败（如服务器 5xx、XML 异常）：保留本地缓存并提示稍后重试。
    case transientErrorKeepCache(UpdateFeedError)
}

public enum PreInstallRecheck {
    public static func evaluate(
        cached: UpdateTarget,
        host: UpdateHostEnvironment,
        liveFeedResult: Result<[UpdateTarget], UpdateFeedError>
    ) -> PreInstallRecheckDecision {
        switch liveFeedResult {
        case .failure(let error):
            if error.isOfflineOrNetworkUnavailable {
                return .offlineKeepCache
            }
            return .transientErrorKeepCache(error)

        case .success(let items):
            guard let latest = UpdateSelection.selectLatestCompatibleTarget(from: items, host: host) else {
                return .alreadyUpToDateClearCache
            }
            if latest.matchesArtifact(of: cached) {
                return .proceedWithCache(cached)
            }
            return .prepareNewer(latest)
        }
    }
}

// MARK: - Ed25519 签名与归档完整性校验

public enum UpdateVerificationError: Error, Equatable, Sendable {
    case invalidPublicKey
    case invalidSignatureEncoding
    case fileMissing
    case sizeMismatch(expected: UInt64, actual: UInt64)
    case signatureMismatch
    case digestMismatch
}

/// 使用内置 `SUPublicEDKey` 与 Sparkle `sparkle:edSignature` 做 Ed25519 签名验证与大小核对。
public enum UpdateSignatureVerifier {
    public static func verify(
        fileURL: URL,
        expectedLength: UInt64,
        signatureBase64: String,
        publicKeyBase64: String,
        expectedSHA256: String? = nil
    ) throws -> String {
        guard let publicKeyData = Data(base64Encoded: publicKeyBase64),
            let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)
        else {
            throw UpdateVerificationError.invalidPublicKey
        }
        guard let signatureData = Data(base64Encoded: signatureBase64) else {
            throw UpdateVerificationError.invalidSignatureEncoding
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw UpdateVerificationError.fileMissing
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        } catch {
            throw UpdateVerificationError.fileMissing
        }
        let actualLength = UInt64(data.count)
        if expectedLength > 0, actualLength != expectedLength {
            throw UpdateVerificationError.sizeMismatch(expected: expectedLength, actual: actualLength)
        }
        guard publicKey.isValidSignature(signatureData, for: data) else {
            throw UpdateVerificationError.signatureMismatch
        }
        let digest = sha256Hex(of: data)
        if let expectedSHA256, !expectedSHA256.isEmpty, digest != expectedSHA256 {
            throw UpdateVerificationError.digestMismatch
        }
        return digest
    }

    public static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
