import CryptoKit
import Foundation

// 用法：swift scripts/verify-update.swift <镜像路径> <Base64 公钥> <Base64 签名>
// 确认 Sparkle 签名与 App 内置的 Ed25519 公钥匹配；不匹配时以非零状态退出。
let arguments = CommandLine.arguments
guard arguments.count == 4 else {
    FileHandle.standardError.write(Data("usage: verify-update.swift <archive> <public-key> <signature>\n".utf8))
    exit(2)
}
let archive = try Data(contentsOf: URL(fileURLWithPath: arguments[1]), options: .mappedIfSafe)
guard let publicKey = Data(base64Encoded: arguments[2]),
    let signature = Data(base64Encoded: arguments[3]),
    try Curve25519.Signing.PublicKey(rawRepresentation: publicKey).isValidSignature(signature, for: archive)
else {
    fatalError("The update signature does not match the public key embedded in Doorman")
}
