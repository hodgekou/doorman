import DoormanCore
import Foundation
import Testing

@testable import Doorman

// MARK: - 6. @Published settings 归一化不重入

@Suite("6 · settings 归一化去重入")
@MainActor
struct SettingsNormalizationFixTests {
    @Test("归一化后有变化、归一化后无变化、合法值直接修改的副作用次数分别为 1、0、1")
    func settingsDidSetSideEffectCounts() {
        let h = TestHarness()
        let baseSave = h.saveSettingsCalls

        // 1) 归一化后有变化：-60 -> -10 被夹到 -40，最终值相对原值有变化 => 1 次
        h.model.settings.presentRSSI = -10
        #expect(h.model.settings.presentRSSI == -40)
        #expect(h.saveSettingsCalls - baseSave == 1)

        // 2) 归一化后无变化：当前已是 -40，再设为 -10 夹回 -40 => 0 次
        let saveBeforeNoop = h.saveSettingsCalls
        h.model.settings.presentRSSI = -10
        #expect(h.model.settings.presentRSSI == -40)
        #expect(h.saveSettingsCalls - saveBeforeNoop == 0)

        // 3) 合法值直接修改：-40 -> -55 => 1 次
        let saveBeforeValid = h.saveSettingsCalls
        h.model.settings.presentRSSI = -55
        #expect(h.model.settings.presentRSSI == -55)
        #expect(h.saveSettingsCalls - saveBeforeValid == 1)
    }
}
