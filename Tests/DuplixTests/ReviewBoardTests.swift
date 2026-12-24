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

@Test @MainActor func checklistApprovalAffectsOnlyNewReviewRuns() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let policy = ReviewPolicy(file: root.appending(path: "reviews.sqlite"))
    let board = ReviewBoard(policy: policy) { archive, repo, name in
        archive.matches(in: repo, for: name).map { Array($0.dropLast()) }
    }
    let all = ReviewArchive(repositories: ["team/one"], since: 10, through: 20, records: [
        "team/one": (1...4).map { .init(number: $0, reviewer: "u", requestedAt: 15, title: "confidential") }
    ])
    try board.reloadPolicy()
    let old = try board.open(all)
    try board.prepareChange()
    #expect(try policy.view().generation == 0)
    #expect(board.preview.contains("原模板完整 3 份"))
    try board.applyChange()
    let approved = try policy.view()
    #expect(approved.checklist && approved.generation == 1 && approved.approval != nil)
    let fresh = try board.open(all)
    try board.answer(old, reviewer: "u")
    try board.answer(fresh, reviewer: "u")
    for _ in 0..<100 where board.cards.contains(where: { !$0.complete }) {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(board.cards[0].lines.count == 3 && board.cards[0].evaluation.contains("3/4"))
    #expect(board.cards[1].lines.count == 4 && board.cards[1].evaluation.contains("4/4"))
    try board.withdrawComparison()
    #expect(throws: Failure.self) { try board.open(all) }
    try board.prepareChange()
    try board.applyChange()
    let reverted = try board.open(all)
    #expect(!reverted.checklist && reverted.policyGeneration == 2)
    #expect(board.cards[1].checklist)
    board.close()
    #expect(try Data(contentsOf: policy.store.file).range(of: Data("confidential".utf8)) == nil)
}
