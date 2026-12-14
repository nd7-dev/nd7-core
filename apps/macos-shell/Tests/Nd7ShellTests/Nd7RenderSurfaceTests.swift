import AppKit
import Foundation
import Testing

import Nd7TerminalSurface

@MainActor
struct Nd7RenderSurfaceTests {
    /// Records what a surface tells its shell.
    private final class Recorder: TerminalSurfaceDelegate {
        var grids: [(columns: Int, rows: Int)] = []
        var input = Data()

        func surface(_ surface: any TerminalSurface, didProduceInput data: Data) {
            input.append(data)
        }

        func surface(
            _ surface: any TerminalSurface, didResizeGridToColumns columns: Int, rows: Int
        ) {
            grids.append((columns, rows))
        }

        func surface(_ surface: any TerminalSurface, didChangeTitle title: String) {}
        func surfaceDidRingBell(_ surface: any TerminalSurface) {}
        func surface(_ surface: any TerminalSurface, didRequestClipboardWrite text: String) {}
        func surfaceDidRequestClipboardRead(_ surface: any TerminalSurface) -> String? { nil }
        func surface(_ surface: any TerminalSurface, didClickLink url: URL) {}
    }

    private func surfaceAndRecorder() -> (Nd7RenderSurface, Recorder) {
        let surface = Nd7RenderSurface(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        let recorder = Recorder()
        surface.delegate = recorder
        return (surface, recorder)
    }

    @Test func tellsTheShellTheGridAfterAResize() {
        let (surface, recorder) = surfaceAndRecorder()

        surface.resize(pixelSize: CGSize(width: 1600, height: 960), scale: 2)

        #expect(recorder.grids.count == 1)
        #expect(recorder.grids.last?.columns ?? 0 > 0)
        #expect(recorder.grids.last?.rows ?? 0 > 0)
    }

    @Test func saysNothingWhenAResizeLeavesTheGridAsItWas() {
        let (surface, recorder) = surfaceAndRecorder()
        surface.resize(pixelSize: CGSize(width: 1600, height: 960), scale: 2)

        surface.resize(pixelSize: CGSize(width: 1600, height: 960), scale: 2)

        #expect(recorder.grids.count == 1)
    }

    @Test func aWiderSurfaceHoldsMoreColumns() {
        let (surface, recorder) = surfaceAndRecorder()

        surface.resize(pixelSize: CGSize(width: 800, height: 960), scale: 2)
        surface.resize(pixelSize: CGSize(width: 1600, height: 960), scale: 2)

        #expect(recorder.grids.count == 2)
        #expect(recorder.grids[1].columns > recorder.grids[0].columns)
        #expect(recorder.grids[1].rows == recorder.grids[0].rows)
    }

    @Test func fitsMoreColumnsWhenTheFontGetsSmaller() {
        let (surface, recorder) = surfaceAndRecorder()
        surface.resize(pixelSize: CGSize(width: 1600, height: 960), scale: 2)
        let appearance = TerminalAppearance(
            font: NSFont.monospacedSystemFont(ofSize: 8, weight: .regular),
            foreground: .white,
            background: .black,
            cursorColor: .white,
            selectionColor: .selectedTextBackgroundColor
        )

        surface.applyAppearance(appearance)

        #expect(recorder.grids.count == 2)
        #expect(recorder.grids[1].columns > recorder.grids[0].columns)
    }

    @Test func passesTheTerminalsOwnAnswerBackToTheShell() {
        let (surface, recorder) = surfaceAndRecorder()
        surface.resize(pixelSize: CGSize(width: 1600, height: 960), scale: 2)

        // Device status report: the terminal answers with the cursor position.
        surface.feed(Data("\u{1B}[6n".utf8))

        let answer = String(decoding: recorder.input, as: UTF8.self)
        #expect(answer == "\u{1B}[1;1R")
    }
}
