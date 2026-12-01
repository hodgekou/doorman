import CryptoKit
import DoormanCore
import Foundation
import Testing

@Suite("软件更新核心逻辑")
struct UpdateLogicTests {
    private static let validSignature = Data(repeating: 0xAB, count: 64).base64EncodedString()

    // MARK: - 版本比较

    @Test("版本比较支持纯数字、点分版本号与预发布后缀")
    func versionComparisonRules() {
        #expect(UpdateVersion.compare("1", "4") == .orderedAscending)
        #expect(UpdateVersion.compare("2", "10") == .orderedAscending)
        #expect(UpdateVersion.compare("0.3.2", "0.4.0") == .orderedAscending)
        #expect(UpdateVersion.compare("13.0", "13.0.0") == .orderedSame)
        #expect(UpdateVersion.compare("1.0.0-beta.1", "1.0.0") == .orderedAscending)
        #expect(UpdateVersion.compare("1.0.0-alpha", "1.0.0-beta") == .orderedAscending)
        #expect(UpdateVersion.isNewer("4", than: "1"))
        #expect(!UpdateVersion.isNewer("1", than: "1"))
        #expect(UpdateVersion.isAtLeast("14.5", minimum: "13.0"))
        #expect(!UpdateVersion.isAtLeast("12.7", minimum: "13.0"))
        #expect(UpdateVersion.isAtMost("14.5", maximum: "15.0"))
    }

    // MARK: - Appcast 解析与 v1 -> v4 直达

    @Test("解析多版本 Appcast，忽略增量补丁与仅提示项，从 v1 直达最新兼容完整目标 v4")
    func v1DirectlySelectsLatestCompatibleFullTargetV4() throws {
        let xml = """
            <?xml version="1.0" encoding="utf-8"?>
            <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
              <channel>
                <title>Doorman</title>
                <item>
                  <title>Doorman 0.2.0</title>
                  <sparkle:version>2</sparkle:version>
                  <sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>
                  <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
                  <enclosure url="https://example.com/Doorman-0.2.0.dmg" length="1000" sparkle:edSignature="\(Self.validSignature)" type="application/octet-stream"/>
                </item>
                <item>
                  <title>Doorman 0.3.0</title>
                  <sparkle:version>3</sparkle:version>
                  <sparkle:shortVersionString>0.3.0</sparkle:shortVersionString>
                  <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
                  <enclosure url="https://example.com/Doorman-0.3.0.dmg" length="1200" sparkle:edSignature="\(Self.validSignature)" type="application/octet-stream"/>
                </item>
                <item>
                  <title>Doorman 0.4.0</title>
                  <sparkle:version>4</sparkle:version>
                  <sparkle:shortVersionString>0.4.0</sparkle:shortVersionString>
                  <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
                  <enclosure url="https://example.com/Doorman-0.4.0.dmg" length="1400" sparkle:edSignature="\(Self.validSignature)" type="application/octet-stream"/>
                  <sparkle:deltas>
                    <enclosure url="https://example.com/Doorman-3-to-4.delta" sparkle:version="4" sparkle:deltaFrom="3" length="200" sparkle:edSignature="\(Self.validSignature)" type="application/octet-stream"/>
                  </sparkle:deltas>
                </item>
                <item>
                  <title>Doorman 0.5.0 (Future macOS)</title>
                  <sparkle:version>5</sparkle:version>
                  <sparkle:shortVersionString>0.5.0</sparkle:shortVersionString>
                  <sparkle:minimumSystemVersion>99.0</sparkle:minimumSystemVersion>
                  <enclosure url="https://example.com/Doorman-0.5.0.dmg" length="1500" sparkle:edSignature="\(Self.validSignature)" type="application/octet-stream"/>
                </item>
                <item>
                  <title>Doorman 0.6.0 Beta</title>
                  <sparkle:version>6</sparkle:version>
                  <sparkle:shortVersionString>0.6.0-beta.1</sparkle:shortVersionString>
                  <sparkle:channel>beta</sparkle:channel>
                  <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
                  <enclosure url="https://example.com/Doorman-0.6.0-beta.dmg" length="1600" sparkle:edSignature="\(Self.validSignature)" type="application/octet-stream"/>
                </item>
                <item>
                  <title>Doorman 0.7.0 Windows</title>
                  <sparkle:version>7</sparkle:version>
                  <sparkle:shortVersionString>0.7.0</sparkle:shortVersionString>
                  <enclosure url="https://example.com/Doorman-0.7.0.exe" length="1700" sparkle:os="windows" sparkle:edSignature="\(Self.validSignature)" type="application/octet-stream"/>
                </item>
                <item>
                  <title>Doorman 0.8.0 Insecure HTTP</title>
                  <sparkle:version>8</sparkle:version>
                  <sparkle:shortVersionString>0.8.0</sparkle:shortVersionString>
                  <enclosure url="http://example.com/Doorman-0.8.0.dmg" length="1800" sparkle:edSignature="\(Self.validSignature)" type="application/octet-stream"/>
                </item>
                <item>
                  <title>Doorman 0.9.0 Info Only</title>
                  <sparkle:version>9</sparkle:version>
                  <sparkle:shortVersionString>0.9.0</sparkle:shortVersionString>
                  <sparkle:informationalUpdate/>
                  <enclosure url="https://example.com/Doorman-0.9.0.dmg" length="1900" sparkle:edSignature="\(Self.validSignature)" type="application/octet-stream"/>
                </item>
              </channel>
            </rss>
            """

        let items = try AppcastParser.parse(data: Data(xml.utf8))
        let host = UpdateHostEnvironment(
            currentVersion: "1",
            currentShortVersion: "0.1.0",
            osVersion: "14.5.0",
            supportsARM64: true
        )

        let selected = UpdateSelection.selectLatestCompatibleTarget(from: items, host: host)
        #expect(selected?.version == "4")
        #expect(selected?.shortVersion == "0.4.0")
        #expect(selected?.downloadURL.absoluteString == "https://example.com/Doorman-0.4.0.dmg")
        #expect(selected?.contentLength == 1400)
    }

