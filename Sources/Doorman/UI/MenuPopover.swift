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
            updateBanner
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
                MenuRow(updateMenuTitle, symbol: updateMenuSymbol) {
                    handleUpdateMenuAction()
                }
                .disabled(model.updater.status.isBusy)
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
        .background(WindowHeightFitter())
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

    private var updateMenuTitle: String {
        switch model.updater.status {
        case .checking:
            return L("正在检查更新…")
        case .preparing(let target, _, _, .cacheExpiredNewerVersion):
            return L("正在后台准备新版 %@…", target.displayVersion)
        case .preparing(let target, _, _, _):
            return L("正在准备 Doorman %@…", target.displayVersion)
        case .verifyingBeforeInstall:
            return L("正在复查最新版本…")
        case .installing:
            return L("正在安装更新…")
        case .readyToInstall(let target, _):
            return L("安装 Doorman %@ 并重启", target.displayVersion)
        case .updateAvailable(let target, _):
            return L("下载 Doorman %@…", target.displayVersion)
        case .idle, .upToDate, .failed:
            return L("检查更新…")
        }
    }

    private var updateMenuSymbol: String {
        switch model.updater.status {
        case .readyToInstall:
            return "arrow.down.circle.fill"
        case .updateAvailable:
            return "arrow.down.circle"
        default:
            return "arrow.clockwise"
        }
    }

    private func handleUpdateMenuAction() {
        switch model.updater.status {
        case .readyToInstall:
            model.updater.confirmInstallAndRestart()
        case .updateAvailable:
            model.updater.downloadAvailableUpdate()
        default:
            model.updater.checkNow()
        }
    }

    @ViewBuilder
    private var updateBanner: some View {
        switch model.updater.status {
        case .readyToInstall(let target, let notice):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: notice == nil ? "arrow.down.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(notice == nil ? Tone.info.color : Tone.warn.color)
                    Text(L("Doorman %@ 已准备好", target.displayVersion))
                        .font(AppFont.callout.weight(.semibold))
                    Spacer()
                }
                Text(readyDetail(for: notice))
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(L("安装并重启")) {
                        model.updater.confirmInstallAndRestart()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button(L("跳过此版本")) {
                        model.updater.skipCurrentUpdate()
                    }
                    .controlSize(.small)
                    Spacer()
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill((notice == nil ? Tone.info.color : Tone.warn.color).opacity(0.12))
            )

        case .updateAvailable(let target, let notice):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(Tone.info.color)
                    Text(L("发现新版本 Doorman %@", target.displayVersion))
                        .font(AppFont.callout.weight(.semibold))
                    Spacer()
                }
                Text(availableDetail(for: notice))
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(L("下载更新")) {
                        model.updater.downloadAvailableUpdate()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button(L("跳过此版本")) {
                        model.updater.skipCurrentUpdate()
                    }
                    .controlSize(.small)
                    Spacer()
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Tone.info.color.opacity(0.12))
            )

        case .preparing(let target, let progress, let userInitiated, let reason)
        where userInitiated || reason == .cacheExpiredNewerVersion || reason == .cacheRecovery:
            VStack(alignment: .leading, spacing: 6) {
                Text(preparingTitle(target: target, reason: reason))
                    .font(AppFont.caption.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                if let progress {
                    ProgressView(value: progress)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Tone.info.color.opacity(0.1))
            )

        case .verifyingBeforeInstall(let target):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(L("正在安装前复查 Doorman %@ 是否为最新版本…", target.displayVersion))
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Tone.info.color.opacity(0.1))
            )

        case .installing(let target, let progress):
            VStack(alignment: .leading, spacing: 6) {
                Text(L("正在安装 Doorman %@ 并准备重启…", target.displayVersion))
                    .font(AppFont.caption.weight(.medium))
                if let progress {
                    ProgressView(value: progress)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Tone.info.color.opacity(0.1))
            )

        case .upToDate:
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Tone.good.color)
                Text(L("已是最新版本"))
                    .font(AppFont.caption)
                Spacer()
                Button(L("知道了")) { model.updater.clearTransientNotice() }
                    .controlSize(.small)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Tone.good.color.opacity(0.12))
            )

        case .failed(let message):
            IssueBanner(message: message, actionTitle: L("重试"), tone: .warn) {
                model.updater.checkNow()
            }

        case .idle, .checking, .preparing:
            EmptyView()
        }
    }

    private func readyDetail(for notice: UpdateReadyNotice?) -> String {
        switch notice {
        case nil:
            return L("已在后台下载并完成签名校验，确认后安装并重启。")
        case .offlineRetryLater:
            return L("当前处于离线状态，无法在安装前复查最新版本。已保留本地缓存，请联网后稍后重试。")
        case .recheckFailedRetryLater(let detail):
            return L("安装前复查失败，已保留本地缓存，请稍后重试（%@）。", detail)
        case .installFailed(let detail):
            return L("安装未完成，已保留本地缓存，可稍后重试（%@）。", detail)
        }
    }

    private func availableDetail(for notice: UpdateAvailableNotice?) -> String {
        switch notice {
        case nil:
            return L("点击下载并校验完整安装包，确认后再安装并重启。")
        case .downloadFailed(let detail):
            return L("上次下载未完成（%@），可重新下载。", detail)
        case .verificationFailed(let detail):
            return detail
        }
    }

    private func preparingTitle(target: UpdateTarget, reason: UpdatePrepareReason) -> String {
        switch reason {
        case .cacheExpiredNewerVersion:
            return L("检测到更新的 Doorman %@，正在后台准备新版…", target.displayVersion)
        case .cacheRecovery:
            return L("本地缓存需要重建，正在重新下载 Doorman %@…", target.displayVersion)
        case .initial:
            return L("正在下载并校验 Doorman %@…", target.displayVersion)
        }
    }
}
