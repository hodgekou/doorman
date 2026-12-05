import AppKit
import Charts
import SwiftUI
import DoormanCore

// 说明：macOS 27 SDK 中 @State / @Binding 等是宏，Command Line Tools 不带 SwiftUI 宏插件。
// 本项目的界面局部状态一律用 ObservableObject + @StateObject，传值用 Binding 参数而非 @Binding。

// MARK: - 语义色

/// 全局统一的状态语义：绿 = 正常，橙 = 需要留意，红 = 即将发生 / 异常，蓝 = 信息，灰 = 中性。
enum Tone {
    case good, warn, bad, info, neutral

    var color: Color {
        switch self {
        case .good: return .green
        case .warn: return .orange
        case .bad: return .red
        case .info: return .blue
        case .neutral: return .secondary
        }
    }
}

// MARK: - 状态胶囊

struct StatusPill: View {
    let text: String
    let tone: Tone

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(tone.color).frame(width: 7, height: 7)
            Text(text).font(AppFont.caption.weight(.semibold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tone.color.opacity(0.14), in: Capsule())
        .foregroundStyle(tone.color)
    }
}

struct Badge: View {
    let text: String
    var tone: Tone = .info

    var body: some View {
        Text(text)
            .font(AppFont.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(tone.color.opacity(0.15), in: Capsule())
            .foregroundStyle(tone.color)
    }
}

// MARK: - 卡片

extension View {
    /// 浅色底的分组卡片，用于概览和弹出窗口。
    func card(padding: CGFloat = 14) -> some View {
        self
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07))
            )
    }
}

// MARK: - 信号格与设备图标

struct SignalBars: View {
    let rssi: Int?

    var body: some View {
        Image(systemName: "cellularbars", variableValue: level)
            .foregroundStyle(rssi == nil ? Color.secondary : Color.primary)
            .help(rssi.map { "\($0) dBm" } ?? L("无信号"))
    }

    private var level: Double {
        guard let rssi else { return 0 }
        switch rssi {
        case (-55)...: return 1
        case (-65)...: return 0.75
        case (-75)...: return 0.5
        case (-85)...: return 0.25
        default: return 0.05
        }
    }
}

enum DeviceGlyph {
    static func symbol(for name: String) -> String {
        let n = name.lowercased()
        if n.contains("watch") { return "applewatch" }
        if n.contains("iphone") { return "iphone" }
        if n.contains("ipad") { return "ipad" }
        if n.contains("airpods") { return "airpodspro" }
        if n.contains("macbook") || n.contains("imac") || n.contains("mac mini") { return "laptopcomputer" }
        if n.contains("keyboard") || n.contains("键盘") || n.contains("keys") { return "keyboard" }
        if n.contains("mouse") || n.contains("鼠标") || n.contains("mx master") || n.contains("trackpad") { return "computermouse" }
        return "dot.radiowaves.left.and.right"
    }

    /// 随身佩戴、适合做主设备的类型
    static func isWearable(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.contains("watch") || n.contains("iphone")
    }
}

// MARK: - 迷你信号曲线

struct Sparkline: View {
    let points: [SignalPoint]
    let leaveRSSI: Int
    var seconds: TimeInterval = 60

    var body: some View {
        let now = points.last?.date ?? Date()
        let start = now.addingTimeInterval(-seconds)
        let visible = points.filter { $0.estimate != nil && $0.date >= start }
        Chart {
            RuleMark(y: .value(L("离开阈值"), leaveRSSI))
                .foregroundStyle(Color.red.opacity(0.45))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            ForEach(visible) { point in
                LineMark(
                    x: .value(L("时间"), point.date),
                    y: .value(L("信号"), point.estimate ?? 0),
                    series: .value(L("段"), point.segment)
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(Color.accentColor)
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
            }
        }
        .chartYScale(domain: -100 ... -30)
        .chartXScale(domain: start...now)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .clipped()
    }
}

// MARK: - 问题横幅

struct IssueBanner: View {
    let message: String
    let actionTitle: String
    var tone: Tone = .warn
    let action: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(tone.color)
            Text(message)
                .font(AppFont.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(actionTitle, action: action)
                .compactButton()
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(tone.color.opacity(0.12))
        )
    }
}

// MARK: - 权限行

