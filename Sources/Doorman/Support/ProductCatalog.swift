import AppKit

/// hodgekou 的开源项目目录，名称、仓库地址和一句话介绍只在这里维护。
/// 菜单栏弹出窗口和「关于」设置页都从这里读取；README 和 docs/ 网站里的同名段落需要手工保持一致。
///
/// 所有地址都是写死的常量，只在用户点击时交给系统默认浏览器打开，App 自身不为此联网。
enum Product: String, CaseIterable, Identifiable {
    case doorman
    case keyfari
    case gitDiff
    case weread2notion

    /// 当前这个 App。
    static let current = Product.doorman

    /// 作者主页，列出全部项目。
    static let authorProfile = "https://github.com/hodgekou"

    /// 除当前 App 以外的项目，按目录顺序。
    static var siblings: [Product] { allCases.filter { $0 != current } }

    var id: String { rawValue }

    var name: String {
        switch self {
        case .doorman: return "Doorman"
        case .keyfari: return "Keyfari"
        case .gitDiff: return "GitDiff"
        case .weread2notion: return "weread2notion-AI"
        }
    }

    /// 内置白名单仓库路径（owner/repo），仅用于本项目已知仓库，不接受任意外部输入。
    var repositorySlug: String {
        switch self {
        case .doorman: return "hodgekou/doorman"
        case .keyfari: return "hodgekou/keyfari"
        case .gitDiff: return "hodgekou/gitdiff"
        case .weread2notion: return "hodgekou/weread2notion-AI"
        }
    }

    var repository: String {
        "https://github.com/\(repositorySlug)"
    }

    var tagline: String {
        switch self {
        case .doorman: return L("人一走，Mac 自动锁屏。")
        case .keyfari: return L("键盘驱动导航：敲标签即可点击任何元素。")
        case .gitDiff: return L("轻量的桌面 Git 客户端，支持 macOS 和 Windows。")
        case .weread2notion: return L("微信读书 → Notion 自动同步书架、划线与笔记。")
        }
    }
}

enum ExternalLink {
    /// 界面上显示的地址，去掉协议头。
    static func display(_ address: String) -> String {
        address.replacingOccurrences(of: "https://", with: "")
    }

    /// 用系统默认浏览器打开。
    @MainActor
    static func open(_ address: String) {
        if let url = URL(string: address) {
            NSWorkspace.shared.open(url)
        }
    }
}
