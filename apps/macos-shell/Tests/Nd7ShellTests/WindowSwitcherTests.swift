import Testing

import Nd7CoreModel
import Nd7Shell

struct WindowSwitcherTests {
    private func sampleItems() -> [SwitcherItem] {
        [
            SwitcherItem(
                id: WindowID(),
                windowLabel: "Caffeine",
                sessionLabel: "play-store-seo",
                program: .claude,
                isBusy: true,
                isCurrent: true
            ),
            SwitcherItem(
                id: WindowID(),
                windowLabel: "OCR Books",
                sessionLabel: "play-store-seo",
                program: .claude,
                isBusy: false,
                isCurrent: false
            ),
            SwitcherItem(
                id: WindowID(),
                windowLabel: "Gemini",
                sessionLabel: "ND7",
                program: .gemini,
                isBusy: false,
                isCurrent: false
            ),
            SwitcherItem(
                id: WindowID(),
                windowLabel: "Deeplinking Thread #1",
                sessionLabel: "Adjust",
                program: .claude,
                isBusy: false,
                isCurrent: false
            ),
            SwitcherItem(
                id: WindowID(),
                windowLabel: "agy-s2",
                sessionLabel: "nd7-render-s2",
                program: .antigravity,
                isBusy: false,
                isCurrent: false
            ),
        ]
    }

    @Test func emptyQueryReturnsAllItemsInOrder() {
        let items = sampleItems()

        #expect(filterSwitcherItems(items, query: "") == items)
        #expect(filterSwitcherItems(items, query: "   ") == items)
    }

    @Test func matchesCaseInsensitiveSubsequencesAndPrefersTighterMatches() throws {
        let exact = try #require(fuzzyScore(query: "gem", candidate: "Gemini"))
        let scattered = try #require(fuzzyScore(query: "gem", candidate: "Great Example Map"))

        #expect(exact > scattered)
        #expect(fuzzyScore(query: "xyz", candidate: "Gemini") == nil)
    }

    @Test func matchesAcrossSessionAndWindowNames() {
        let items = sampleItems()

        let byWindow = filterSwitcherItems(items, query: "ob")
        #expect(byWindow.first?.windowLabel == "OCR Books")

        let bySession = filterSwitcherItems(items, query: "adj deep")
        #expect(bySession.map(\.windowLabel) == ["Deeplinking Thread #1"])

        let byBoth = filterSwitcherItems(items, query: "nd7")
        #expect(byBoth.map(\.windowLabel) == ["Gemini", "agy-s2"])
    }

    @Test func wrapsSelectionMovementAcrossBounds() {
        #expect(moveSwitcherSelection(0, delta: -1, count: 5) == 4)
        #expect(moveSwitcherSelection(4, delta: 1, count: 5) == 0)
        #expect(moveSwitcherSelection(1, delta: 1, count: 5) == 2)
        #expect(moveSwitcherSelection(0, delta: 1, count: 0) == 0)
    }
}
