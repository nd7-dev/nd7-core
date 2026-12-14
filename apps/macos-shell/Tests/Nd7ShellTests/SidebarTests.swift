import SwiftUI
import Testing

import Nd7CoreModel
import Nd7Shell

/// The pure parts of the sidebar: the icon a program gets and the name a new
/// session gets.
struct SidebarTests {
    @Test func givesEveryProgramItsOwnIconAndTint() {
        let programs: [ProgramKind] = [.shell, .claude, .codex, .antigravity, .gemini]
        let icons = programs.map { sidebarIcon(for: $0) }

        #expect(Set(icons.map(\.symbol)).count == programs.count)
        #expect(Set(icons.map(\.tint)).count == programs.count)
        #expect(icons.allSatisfy { !$0.symbol.isEmpty })
    }

    @Test func namesTheFirstSessionOne() {
        #expect(MainWindowController.nextSessionLabel(taken: []) == "Session 1")
    }

    @Test func skipsTheNumbersAlreadyTaken() {
        let taken = ["Session 1", "play-store-seo", "Session 2"]
        #expect(MainWindowController.nextSessionLabel(taken: taken) == "Session 3")
    }

    @Test func fillsAGapRatherThanCountingOn() {
        #expect(MainWindowController.nextSessionLabel(taken: ["Session 2"]) == "Session 1")
    }
}