struct PermissionRow: View {
    let symbol: String
    let title: String
    let detail: String
    let status: PermissionStatus
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(AppFont.title3)
                .foregroundStyle(.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(AppFont.body.weight(.medium))
                Text(detail).font(AppFont.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            switch status {
            case .granted:
                Label(L("已允许"), systemImage: "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.green)
                    .font(AppFont.callout.weight(.medium))
            case .notNeeded:
                Text(L("不需要")).foregroundStyle(.secondary).font(AppFont.callout)
            case .notDetermined:
                Button(L("允许…"), action: action).buttonStyle(.borderedProminent).compactButton()
            case .denied:
                // 「打开系统设置」本身就说明还没授权，不再额外标「已拒绝」。
                Button(L("打开系统设置"), action: action).compactButton()
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 悬停高亮的菜单行

@MainActor
final class HoverState: ObservableObject {
    @Published var hovering = false
}

struct MenuRow: View {
    let title: String
    let symbol: String
    var symbolColor: Color?
    var shortcut: String?
    let action: () -> Void
    @StateObject private var hover = HoverState()

    init(_ title: String, symbol: String, symbolColor: Color? = nil, shortcut: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.symbolColor = symbolColor
        self.shortcut = shortcut
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            MenuRowLabel(title: title, symbol: symbol, symbolColor: symbolColor, hovering: hover.hovering) {
                if let shortcut {
                    Text(shortcut).foregroundStyle(.tertiary).font(AppFont.callout)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { hover.hovering = $0 }
    }
}

/// 菜单行的外观，MenuRow 和 SubmenuRow 共用。
struct MenuRowLabel<Trailing: View>: View {
    let title: String
    let symbol: String
    var symbolColor: Color?
    let hovering: Bool
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .frame(width: 18)
                .foregroundStyle(symbolColor ?? Color.secondary)
            Text(title)
            Spacer()
            trailing
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(hovering ? Color.primary.opacity(0.08) : Color.clear)
        )
        .contentShape(Rectangle())
    }
}

/// 带子菜单的菜单行：外观与 MenuRow 一致，点击后弹出系统菜单。
struct SubmenuRow<Items: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let items: Items
    @StateObject private var hover = HoverState()

    var body: some View {
        Menu {
            items
        } label: {
            MenuRowLabel(title: title, symbol: symbol, hovering: hover.hovering) {
                Image(systemName: "chevron.right").foregroundStyle(.tertiary).font(AppFont.callout)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { hover.hovering = $0 }
    }
}

// MARK: - GitHub Star

/// Star 按钮统一琥珀金色（浅色 #d97706 / 深色 #fbbf24）。
enum StarTheme {
    static let amber = Color(
        nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.darkAqua, .aqua])
            if match == .darkAqua {
                return NSColor(srgbRed: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: 1.0)
            }
            return NSColor(srgbRed: 217.0 / 255.0, green: 119.0 / 255.0, blue: 6.0 / 255.0, alpha: 1.0)
        }
    )
}

/// 设置 → 关于页的「支持 Doorman」行：左侧标题与副文案，右侧等高的主 Star 按钮与浏览器外链按钮。
struct SupportStarRow: View {
    let starred: Bool
    let isStarring: Bool
    let showSuccessNotice: Bool
    let onStar: () -> Void
    let onOpenBrowser: () -> Void
    @StateObject private var hover = HoverState()

    private var primaryTitle: String {
        if isStarring { return L("正在点 Star…") }
        return starred ? L("已点 Star") : L("点个 Star")
    }

    var body: some View {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let showFilledStar = starred || hover.hovering
        let starScale: CGFloat = (!starred && !isStarring && hover.hovering && !reduceMotion) ? 1.12 : 1.0

        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("支持 Doorman"))
                    .font(AppFont.body.weight(.medium))
                    .foregroundStyle(.primary)
                Text(L("觉得好用？在 GitHub 点个 Star，帮助更多人发现它"))
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if showSuccessNotice {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                        Text(L("感谢支持！已为 Doorman 点亮 Star"))
                    }
                    .font(AppFont.caption.weight(.medium))
                    .foregroundStyle(StarTheme.amber)
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 6) {
                Button(action: onStar) {
                    HStack(spacing: 6) {
                        if isStarring {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.75)
                                .frame(width: 14, height: 14)
                        } else {
                            ZStack {
                                Image(systemName: "star")
                                Image(systemName: "star.fill")
                                    .opacity(showFilledStar ? 1 : 0)
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(StarTheme.amber)
                            .scaleEffect(starScale)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: hover.hovering)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: starred)
                            .frame(width: 14, height: 14)
                        }
                        Text(primaryTitle)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 4)
                }
                .buttonStyle(.bordered)
                .disabled(isStarring)
                .onHover { hover.hovering = $0 }

                Button(action: onOpenBrowser) {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 16)
                }
                .buttonStyle(.bordered)
                .help(L("在浏览器中打开 GitHub 仓库"))
                .accessibilityLabel(Text(L("在浏览器中打开 GitHub 仓库")))
            }
            .compactButton()
            .fixedSize()
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 外部链接行

