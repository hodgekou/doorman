import Foundation

// 使用标准 XMLDocument 合并本版与历史 appcast.xml：
// - 原样保留历史 <item> 节点（不丢失任何未知或未来 Sparkle 兼容性标签/属性）；
// - 仅按已发布资产白名单（PUBLISHED_ASSET_URLS_FILE）与显式撤回列表（WITHDRAWN_VERSIONS）过滤并去重；
// - 最终兼容目标选择交由客户端执行。

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("merge-appcast: \(message)\n".utf8))
    exit(2)
}

func normalizeVersion(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
        return String(trimmed.dropFirst())
    }
    return trimmed
}

func firstChildText(_ element: XMLElement, localName: String) -> String? {
    for child in element.elements(forName: "sparkle:\(localName)") + element.elements(forName: localName) {
        let text = child.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !text.isEmpty { return text }
    }
    return nil
}

func attributeValue(_ element: XMLElement, names: [String]) -> String? {
    for name in names {
        if let value = element.attribute(forName: name)?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty
        {
            return value
        }
    }
    return nil
}

func firstDirectEnclosure(in item: XMLElement) -> XMLElement? {
    item.elements(forName: "enclosure").first
}

func makeElement(_ name: String, text: String) -> XMLElement {
    let el = XMLElement(name: name, stringValue: text)
    return el
}

// MARK: - 参数解析

var options: [String: String] = [:]
let args = Array(CommandLine.arguments.dropFirst())
var idx = 0
while idx < args.count {
    let flag = args[idx]
    guard flag.hasPrefix("--"), idx + 1 < args.count else {
        fail("无效参数：\(flag)")
    }
    options[flag] = args[idx + 1]
    idx += 2
}

guard let version = options["--version"], !version.isEmpty,
    let shortVersion = options["--short-version"], !shortVersion.isEmpty,
    let minOS = options["--min-os"], !minOS.isEmpty,
    let url = options["--url"], !url.isEmpty,
    let lengthStr = options["--length"], let length = UInt64(lengthStr), length > 0,
    let edSignature = options["--ed-signature"], !edSignature.isEmpty,
    let outputPath = options["--output"], !outputPath.isEmpty
else {
    fail("缺少必要参数（需要 --version --short-version --min-os --url --length --ed-signature --output）")
}

var publishedURLs: Set<String>?
if let publishedFile = options["--published-urls-file"], !publishedFile.isEmpty {
    guard let content = try? String(contentsOfFile: publishedFile, encoding: .utf8) else {
        fail("无法读取已发布资源清单：\(publishedFile)")
    }
    publishedURLs = Set(
        content
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    )
}

var withdrawnTokens = Set<String>()
if let withdrawnRaw = options["--withdrawn-versions"], !withdrawnRaw.isEmpty {
    withdrawnTokens = Set(
        withdrawnRaw
            .split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == "\r" || $0 == " " || $0 == "\t" })
            .map { normalizeVersion(String($0)) }
            .filter { !$0.isEmpty }
    )
}

// MARK: - 构建本版文档与 <item>

let rss = XMLElement(name: "rss")
rss.addAttribute(XMLNode.attribute(withName: "version", stringValue: "2.0") as! XMLNode)
rss.addNamespace(XMLNode.namespace(withName: "sparkle", stringValue: "http://www.andymatuschak.org/xml-namespaces/sparkle") as! XMLNode)

let channel = XMLElement(name: "channel")
channel.addChild(makeElement("title", text: "Doorman"))
rss.addChild(channel)

let currentItem = XMLElement(name: "item")
currentItem.addChild(makeElement("title", text: options["--title"] ?? "Doorman \(shortVersion)"))
currentItem.addChild(makeElement("sparkle:version", text: version))
currentItem.addChild(makeElement("sparkle:shortVersionString", text: shortVersion))
currentItem.addChild(makeElement("sparkle:minimumSystemVersion", text: minOS))
if let maxOS = options["--max-os"], !maxOS.isEmpty {
    currentItem.addChild(makeElement("sparkle:maximumSystemVersion", text: maxOS))
}
if let minUpdate = options["--min-update-version"], !minUpdate.isEmpty {
    currentItem.addChild(makeElement("sparkle:minimumUpdateVersion", text: minUpdate))
}
if let hardware = options["--hardware"], !hardware.isEmpty {
    currentItem.addChild(makeElement("sparkle:hardwareRequirements", text: hardware))
}
let enclosure = XMLElement(name: "enclosure")
enclosure.addAttribute(XMLNode.attribute(withName: "url", stringValue: url) as! XMLNode)
enclosure.addAttribute(XMLNode.attribute(withName: "length", stringValue: String(length)) as! XMLNode)
enclosure.addAttribute(XMLNode.attribute(withName: "sparkle:edSignature", stringValue: edSignature) as! XMLNode)
enclosure.addAttribute(XMLNode.attribute(withName: "type", stringValue: "application/octet-stream") as! XMLNode)
currentItem.addChild(enclosure)
channel.addChild(currentItem)

// MARK: - 原样导入已发布且未撤回的历史 <item> 并去重

var seenVersions: Set<String> = [version]
var seenShortVersions: Set<String> = [normalizeVersion(shortVersion)]
var seenURLs: Set<String> = [url]

if let previousPath = options["--previous-appcast"], !previousPath.isEmpty,
    FileManager.default.fileExists(atPath: previousPath)
{
    let previousDoc: XMLDocument
    do {
        previousDoc = try XMLDocument(contentsOf: URL(fileURLWithPath: previousPath), options: [])
    } catch {
        fail("解析历史 appcast 失败（\(previousPath)）：\(error.localizedDescription)")
    }

    let previousItems = (try? previousDoc.nodes(forXPath: "/rss/channel/item")) as? [XMLElement] ?? []
    for item in previousItems {
        guard let enc = firstDirectEnclosure(in: item),
            let itemURL = attributeValue(enc, names: ["url"]),
            let itemVersion = firstChildText(item, localName: "version")
                ?? attributeValue(enc, names: ["sparkle:version", "version"])
        else { continue }

        let itemShort =
            firstChildText(item, localName: "shortVersionString")
            ?? attributeValue(enc, names: ["sparkle:shortVersionString", "shortVersionString"])
            ?? itemVersion
        let normalizedShort = normalizeVersion(itemShort)

        // 跳过显式撤回版本
        if withdrawnTokens.contains(normalizeVersion(itemVersion)) || withdrawnTokens.contains(normalizedShort) {
            continue
        }
        // 仅保留仍在架已发布资产，绝不重新发布已撤回/已删除包
        if let publishedURLs, !publishedURLs.contains(itemURL) {
            continue
        }
        // 按版本号、短版本号与资源 URL 去重（本版优先）
        guard !seenVersions.contains(itemVersion),
            !seenShortVersions.contains(normalizedShort),
            !seenURLs.contains(itemURL)
        else { continue }

        seenVersions.insert(itemVersion)
        seenShortVersions.insert(normalizedShort)
        seenURLs.insert(itemURL)

        item.detach()
        channel.addChild(item)
    }
}

let outputDoc = XMLDocument(rootElement: rss)
outputDoc.version = "1.0"
outputDoc.characterEncoding = "utf-8"

do {
    let data = outputDoc.xmlData(options: [.nodePrettyPrint])
    try data.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
} catch {
    fail("写入输出 appcast 失败：\(error.localizedDescription)")
}
