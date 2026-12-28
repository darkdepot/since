import Testing
@testable import WhisprCore

private func line(_ id: String, _ start: Int64, _ end: Int64, _ voice: Int = 1) -> Turn {
    Turn(id: id, span: Span(start, end)!, speaker: .remote(voice), text: "Синтетическая метка")
}

@Test func transferRequiresUnambiguousMajorityInBothDirectionsWithoutDoubleCounting() {
    let split = AssignmentTransfer(from: [line("one", 0, 10)], to: [line("two", 0, 8, 2), line("three", 1, 9, 3)],
                                   groups: [1: "А"])
    #expect(split.groups.isEmpty && split.untransferred == 1)

    let merged = AssignmentTransfer(from: [line("one", 0, 8), line("two", 1, 9, 2)], to: [line("three", 0, 9, 3)],
                                    groups: [1: "А", 2: "Б"])
    #expect(merged.groups.isEmpty && merged.untransferred == 2)

    let overlap = AssignmentTransfer(from: [line("one", 0, 8), line("nested", 0, 4)], to: [line("two", 0, 4, 2)],
                                     groups: [1: "А"])
    #expect(overlap.groups.isEmpty && overlap.untransferred == 1)
}

@Test func transferKeepsOneAssignedPersonOnBothMatchingNewVoices() {
    let mapped = AssignmentTransfer(from: [line("one", 0, 8), line("two", 10, 18, 2)],
                                    to: [line("three", 0, 8, 3), line("four", 10, 18, 4)],
                                    groups: [1: "А", 2: "А"])
    #expect(mapped.groups == [3: "А", 4: "А"])
    #expect(mapped.untransferred == 0)
}

@Test func transferMatchesThreeVoicesIndependentlyWhenTwoBelongToAnna() {
    let transfer = AssignmentTransfer(from: [line("a1", 0, 8, 1), line("b", 10, 18, 2), line("a3", 20, 28, 3)],
                                      to: [line("one", 0, 8, 1), line("two", 10, 18, 2), line("three", 20, 28, 3)],
                                      groups: [1: "Анна", 2: "Борис", 3: "Анна"])
    #expect(transfer.groups == [1: "Анна", 2: "Борис", 3: "Анна"])
    #expect(transfer.untransferred == 0)
}

@Test(arguments: [true, false])
func mergedVoicesStayUnnamedWhenTheOtherSourceHasTheSamePersonOrNoName(otherNamed: Bool) {
    let transfer = AssignmentTransfer(from: [line("one", 0, 8, 1), line("two", 1, 9, 2)],
                                      to: [line("merged", 0, 9, 3)],
                                      groups: otherNamed ? [1: "Анна", 2: "Анна"] : [1: "Анна"])
    #expect(transfer.groups.isEmpty)
    #expect(transfer.untransferred == (otherNamed ? 2 : 1))
}