/// 设置页里的一行外部链接：标题 + 说明，点击后用默认浏览器打开。
/// 用 Link 而不是 Button，旁白的「链接」转子才能找到它。
struct LinkRow: View {
    let symbol: String
    let title: String
    let detail: String
    let address: String

    var body: some View {
        if let url = URL(string: address) {
            Link(destination: url) {
                HStack(spacing: 12) {
                    Image(systemName: symbol)
                        .font(AppFont.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(AppFont.body.weight(.medium)).foregroundStyle(.primary)
                        Text(detail).font(AppFont.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    Image(systemName: "arrow.up.right")
                        .font(AppFont.callout)
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(address)
        }
    }
}

// MARK: - Dock 图标

/// 菜单栏 App 平时不显示 Dock 图标；有窗口打开时显示，全部关闭后隐藏。
@MainActor
enum DockPresence {
    private static var openWindows = 0

    static func windowOpened() {
        openWindows += 1
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    static func windowClosed() {
        openWindows = max(0, openWindows - 1)
        if openWindows == 0 { NSApp.setActivationPolicy(.accessory) }
    }
}

// MARK: - 所在窗口

/// 把视图所在的 NSWindow 交给调用方。MenuBarExtra 的弹出窗口由系统创建，只能这样拿到。
struct WindowReader: NSViewRepresentable {
    let onWindow: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = ReportingView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ReportingView: NSView {
        var onWindow: (@MainActor (NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }
}

// MARK: - 弹出窗口高度贴合内容

/// MenuBarExtra(.window) 的窗口会随内容变高，但内容变矮（横幅消失、更新提示变短）时不一定跟着缩，
/// SwiftUI 会把内容居中放进偏高的窗口，上下各留一条空白。
/// 把它作为根视图的 background：它的尺寸就是内容尺寸，高度一变就把窗口高度对齐回内容，顶边（贴着菜单栏）不动。
struct WindowHeightFitter: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { FittingView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? FittingView)?.scheduleFit()
    }

    /// 窗口要贴合到 `contentHeight` 时的新 frame；已经贴合（差值不到半个点）时返回 nil。
    /// 纯计算，不碰 UI：标 nonisolated，测试可以在任意线程调用（新版编译器把 NSViewRepresentable 推断为 MainActor）。
    nonisolated static func fittedFrame(window frame: NSRect, currentContentHeight: CGFloat, contentHeight: CGFloat) -> NSRect? {
        guard contentHeight > 0, abs(currentContentHeight - contentHeight) >= 0.5 else { return nil }
        let height = frame.height - currentContentHeight + contentHeight
        return NSRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
    }

    private final class FittingView: NSView {
        private var fitScheduled = false
        private weak var observedWindow: NSWindow?

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            scheduleFit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            if let observedWindow {
                center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: observedWindow)
            }
            observedWindow = window
            if let window {
                // 弹窗收起期间内容可能已经变矮；每次重新显示时再对齐一次。
                // selector 形式的观察者在本视图释放时由系统自动移除。
                center.addObserver(
                    self,
                    selector: #selector(windowOcclusionChanged),
                    name: NSWindow.didChangeOcclusionStateNotification,
                    object: window
                )
            }
            scheduleFit()
        }

        @objc private func windowOcclusionChanged(_ note: Notification) {
            scheduleFit()
        }

        /// 推迟到本轮布局结束后再改窗口，避免在 SwiftUI 布局过程中重入。
        func scheduleFit() {
            guard !fitScheduled else { return }
            fitScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.fitScheduled = false
                self.fit()
            }
        }

        private func fit() {
            guard let window else { return }
            let current = window.contentRect(forFrameRect: window.frame).height
            guard
                let frame = WindowHeightFitter.fittedFrame(
                    window: window.frame,
                    currentContentHeight: current,
                    contentHeight: bounds.height
                )
            else { return }
            window.setFrame(frame, display: true)
        }
    }
}

// MARK: - 表单脚注

/// grouped Form 的 footer 默认右对齐，长句读起来别扭；统一左对齐。
struct FooterText: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(AppFont.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - 字号

/// 全局字号。macOS HIG 默认正文 13pt、辅助文字 10–12pt，桌面距离下偏小；
/// 这里整体放大到主流 Mac 效率类 App 的水平：正文 15pt，辅助文字不低于 12pt。
enum AppFont {
    static let largeTitle = Font.system(size: 28, weight: .semibold)
    static let title = Font.system(size: 24, weight: .semibold)
    static let title2 = Font.system(size: 20, weight: .semibold)
    static let title3 = Font.system(size: 17, weight: .regular)
    static let headline = Font.system(size: 16, weight: .semibold)
    static let body = Font.system(size: 15)
    static let callout = Font.system(size: 14)
    static let caption = Font.system(size: 13)
    static let caption2 = Font.system(size: 12)
    static let sidebar = Font.system(size: 15)
}

// MARK: - 按钮尺寸

extension View {
    /// 系统按钮的边框高度只由 controlSize 决定，字号却继承页面的 15pt 正文：
    /// small 边框里放 15pt 字会被挤扁。按钮一律用下面两档，让字号和边框成对出现。

    /// 常规按钮：15pt 正文配 large 边框。
    func standardButton() -> some View {
        controlSize(.large)
    }

    /// 行内的小按钮（横幅、权限行、更新行里的操作）：13pt 配 regular 边框，即系统默认的字号与边框搭配。
    func compactButton() -> some View {
        controlSize(.regular).font(AppFont.caption)
    }
}

// MARK: - 侧栏

/// 设置窗口侧栏的行：图标占固定宽度、与文字固定间距 8，所有标签从同一条竖线开始。
/// 系统 Label 的间距不随字号放大，15pt 字号下图标会贴着文字。
struct SidebarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon
                .frame(width: 20, alignment: .center)
            configuration.title
        }
    }
}