    @Test("Intel 宿主机自动过滤要求 arm64 的更新项")
    func filtersArm64OnlyOnIntelHost() {
        let armOnly = UpdateTarget(
            version: "5",
            shortVersion: "0.5.0",
            downloadURL: URL(string: "https://example.com/v5.dmg")!,
            contentLength: 500,
            edSignature: Self.validSignature,
            minimumSystemVersion: "13.0",
            hardwareRequirements: ["arm64"]
        )
        let universal = UpdateTarget(
            version: "4",
            shortVersion: "0.4.0",
            downloadURL: URL(string: "https://example.com/v4.dmg")!,
            contentLength: 400,
            edSignature: Self.validSignature,
            minimumSystemVersion: "13.0"
        )

        let intelHost = UpdateHostEnvironment(currentVersion: "1", currentShortVersion: "0.1.0", osVersion: "14.0", supportsARM64: false)
        #expect(UpdateSelection.selectLatestCompatibleTarget(from: [armOnly, universal], host: intelHost)?.version == "4")

        let appleSiliconHost = UpdateHostEnvironment(currentVersion: "1", currentShortVersion: "0.1.0", osVersion: "14.0", supportsARM64: true)
        #expect(UpdateSelection.selectLatestCompatibleTarget(from: [armOnly, universal], host: appleSiliconHost)?.version == "5")
    }

    // MARK: - 安装前复查决策矩阵

