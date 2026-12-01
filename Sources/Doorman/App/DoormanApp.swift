import SwiftUI

@main
struct DoormanApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuPopover(model: model)
        } label: {
            Image(systemName: model.summary.menuSymbol)
        }
        .menuBarExtraStyle(.window)
        .commands {
            CommandGroup(after: .appInfo) {
                Button(L("给 Doorman 点个 Star")) {
                    model.starOnGitHub(notifyOnSuccess: true)
                }
                .disabled(model.isStarringSelf)
            }
        }
    }
}
