import AppKit
import SwiftUI
import DoormanCore

/// 菜单栏弹出窗口：一眼看清是否被保护，常用操作一步到位。
struct MenuPopover: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let summary = model.summary
        VStack(alignment: .leading, spacing: 12) {
            header(summary)
            deviceCard(summary)
            if let issue = summary.issue {
                IssueBanner(message: issue.message, actionTitle: issue.actionTitle) {
                    model.perform(issue.fix)
                }
            }
            actions
            if let last = model.lastLockDescription {
                Text(last)
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
            }
            if model.starSuccessNoticeVisible {
                HStack(spacing: 6) {
                    Image(systemName: "star.fill")
                        .foregroundStyle(StarTheme.amber)
                    Text(L("感谢支持！已为 Doorman 点亮 Star"))
                        .font(AppFont.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(StarTheme.amber.opacity(0.12))
                )
            }
            Divider()
            VStack(spacing: 0) {
                MenuRow(L("设置…"), symbol: "gearshape", shortcut: "⌘,") { model.openSettings(model.settingsSection ?? .overview) }
                    .keyboardShortcut(",")
                MenuRow(L("检查更新…"), symbol: "arrow.clockwise") { model.updater.checkNow() }
                MenuRow(L("关于 Doorman"), symbol: "info.circle") { model.openSettings(.about) }
                MenuRow(
                    model.isStarringSelf ? L("正在点 Star…") : L("给 Doorman 点个 Star"),
                    symbol: model.starredSelf ? "star.fill" : "star",
                    symbolColor: StarTheme.amber
                ) {
                    model.starOnGitHub()
                }
                .disabled(model.isStarringSelf)
                SubmenuRow(title: L("hodgekou 的更多作品"), symbol: "square.grid.2x2") {
                    ForEach(Product.siblings) { product in
                        Button("\(product.name) — \(product.tagline)") { ExternalLink.open(product.repository) }
                    }
                    Divider()
                    Button(L("hodgekou 的全部项目")) { ExternalLink.open(Product.authorProfile) }
                }
                MenuRow(L("退出 Doorman"), symbol: "power", shortcut: "⌘Q") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
        }
        .padding(14)
        .font(AppFont.body)
        .frame(width: 350)
        .background(WindowReader { model.registerInterfaceWindow($0) })
        .environment(\.locale, L10n.locale)
    }

    private func header(_ summary: StatusSummary) -> some View {
        HStack(spacing: 8) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 22, height: 22)
            Text(Product.current.name).font(AppFont.headline)
            Spacer()
            StatusPill(text: summary.headline, tone: summary.tone)
        }
    }

    @ViewBuilder
    private func deviceCard(_ summary: StatusSummary) -> some View {
        if model.settings.boundDeviceID != nil {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: model.deviceSymbol)
                        .font(AppFont.title3)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.deviceName).font(AppFont.body.weight(.medium)).lineLimit(1)
                        Text(summary.deviceDetail ?? summary.detail).font(AppFont.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    SignalBars(rssi: model.estimate)
                }
                Sparkline(points: model.signalHistory, leaveRSSI: model.settings.leaveRSSI)
                    .frame(height: 34)
            }
            .card(padding: 12)
        } else {
            HStack(spacing: 10) {
                Image(systemName: "applewatch.radiowaves.left.and.right")
                    .font(AppFont.title2)
                    .foregroundStyle(.secondary)
                Text(summary.detail).font(AppFont.callout).foregroundStyle(.secondary)
            }
            .card(padding: 12)
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button {
                model.lockNow()
            } label: {
                Label(L("立即锁屏"), systemImage: "lock.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            if model.paused {
                Button {
                    model.resume()
                } label: {
                    Label(L("恢复"), systemImage: "play.fill")
                }
                .controlSize(.large)
            } else {
                Menu {
                    Button(L("15 分钟")) { model.pause(minutes: 15) }
                    Button(L("1 小时")) { model.pause(minutes: 60) }
                    Button(L("3 小时")) { model.pause(minutes: 180) }
                    Divider()
                    Button(L("直到我恢复")) { model.pause(minutes: nil) }
                } label: {
                    Label(L("暂停"), systemImage: "pause.fill")
                }
                .menuStyle(.borderedButton)
                .controlSize(.large)
                .fixedSize()
                .disabled(model.settings.boundDeviceID == nil)
            }
        }
    }
}
