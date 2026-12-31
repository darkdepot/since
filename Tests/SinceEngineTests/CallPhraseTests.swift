import Foundation
import Testing
import WhisprCore

@Test func attenuationUsesWholeReferenceBlocksAtEveryWindowOffset() throws {
    var phrase = [Int16](repeating: 4000, count: 12000)
    for i in 4800..<9000 { phrase[i] = 0 }
    phrase[4799] = 120
    var changed = phrase
    changed[4799] = 30
    let single = CallPhrase([phrase, phrase, changed], reference: phrase)
    #expect(try #require(single.comparison).dipDB < 0.1)
    // A 100 ms dip just over threshold halfway between two 20 ms boundaries.
    for i in 240..<2640 { changed[i] = 2815 }
    let dip = CallPhrase([phrase, phrase, changed], reference: phrase)
    #expect(dip.failures.contains("приглушение"))
}