    @Test("安装前复查：仍是最新、缓存过期（新版本或重签名）、离线保留、已最新")
    func preInstallRecheckMatrix() {
        let host = UpdateHostEnvironment(currentVersion: "1", currentShortVersion: "0.1.0", osVersion: "14.5")
        let v2 = UpdateTarget(
            version: "2",
            shortVersion: "0.2.0",
            downloadURL: URL(string: "https://example.com/v2.dmg")!,
            contentLength: 200,
            edSignature: Self.validSignature
        )
        let v2Resigned = UpdateTarget(
            version: "2",
            shortVersion: "0.2.0",
            downloadURL: URL(string: "https://example.com/v2.dmg")!,
            contentLength: 200,
            edSignature: Data(repeating: 0xCD, count: 64).base64EncodedString()
        )
        let v4 = UpdateTarget(
            version: "4",
            shortVersion: "0.4.0",
            downloadURL: URL(string: "https://example.com/v4.dmg")!,
            contentLength: 400,
            edSignature: Self.validSignature
        )

        #expect(
            PreInstallRecheck.evaluate(cached: v2, host: host, liveFeedResult: .success([v2]))
                == .proceedWithCache(v2)
        )
        #expect(
            PreInstallRecheck.evaluate(cached: v2, host: host, liveFeedResult: .success([v2, v4]))
                == .prepareNewer(v4)
        )
        #expect(
            PreInstallRecheck.evaluate(cached: v2, host: host, liveFeedResult: .success([v2Resigned]))
                == .prepareNewer(v2Resigned)
        )
        #expect(
            PreInstallRecheck.evaluate(cached: v2, host: host, liveFeedResult: .success([]))
                == .alreadyUpToDateClearCache
        )
        #expect(
            PreInstallRecheck.evaluate(cached: v2, host: host, liveFeedResult: .failure(.offline("offline")))
                == .offlineKeepCache
        )
        #expect(
            PreInstallRecheck.evaluate(cached: v2, host: host, liveFeedResult: .failure(.httpStatus(503)))
                == .transientErrorKeepCache(.httpStatus(503))
        )
    }

    // MARK: - Ed25519 签名与完整性校验

    @Test("Ed25519 签名验证：正常通过、篡改拒绝、长度不符拒绝、公钥不匹配拒绝")
    func ed25519SignatureVerification() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("doorman-sig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = Curve25519.Signing.PrivateKey()
        let pubB64 = key.publicKey.rawRepresentation.base64EncodedString()
        let otherPubB64 = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()

        let payload = Data("Doorman DMG payload v4".utf8)
        let signature = try key.signature(for: payload).base64EncodedString()
        let fileURL = dir.appendingPathComponent("Doorman.dmg")
        try payload.write(to: fileURL)

        let digest = try UpdateSignatureVerifier.verify(
            fileURL: fileURL,
            expectedLength: UInt64(payload.count),
            signatureBase64: signature,
            publicKeyBase64: pubB64
        )
        #expect(digest == UpdateSignatureVerifier.sha256Hex(of: payload))

        // 长度不符
        #expect(throws: UpdateVerificationError.sizeMismatch(expected: 999, actual: UInt64(payload.count))) {
            _ = try UpdateSignatureVerifier.verify(
                fileURL: fileURL,
                expectedLength: 999,
                signatureBase64: signature,
                publicKeyBase64: pubB64
            )
        }

        // 公钥不匹配
        #expect(throws: UpdateVerificationError.signatureMismatch) {
            _ = try UpdateSignatureVerifier.verify(
                fileURL: fileURL,
                expectedLength: UInt64(payload.count),
                signatureBase64: signature,
                publicKeyBase64: otherPubB64
            )
        }

        // 文件篡改
        var tampered = payload
        tampered[0] ^= 0xFF
        try tampered.write(to: fileURL)
        #expect(throws: UpdateVerificationError.signatureMismatch) {
            _ = try UpdateSignatureVerifier.verify(
                fileURL: fileURL,
                expectedLength: UInt64(tampered.count),
                signatureBase64: signature,
                publicKeyBase64: pubB64
            )
        }
    }
}
