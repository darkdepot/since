import XCTest
@testable import SinceKit

final class SummaryDisplayTests: XCTestCase {
    func testInlineImageBecomesLinkWithoutChangingSource() {
        let source = "Inline ![Экран из демо](https://example.com/a.png)"
        XCTAssertEqual(SummaryDisplay.prepare(source), "Inline [Экран из демо](https://example.com/a.png)")
        XCTAssertEqual(source, "Inline ![Экран из демо](https://example.com/a.png)")
    }

    func testInlineImagesKeepTitlesAndUseAddressWhenAltIsEmpty() {
        for (source, expected) in [
            ("![](https://example.com/a.png)", "[https://example.com/a.png](https://example.com/a.png)"),
            ("![Экран](https://example.com/a.png \"Demo\")", "[Экран](https://example.com/a.png \"Demo\")"),
            ("![](https://example.com/a.png 'Demo')", "[https://example.com/a.png](https://example.com/a.png 'Demo')"),
            ("![](<https://example.com/a.png> \"Demo\")", "[https://example.com/a.png](<https://example.com/a.png> \"Demo\")"),
            ("![nested [alt]](https://example.com/a_(1).png)", "[nested [alt]](https://example.com/a_(1).png)"),
            (#"![escaped \] alt](https://example.com/a\(1\).png)"#, #"[escaped \] alt](https://example.com/a\(1\).png)"#)
        ] {
            XCTAssertEqual(SummaryDisplay.prepare("Inline " + source), "Inline " + expected, source)
        }
    }

    func testLiteralExclamationBeforeConvertedImageCannotRecreateAnImage() {
        for (source, expected) in [
            ("!![alt](url)", #"\![alt](url)"#),
            ("!!![alt](url)", #"!\![alt](url)"#),
            ("!![](url)", #"\![url](url)"#),
            ("!![alt][ref]\n[ref]: /asset", #"\![alt](/asset)"# + "\n"),
            ("!![alt][]\n[alt]: /asset", #"\![alt](/asset)"# + "\n"),
            ("!![alt]\n[alt]: /asset", #"\![alt](/asset)"# + "\n"),
            (#"\!![alt](url)"#, #"\![alt](url)"#),
            (#"\\!![alt](url)"#, #"\\\![alt](url)"#),
            ("`!![alt](url)`", "`!![alt](url)`"),
            ("!![alt][missing]", "!![alt][missing]")
        ] {
            XCTAssertEqual(SummaryDisplay.prepare(source), expected, source)
        }
    }

    func testReferenceDefinitionsInContainersResolveAndDisappearButCodeStaysLiteral() {
        for prefix in ["> ", "> > ", "- "] {
            let source = "![image][ref] [doc][ref]\n\n" + prefix + "[ref]: /asset \"Title\""
            XCTAssertEqual(SummaryDisplay.prepare(source), "[image](/asset \"Title\") [doc](/asset \"Title\")\n\n")
        }
        let note = "![image][ref] [doc][ref] [^n]\n\n[^n]: Note with [inside][ref].\n    [ref]: /asset \"Title\"\n[ref]: /later"
        XCTAssertEqual(SummaryDisplay.prepare(note), "[image](/asset \"Title\") [doc](/asset \"Title\") \(reference(1))\n\n" + footnote(1, "Note with [inside](/asset \"Title\").") + "\n")
        let code = "> ```\n> [ref]: /code\n> ```\n![image][ref]"
        XCTAssertEqual(SummaryDisplay.prepare(code), code)
        let noteCode = "Read[^n].\n\n[^n]: Code:\n    ```\n    [ref]: /code\n    ```\n![image][ref]"
        XCTAssertEqual(SummaryDisplay.prepare(noteCode), "Read\(reference(1)).\n\n![image][ref]\n\n" + footnote(1, "Code:\n```\n[ref]: /code\n```") + "\n")
    }

    func testAllThreeReferenceImageFormsWithAndWithoutTitles() {
        for title in ["", " \"Demo\"", " 'Demo'", " (Demo)"] {
            for image in ["![Экран][ref]", "![Экран][]", "![Экран]"] {
                let reference = image.contains("[ref]") ? "ref" : "Экран"
                let source = "Inline " + image + "\n\n[\(reference)]: https://example.com/a.png" + title
                XCTAssertEqual(SummaryDisplay.prepare(source), "Inline [Экран](https://example.com/a.png\(title))\n\n", source)
            }
        }
        XCTAssertEqual(SummaryDisplay.prepare("Inline ![][ref]\n[ref]: image.png \"Demo\""), "Inline [image.png](image.png \"Demo\")\n")
    }

    func testReferenceImagesAndLinksWithoutDefinitionsStayVerbatim() {
        let source = "![alt][missing] ![alt][] ![alt]\n[text][missing] [text][] [просто скобки] [^missing]"
        XCTAssertEqual(SummaryDisplay.prepare(source), source)
        XCTAssertEqual(SummaryDisplay.prepare("![alt [doc]][missing]\n[doc]: /docs"), "![alt [doc]][missing]\n")
    }

    func testReferenceLinksResolveAllFormsIgnoringCaseAndLabelWhitespace() {
        let source = "[текст][DOC] [документация][] [ДОКУМЕНТАЦИЯ] [other][two  words]\n\n[doc]: https://example.com \"Docs\"\n[Документация]: /docs\n[two words]: /words"
        XCTAssertEqual(SummaryDisplay.prepare(source), "[текст](https://example.com \"Docs\") [документация](/docs) [ДОКУМЕНТАЦИЯ](/docs) [other](/words)\n\n")
    }

    func testImageAndNormalLinkShareDefinitionAndFirstDefinitionWins() {
        let source = "![Preview][asset] [Download][asset]\n\n[asset]: /a.png \"Asset\"\n[ASSET]: /wrong.png"
        XCTAssertEqual(SummaryDisplay.prepare(source), "[Preview](/a.png \"Asset\") [Download](/a.png \"Asset\")\n\n")
    }

    func testTaskMarkersRemainTasksEvenWithMatchingDefinitions() {
        let source = "- [ ] задача\n- [x] задача\n  + [X] вложенная\n1. [x] done\n> - [ ] quoted\n[x]\n\n[ ]: /empty\n[x]: /checked"
        XCTAssertEqual(SummaryDisplay.prepare(source), "- [ ] задача\n- [x] задача\n  + [X] вложенная\n1. [x] done\n> - [ ] quoted\n[x](/checked)\n\n")
    }

    func testCodeFencesKeepImagesFootnotesAndDefinitionsVerbatim() {
        for fence in ["```", "````", "~~~~", "~~~~~~"] {
            let inner = "![x](y) [^1] ![alt][ref]\n[ref]: url\n[^1]: code note\n"
            // A fence of the other kind, or a shorter fence, must not close the block.
            let other = fence.first == "~" ? "```\n~~~\n" : "~~~\n``\n"
            let code = fence + "swift\n" + inner + other + fence + "\n"
            let source = code + "![outside](url)"
            XCTAssertEqual(SummaryDisplay.prepare(source), code + image("outside", "url"))
        }
    }

    func testUnclosedFencesProtectTheRestOfTheSource() {
        for fence in ["```", "~~~~", "````````"] {
            let source = "Before\n" + fence + "\n![x](y) [^1]\n[ref]: url\n[^1]: text\n---\nEarlier summary (old)\n![old](url)"
            XCTAssertEqual(SummaryDisplay.prepare(source), source)
        }
    }

    func testFencesInsideQuotesAndListItemsKeepTheirContentLiteral() {
        for code in [
            "> ~~~~\n> ![x](y) [^1]\n> ```\n> ~~~~\n",
            "- ```swift\n  ![x](y) [^1]\n  ```\n",
            "123. Item\n\n     ~~~~\n     ![x](y) [^1]\n     ~~~~\n"
        ] {
            XCTAssertEqual(SummaryDisplay.prepare(code + "\n![out](url)"), code + "\n" + image("out", "url"))
        }
    }

    func testIndentedCodeIsLiteralButIndentedListContentStillTransforms() {
        let source = "    ![code](url) [^1]\n    [ref]: /code\n\n\t![tab](url)\n\n- item\n    ![list](url)"
        XCTAssertEqual(SummaryDisplay.prepare(source), "    ![code](url) [^1]\n    [ref]: /code\n\n\t![tab](url)\n\n- item\n    [list](url)")
    }

    func testInlineCodeWithSingleDoubleAndLongerBackticksIsUntouched() {
        let source = "`![x](y) [^1] ![alt][ref]`\n``a ` ![x](y) [^1]``\n````![x](y) ``` [^1]````\n![outside](url)\n\n[ref]: /asset\n[^1]: note"
        let expected = "`![x](y) [^1] ![alt][ref]`\n``a ` ![x](y) [^1]``\n````![x](y) ``` [^1]````\n[outside](url)\n\n" + footnote(1, "note") + "\n"
        XCTAssertEqual(SummaryDisplay.prepare(source), expected)
    }

    func testMultilineCodeSpansProtectDefinitionLinesAndEscapedClosingBackticks() {
        let source = "``code\n[ref]: url\n[^1]: note\n![x](y)``\n`slash \\`\n![out](url)"
        XCTAssertEqual(SummaryDisplay.prepare(source), "``code\n[ref]: url\n[^1]: note\n![x](y)``\n`slash \\`\n[out](url)")
    }

    func testEscapedSyntaxAndExistingInlineLinksAreNotReinterpreted() {
        let source = #"\![x](url) \[doc] [doc](https://example.com/![x](y)) `[^1]`"# + "\n[doc]: /docs"
        XCTAssertEqual(SummaryDisplay.prepare(source), #"\![x](url) \[doc] [doc](https://example.com/![x](y)) `[^1]`"# + "\n")
    }

    func testLinkTextAlsoConvertsNestedImagesAndFootnoteMentions() {
        let source = "[![Diagram](/diagram.png)](/report) [![alt][asset]][doc] [see[^note]](/report)\n\n[asset]: /asset.png\n[doc]: /docs\n[^note]: Linked note"
        XCTAssertEqual(SummaryDisplay.prepare(source), "[[Diagram](/diagram.png)](/report) [[alt](/asset.png)](/docs) [see\(reference(1))](/report)\n\n" + footnote(1, "Linked note") + "\n")
    }

    func testInlineCodeCannotPairAcrossParagraphHeadingListOrQuoteBoundaries() {
        for (source, expected) in [
            ("`open\n\n![out](url) [doc]\n[doc]: /docs\n`close", "`open\n\n[out](url) [doc](/docs)\n`close"),
            ("`open\n# Heading ![out](url)\n`close", "`open\n# Heading [out](url)\n`close"),
            ("- `open\n- ![out](url) `close", "- `open\n- [out](url) `close"),
            ("> `open\n![out](url) `close", "> `open\n[out](url) `close")
        ] {
            XCTAssertEqual(SummaryDisplay.prepare(source), expected)
        }
        let valid = "> `code\n> ![x](url)`\n\n- ``code\n  ![x](url)``"
        XCTAssertEqual(SummaryDisplay.prepare(valid), valid)
        let paragraph = "`code\n2. ![x](url) remains in the paragraph`"
        XCTAssertEqual(SummaryDisplay.prepare(paragraph), paragraph)
    }

    func testDeeplyNestedLabelsArePreparedWithoutRecursiveCalls() {
        let prefix = String(repeating: "[", count: 5_000)
        let suffix = String(repeating: "]", count: 5_000)
        XCTAssertEqual(SummaryDisplay.prepare(prefix + "![x](url)" + suffix), prefix + "[x](url)" + suffix)
    }

    func testEscapedFirstBacktickStillAllowsTheRemainingRunToOpenCode() {
        for count in 1...4 {
            let source = "\\" + String(repeating: "`", count: count + 1) + "![code](url) [^1]" + String(repeating: "`", count: count)
            XCTAssertEqual(SummaryDisplay.prepare(source), source)
        }
    }

    func testMultilineBracketsCannotRestoreRemovedDefinitionLines() {
        XCTAssertEqual(SummaryDisplay.prepare("[\n[ref]: /docs\n]\n[ref]"), "[\n]\n[ref](/docs)")
        XCTAssertEqual(SummaryDisplay.prepare("![alt][\n[ref]: /docs\nmissing]\n[ref]"), "![alt][\nmissing]\n[ref](/docs)")
    }

    func testUnclosedContainerFenceEndsWhenItsQuoteOrListEnds() {
        for (source, expected) in [
            ("> ~~~~\n> ![code](url)\n\n![out](url)", "> ~~~~\n> ![code](url)\n\n" + image("out", "url")),
            ("- ~~~~\n  ![code](url)\n\n![out](url)", "- ~~~~\n  ![code](url)\n\n" + image("out", "url"))
        ] {
            XCTAssertEqual(SummaryDisplay.prepare(source), expected)
        }
    }

    func testFootnotesUseFirstMentionOrderAndReuseNumbers() {
        let source = "First[^b], second[^a], repeated[^b], unknown[^missing].\n\n[^a]: Alpha\n[^b]: Beta"
        XCTAssertEqual(SummaryDisplay.prepare(source), "First\(reference(1)), second\(reference(2)), repeated\(reference(1)), unknown[^missing].\n\n" + footnote(1, "Beta", last: false) + footnote(2, "Alpha", first: false) + "\n")
    }

    func testFootnoteContinuationAndMarkupAreKeptInPrivateBlock() {
        let source = "Decision[^why].\n\n[^why]: First **reason**.\n    Second line with ![diagram][img].\n\tThird line.\n[img]: /diagram.png"
        XCTAssertEqual(SummaryDisplay.prepare(source), "Decision\(reference(1)).\n\n" + footnote(1, "First **reason**.\nSecond line with [diagram](/diagram.png).\nThird line.") + "\n")
    }

    func testFootnoteParagraphsAndUnreferencedDefinitionsDoNotLoseText() {
        let source = "Read[^one].\n\n[^unused]: Keep this too.\n[^one]: First paragraph.\n\n    Second paragraph."
        XCTAssertEqual(SummaryDisplay.prepare(source), "Read\(reference(1)).\n\n" + footnote(1, "First paragraph.\n\nSecond paragraph.", last: false) + footnote(2, "Keep this too.", first: false) + "\n")
    }

    func testFootnoteNumbersUseMultipleDigits() {
        let mentions = (1...12).map { "[^\($0)]" }.joined(separator: " ")
        let definitions = (1...12).map { "[^\($0)]: Note \($0)" }.joined(separator: "\n")
        let expected = (1...12).map(reference).joined(separator: " ") + "\n\n" +
            (1...12).map { footnote($0, "Note \($0)", first: $0 == 1, last: $0 == 12) }.joined() + "\n"
        XCTAssertEqual(SummaryDisplay.prepare(mentions + "\n\n" + definitions), expected)
    }

    func testDoubleDigitFootnoteKeepsParagraphAndCodeWithinItsBlock() {
        let mentions = (1...10).map { "[^\($0)]" }.joined(separator: " ")
        let firstNine = (1...9).map { "[^\($0)]: Note \($0)" }.joined(separator: "\n")
        let source = mentions + "\n\n" + firstNine + "\n[^10]: First paragraph.\n\n    Second paragraph.\n    ```swift\n    let value = 10\n    ```"
        let expected = (1...10).map(reference).joined(separator: " ") + "\n\n" +
            (1...9).map { footnote($0, "Note \($0)", first: $0 == 1, last: false) }.joined() +
            footnote(10, "First paragraph.\n\nSecond paragraph.\n```swift\nlet value = 10\n```", first: false) + "\n"
        XCTAssertEqual(SummaryDisplay.prepare(source), expected)
    }

    func testAppendedSummariesKeepSeparateFootnotesAndReferenceDestinations() {
        let source = "New[^1] [doc].\n\n[^1]: New note\n[doc]: /new\n\n---\n\n**Earlier summary (yesterday)**\nOld[^1] [doc].\n\n[^1]: Old note\n[doc]: /old"
        let expected = "New\(reference(1)) [doc](/new).\n\n\n" + footnote(1, "New note") + "\n---\n\n**Earlier summary (yesterday)**\nOld\(reference(1)) [doc](/old).\n\n" + footnote(1, "Old note") + "\n"
        XCTAssertEqual(SummaryDisplay.prepare(source), expected)
    }

    func testSegmentsNeverResolveEachOthersReferencesOrFootnotes() {
        let source = "[doc] ![photo][asset] [^1]\n\n---\n_Earlier summary (any time)_\n[doc] ![photo][asset] [^1]\n\n[doc]: /old\n[asset]: /photo\n[^1]: Old only"
        let expected = "[doc] ![photo][asset] [^1]\n\n---\n_Earlier summary (any time)_\n[doc](/old) [photo](/photo) \(reference(1))\n\n" + footnote(1, "Old only") + "\n"
        XCTAssertEqual(SummaryDisplay.prepare(source), expected)
    }

    func testOrdinaryThematicBreakDoesNotSplitTheReferenceScope() {
        let source = "[doc]\n---\nSome earlier discussion\n[doc]: /docs"
        XCTAssertEqual(SummaryDisplay.prepare(source), "[doc](/docs)\n---\nSome earlier discussion\n")
    }

    func testThreeSegmentsRecognizeHeadingAndItalicMarkerDecoration() {
        let source = "A[^1]\n[^1]: A note\n---\n### Earlier summary (2)\nB[^1]\n[^1]: B note\n---\n*Earlier summary (1)*\nC[^1]\n[^1]: C note"
        let expected = "A\(reference(1))\n\n" + footnote(1, "A note") + "\n---\n### Earlier summary (2)\nB\(reference(1))\n\n" + footnote(1, "B note") + "\n---\n*Earlier summary (1)*\nC\(reference(1))\n\n" + footnote(1, "C note") + "\n"
        XCTAssertEqual(SummaryDisplay.prepare(source), expected)
    }

    func testEmptyWhitespaceUnicodeAndUnmatchedSyntaxRemainIntact() {
        for source in ["", " ", "   \t\n\n", "\r\n", "Русский 👩🏽‍💻 e\u{301}\u{0}", "[", "![", "![x](/unfinished", "[doc]:", "[doc]: /url invalid title", "[x](url", "`no closer ![x](unfinished"] {
            XCTAssertEqual(SummaryDisplay.prepare(source), source)
        }
        XCTAssertEqual(SummaryDisplay.prepare("`unmatched ![x](url)"), "`unmatched [x](url)")
    }

    func testCRLFIsPreservedIncludingCodeAndGeneratedNotes() {
        let source = "![x](url) [^1]\r\n\r\n```\r\n![code](url)\r\n```\r\n\r\n[^1]: Note"
        XCTAssertEqual(SummaryDisplay.prepare(source), "[x](url) \(reference(1))\r\n\r\n```\r\n![code](url)\r\n```\r\n\r\n" + footnote(1, "Note", newline: "\r\n") + "\r\n")
    }

    func testAuthoredSummaryPreservesEveryOtherMarkdownElement() {
        // Authored here for the contract, independently of any renderer or stored summary.
        let source = """
        # Launch review
        ## Decisions
        ### Product
        #### Delivery
        ##### Follow-up

        We agreed on **Friday** and *one owner* per action.

        - Publish the build
          - Check the release note
        1. Review feedback
           1. Reply to the team
        - [ ] Send the link
        - [x] Confirm the date

        > Ship the smallest useful result.

        Read [the plan][plan] or [the calendar](https://example.com/calendar).
        Use `![literal](url)` and ``a ` backtick``.

        ~~~~swift
        let sample = "![x](y) [^note]"
        ```
        ~~~~

        | Статья | Сумма |
        | --- | ---: |
        | Билеты | 125 |
        | Отель | 110 |

        ~~Wednesday~~ Friday[^note].

        ---

        ![Demo screenshot](https://example.com/demo.png "Preview")

        [plan]: https://example.com/plan
        [^note]: The team confirmed the date.
        """
        let expected = """
        # Launch review
        ## Decisions
        ### Product
        #### Delivery
        ##### Follow-up

        We agreed on **Friday** and *one owner* per action.

        - Publish the build
          - Check the release note
        1. Review feedback
           1. Reply to the team
        - [ ] Send the link
        - [x] Confirm the date

        > Ship the smallest useful result.

        Read [the plan](https://example.com/plan) or [the calendar](https://example.com/calendar).
        Use `![literal](url)` and ``a ` backtick``.

        ~~~~swift
        let sample = "![x](y) [^note]"
        ```
        ~~~~

        | Статья | Сумма |
        | --- | ---: |
        | Билеты | 125 |
        | Отель | 110 |

        ~~Wednesday~~ Friday\(reference(1)).

        ---

        %IMAGE%

        %NOTE%

        """.replacingOccurrences(of: "%IMAGE%", with: image("Demo screenshot", "https://example.com/demo.png"))
            .replacingOccurrences(of: "%NOTE%", with: footnote(1, "The team confirmed the date."))
        XCTAssertEqual(SummaryDisplay.prepare(source), expected)
    }

    func testFiftyKilobytesOfProseAndStructuredMarkdownPrepareWithinHalfASecond() {
        let prose = "The team discussed the next launch, agreed on actions, and recorded the decision.\n\n"
        let structured = """
        Decision ![screen](/demo.png) and [plan][doc].

        | Item | Owner |
        | --- | --- |
        | Release | Sam |

        ~~~~swift
        let literal = "![x](y) [^1]"
        ```
        ~~~~


        """
        for paragraph in [prose, structured] {
            let count = 51_200 / paragraph.utf8.count + 1
            let source = String(repeating: paragraph, count: count) + "[doc]: /plan"
            XCTAssertGreaterThanOrEqual(source.utf8.count, 51_200)
            let start = ProcessInfo.processInfo.systemUptime
            let output = SummaryDisplay.prepare(source)
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            XCTAssertLessThan(elapsed, 0.5, "50 KB preparation took \(elapsed) s")
            if paragraph == prose {
                XCTAssertEqual(output, String(repeating: prose, count: count))
            } else {
                let expected = structured.replacingOccurrences(of: "Decision ![screen](/demo.png) and [plan][doc].", with: "Decision [screen](/demo.png) and [plan](/plan).")
                XCTAssertEqual(output, String(repeating: expected, count: count))
            }
        }
    }
    private func reference(_ number: Int) -> String { "%%since-summary-ref:\(number):since-summary%%" }
    private func footnote(_ number: Int, _ body: String, first: Bool = true, last: Bool = true, newline: String = "\n") -> String {
        "%%since-summary-notes%% \(number)" + (first ? " first" : "") + (last ? " last" : "") + newline + body + " \u{FFFC}" + newline + "%%since-summary-notes%%" + newline
    }
    private func image(_ caption: String, _ url: String) -> String {
        "%%since-summary-image%% " + Data(url.utf8).base64EncodedString() + "\n" + caption + "\n%%since-summary-image%%"
    }

}
