import Foundation
import Testing
@testable import RingABar

@MainActor
struct PanelTransparencyTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "TrioRingTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    @Test func theChoiceIsKept() throws {
        try withDefaults { defaults in
            #expect(Preferences(defaults: defaults).panelTransparency == 50)
            Preferences(defaults: defaults).panelTransparency = 85
            #expect(Preferences(defaults: defaults).panelTransparency == 85)
        }
    }

    @Test(arguments: [(-20, 0), (0, 0), (100, 100), (400, 100)])
    func storedValuesStayInRange(stored: Int, used: Int) throws {
        try withDefaults { defaults in
            defaults.set(stored, forKey: "panel.transparency")
            #expect(Preferences(defaults: defaults).panelTransparency == used)
        }
    }

    @Test func theDefaultLooksLikeTheVersionBeforeTheSetting() {
        #expect(abs(PanelBacking.opacity(transparency: 50, dark: false) - 0.60) < 0.001)
        #expect(abs(PanelBacking.opacity(transparency: 50, dark: true) - 0.75) < 0.001)
    }

    @Test(arguments: [false, true])
    func theSliderRunsFromSolidToClearer(dark: Bool) {
        let opacities = Preferences.panelTransparencies.map { PanelBacking.opacity(transparency: $0, dark: dark) }
        #expect(opacities.first == 1)
        #expect(zip(opacities, opacities.dropFirst()).allSatisfy { $0 > $1 })
        #expect(opacities.allSatisfy { $0 > 0 }, "Some backing has to remain, or the text can disappear")
    }
}
