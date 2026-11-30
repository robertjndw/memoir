import Foundation
import Testing
@testable import Memoir

struct SpeakerNameChoiceTests {
    private let names = ["Priya Raman", "Sam Okafor", "Jonas Weber"]

    private func rows(typed: String? = nil, offersMe: Bool = false) -> [SpeakerNameRow] {
        (typed.map { [SpeakerNameRow.typed($0)] } ?? []) + names.map(SpeakerNameRow.name) + (offersMe ? [.me] : [])
    }

    // MARK: - Guess

    @Test func guessesTheClueForAnUnnamedSpeaker() {
        let clue = SpeakerNameClue(name: "Priya Raman", reason: .addressed)
        #expect(SpeakerNameChoice.guess(name: nil, clue: clue, speakerNames: [:]) == "Priya Raman")
        #expect(SpeakerNameChoice.guess(name: "", clue: clue, speakerNames: [:]) == "Priya Raman")
        #expect(SpeakerNameChoice.guess(name: nil, clue: nil, speakerNames: [:]) == nil)
    }

    @Test func neverGuessesOverANameOrANameAlreadyTaken() {
        let clue = SpeakerNameClue(name: "Priya Raman", reason: .introduced)
        #expect(SpeakerNameChoice.guess(name: "Maya Chen", clue: clue, speakerNames: [:]) == nil)
        #expect(SpeakerNameChoice.guess(name: nil, clue: clue, speakerNames: [2: "priya raman"]) == nil)
    }

    // MARK: - Matching

    @Test func matchesTheStartOfTheNameOrOfAnyWord() {
        #expect(SpeakerNameChoice.isStrongMatch("Priya Raman", for: "Pri"))
        #expect(SpeakerNameChoice.isStrongMatch("Priya Raman", for: "ram"))
        #expect(SpeakerNameChoice.isStrongMatch("Priya Raman", for: "priya r"))
        #expect(SpeakerNameChoice.isStrongMatch("Zoë Martin-Lopez", for: "zoe"))
        #expect(SpeakerNameChoice.isStrongMatch("Zoë Martin-Lopez", for: "lop"))
        #expect(!SpeakerNameChoice.isStrongMatch("Priya Raman", for: "iya"))
        #expect(!SpeakerNameChoice.isStrongMatch("Priya Raman", for: " "))
    }

    // MARK: - Typed row

    @Test func offersTheTypedTextUnlessItIsAlreadyASuggestion() {
        #expect(SpeakerNameChoice.typedName("Sam ", among: names) == "Sam")
        #expect(SpeakerNameChoice.typedName("sam okafor", among: names) == nil)
        #expect(SpeakerNameChoice.typedName("  ", among: names) == nil)
        // Nothing to tell it apart from, so Return simply takes the text.
        #expect(SpeakerNameChoice.typedName("Sam", among: []) == nil)
    }

    // MARK: - Default

    @Test func typingPicksTheFirstNameThatStartsWithIt() {
        #expect(SpeakerNameChoice.defaultRow(in: rows(typed: "Pri"), typed: "Pri", guess: nil) == .name("Priya Raman"))
        #expect(SpeakerNameChoice.defaultRow(in: rows(typed: "Sam"), typed: "Sam", guess: nil) == .name("Sam Okafor"))
    }

    @Test func typingWithoutAGoodMatchKeepsTheTypedText() {
        #expect(SpeakerNameChoice.defaultRow(in: rows(typed: "Ama"), typed: "Ama", guess: nil) == .typed("Ama"))
        #expect(SpeakerNameChoice.defaultRow(in: [], typed: "Ama", guess: nil) == nil)
    }

    @Test func anEmptiedFieldPicksNothing() {
        #expect(SpeakerNameChoice.defaultRow(in: rows(), typed: "", guess: "Priya Raman") == nil)
    }

    @Test func beforeTypingTheGuessIsPicked() {
        #expect(SpeakerNameChoice.defaultRow(in: rows(offersMe: true), typed: nil, guess: "Priya Raman") == .name("Priya Raman"))
        #expect(SpeakerNameChoice.defaultRow(in: rows(offersMe: true), typed: nil, guess: nil) == nil)
        #expect(SpeakerNameChoice.defaultRow(in: rows(), typed: nil, guess: "Maya Chen") == nil)
    }

    // MARK: - Highlight

    @Test func arrowsMoveThroughTheRowsAndUpPastTheTopReturnsToTheField() {
        let rows = rows(typed: "Sam")
        let fallback = SpeakerNameRow.name("Sam Okafor")
        var highlight = SpeakerNameChoice.Highlight()
        #expect(highlight.row(in: rows, default: fallback) == fallback)

        highlight.move(by: -1, in: rows, default: fallback)
        #expect(highlight.row(in: rows, default: fallback) == .name("Priya Raman"))
        highlight.move(by: -1, in: rows, default: fallback)
        #expect(highlight.row(in: rows, default: fallback) == .typed("Sam"))
        highlight.move(by: -1, in: rows, default: fallback)
        #expect(highlight.row(in: rows, default: fallback) == nil)
        highlight.move(by: -1, in: rows, default: fallback)
        #expect(highlight.row(in: rows, default: fallback) == nil)
        highlight.move(by: 1, in: rows, default: fallback)
        #expect(highlight.row(in: rows, default: fallback) == .typed("Sam"))
    }

    @Test func downStopsAtTheLastRow() {
        let rows = rows(offersMe: true)
        var highlight = SpeakerNameChoice.Highlight()
        for _ in 0..<10 { highlight.move(by: 1, in: rows, default: nil) }
        #expect(highlight.row(in: rows, default: nil) == .me)
    }

    @Test func downFromNothingHighlightsTheFirstRow() {
        let rows = rows()
        var highlight = SpeakerNameChoice.Highlight()
        highlight.move(by: 1, in: rows, default: nil)
        #expect(highlight.row(in: rows, default: nil) == .name("Priya Raman"))
    }

    @Test func aChosenRowThatDisappearsFallsBackToTheDefault() {
        var highlight = SpeakerNameChoice.Highlight()
        highlight.move(by: 1, in: rows(offersMe: true), default: nil)
        #expect(highlight.row(in: [.name("Jonas Weber")], default: .name("Jonas Weber")) == .name("Jonas Weber"))
    }

    @Test func typingStartsOverFromTheDefault() {
        let rows = rows()
        var highlight = SpeakerNameChoice.Highlight()
        highlight.move(by: 2, in: rows, default: nil)
        #expect(highlight.row(in: rows, default: nil) == .name("Sam Okafor"))
        highlight.reset()
        #expect(highlight.row(in: rows, default: .name("Jonas Weber")) == .name("Jonas Weber"))
    }

    @Test func movingWithoutRowsDoesNothing() {
        var highlight = SpeakerNameChoice.Highlight()
        highlight.move(by: -1, in: [], default: nil)
        #expect(highlight.row(in: [.name("Jonas Weber")], default: .name("Jonas Weber")) == .name("Jonas Weber"))
    }
}