// MARK: - 帮助问号

@MainActor
final class HelpTipState: ObservableObject {
    @Published var showing = false
}

/// 标准的小问号：鼠标悬停时弹出说明，移开即关闭。
struct HelpTip: View {
    let text: String
    @StateObject private var state = HelpTipState()

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Image(systemName: "questionmark.circle")
            .font(AppFont.callout)
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
            .onHover { state.showing = $0 }
            .popover(isPresented: $state.showing, arrowEdge: .bottom) {
                Text(text)
                    .font(AppFont.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 300, alignment: .leading)
                    .padding(14)
            }
            .accessibilityLabel(Text(L("说明")))
            .accessibilityHint(Text(text))
    }
}

struct Term: View {
    let title: String
    let help: String

    init(_ title: String, _ help: String) {
        self.title = title
        self.help = help
    }

    /// 问号推到所在列的右侧：同一列里标签长短不一时问号也能对齐。
    /// 放进 Grid 时要给 Grid 加 `.fixedSize(horizontal: true, vertical: false)`，列宽按最长标签算，不去抢整行宽度。
    var body: some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            HelpTip(help)
        }
    }
}

/// 诊断页术语说明（计算属性：切换语言后即时生效）
enum Glossary {
    static var presence: String { L("根据蓝牙信号判断随身设备在不在你身边。\n在场：信号够强。\n离开中：信号变弱，正在倒计时。\n已离开：倒计时结束。\n失联：一段时间收不到任何信号。") }
    static var gate: String { L("设备判定离开后的一道保险：键盘、鼠标、触控板空闲满设定时间（默认 10 秒）才会出现锁屏倒计时；刚有操作就拦截，不锁屏。倒计时期间碰一下就取消这一轮。") }
    static var request: String { L("Doorman 发出锁屏命令后，等系统确认屏幕是否真的锁上。\n执行前放弃：调用锁屏前一刻发现你在操作，已取消。\n锁屏未确认：几秒内没等到系统确认。") }
    static var session: String { L("系统报告的屏幕当前状态：未锁、已锁或未知。只反映事实，不区分是你锁的还是 Doorman 锁的。") }
    static var rssi: String { L("原始：最新一次蓝牙读数。\n滤波：最近几次读数的中位数，用来过滤偶发跳变，离开判断以它为准。\n单位 dBm，越接近 0 信号越强。") }
    static var idle: String { L("距离你最后一次操作键盘、鼠标或触控板过了多久。只读取时间，不记录按键内容。") }
    static var product: String { L("综合以上信息，Doorman 此刻能否自动锁屏：自动锁屏可用、仅提醒，或监控未就绪。") }
    static var lockCalls: String { L("本次运行中，Doorman 因为你离开而真正调用系统锁屏的次数，不含手动锁屏。用来验证「用着电脑时不会被锁」。") }
    static var lockMethod: String { L("M0 是正式开发前的可行性验证。这里可以切换不同的锁屏实现，比较哪种能稳定锁屏、并被系统确认。") }
}
