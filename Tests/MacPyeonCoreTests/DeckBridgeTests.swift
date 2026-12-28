import Foundation
import Testing
@testable import MacPyeonCore

struct DeckBridgeTests {
    @Test func splitsLinesAcrossChunks() {
        var buffer = LineBuffer(limit: 10)
        #expect(buffer.append(Data("ab".utf8)) == [])
        #expect(buffer.append(Data("c\nde\nf".utf8)) == [Data("abc".utf8), Data("de".utf8)])
        #expect(buffer.append(Data(repeating: 65, count: 20)) == nil)
    }

    /// 맥편해덱과 약속한 이름이라 바뀌면 안 된다.
    @Test func commandNamesAreStable() {
        #expect(DeckCommand.allCases.count == 38)
        #expect(DeckCommand(rawValue: "window.left")?.layout == .leftHalf)
        #expect(DeckCommand(rawValue: "mic.mute")?.needsAccessibility == false)
        #expect(DeckCommand(rawValue: "task.manager") == .taskManager)
        #expect(DeckCommand(rawValue: "rm -rf") == nil)
    }

    @Test func brightnessMovesInTenPercentSteps() {
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.001 }
        #expect(near(BrightnessStep.next(from: 0.5, up: true), 0.6))
        #expect(near(BrightnessStep.next(from: 0.5, up: false), 0.4))
        #expect(near(BrightnessStep.next(from: 0.47, up: true), 0.5))
        #expect(near(BrightnessStep.next(from: 0.47, up: false), 0.4))
        #expect(BrightnessStep.next(from: 1, up: true) == 1)
        // 버튼으로는 화면이 꺼져 보일 만큼 어두워지지 않는다.
        #expect(BrightnessStep.next(from: 0.1, up: false) == BrightnessStep.minimum)
        #expect(BrightnessStep.next(from: 0.02, up: false) == 0.02)
        #expect(near(BrightnessStep.next(from: 0.05, up: true), 0.1))
    }
}
