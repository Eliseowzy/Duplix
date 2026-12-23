import Testing
import Foundation
import CoreGraphics
import DuplixCore
@testable import Duplix

private let export = ReviewArchive(repositories: ["team/one", "team/two", "team/missing"], since: 10, through: 20, records: [
    "team/one": [.init(number: 3, reviewer: "u", requestedAt: 10, title: "first"),
                 .init(number: 4, reviewer: "x", requestedAt: 10, title: "other reviewer")],
    "team/two": [.init(number: 5, reviewer: "u", requestedAt: 20, title: "second"),
                 .init(number: 6, reviewer: "u", requestedAt: 21, title: "future")]
])

@Test @MainActor func isolatedQueriesJoinInScopeOrderAndIgnoreLateAnswers() async throws {
    let board = ReviewBoard { archive, repository, reviewer in
        if repository == "team/one" { try await Task.sleep(for: .milliseconds(70)) }
        if repository == "team/missing" { throw Failure.connection }
        return archive.matches(in: repository, for: reviewer)
    }
    let a = try board.open(export)
    try board.answer(a, reviewer: "u")
    let waiting = try board.open(export)
    #expect(throws: Failure.self) { try board.answer(a, reviewer: "other") }
    #expect(board.selected == waiting.id)
    for _ in 0..<100 where !board.cards[0].complete { try await Task.sleep(for: .milliseconds(10)) }
    #expect(board.cards[0].text.contains("未覆盖 team/missing"))
    #expect(board.cards[0].lines == ["team/one#3 · first", "team/two#5 · second"])
    #expect(board.cards[1].questionID == waiting.questionID)
    board.stop(waiting.id)
    #expect(throws: Failure.self) { try board.answer(waiting, reviewer: "u") }
}

@Test @MainActor func saturatedCardsStopAndReopen() async throws {
    let board = ReviewBoard()
    let cards = try (0..<8).map { _ in try board.open(export) }
    #expect(throws: Failure.self) { try board.open(export) }
    try board.answer(cards[1], reviewer: "u")
    board.stop(cards[1].id)
    _ = try board.open(export)
    try await Task.sleep(for: .milliseconds(40))
    #expect(board.cards[1].text == "已停止")
    board.close()
    #expect(board.cards.isEmpty)
}
