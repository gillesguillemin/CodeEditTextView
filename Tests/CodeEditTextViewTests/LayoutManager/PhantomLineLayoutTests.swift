import Testing
import AppKit
@testable import CodeEditTextView

/// Phase 0 phantom-line layout tests.
///
/// Phantom lines are non-buffer rendered rows interleaved between real
/// lines. The Termos diff viewer uses them for inline deleted-line
/// reveal and split-diff alignment gaps. These tests lock down the two
/// load-bearing properties:
///   1. Phantom height is baked into the line-height sum-tree, so the
///      scrollbar/content-height and every line below shift correctly.
///   2. Phantoms NEVER touch the document offset-space — selection and
///      line ranges are identical with or without a phantom present.
@Suite
@MainActor
struct PhantomLineLayoutTests {
    let textView: TextView
    let textStorage: NSTextStorage
    let layoutManager: TextLayoutManager

    // Document "A\nB\nC\nD": line offsets are 0, 2, 4, 6.
    static let lineCOffset = 4

    init() throws {
        textView = TextView(string: "A\nB\nC\nD")
        textView.frame = NSRect(x: 0, y: 0, width: 1000, height: 1000)
        textView.updateFrameIfNeeded()
        textStorage = textView.textStorage
        layoutManager = try #require(textView.layoutManager)
        layoutManager.layoutLines(in: NSRect(x: 0, y: 0, width: 1000, height: 1000))
    }

    private func layout() {
        layoutManager.layoutLines(in: NSRect(x: 0, y: 0, width: 1000, height: 1000))
    }

    private func makePhantom(at offset: Int, height: CGFloat) -> PhantomLine {
        PhantomLine(anchorOffset: offset, content: AttributedString("deleted"), preferredHeight: height)
    }

    // MARK: - Height baking

    @Test
    func insertingPhantomGrowsDocumentHeightByItsHeight() throws {
        let h0 = layoutManager.lineStorage.height
        layoutManager.insertPhantomLine(makePhantom(at: Self.lineCOffset, height: 20))
        layout()
        #expect(layoutManager.lineStorage.height == h0 + 20)
    }

    @Test
    func phantomShiftsFollowingLinesDown() throws {
        let cY0 = try #require(layoutManager.lineStorage.getLine(atOffset: Self.lineCOffset)).yPos
        let dY0 = try #require(layoutManager.lineStorage.getLine(atOffset: 6)).yPos

        layoutManager.insertPhantomLine(makePhantom(at: Self.lineCOffset, height: 20))
        layout()

        let cY1 = try #require(layoutManager.lineStorage.getLine(atOffset: Self.lineCOffset)).yPos
        let dY1 = try #require(layoutManager.lineStorage.getLine(atOffset: 6)).yPos
        // The phantom is baked into line C's rect (it draws in the band above
        // C's text), so C's top (yPos) is unchanged but C is 20pt taller —
        // every line below shifts down by exactly the phantom height.
        #expect(cY1 == cY0)
        #expect(dY1 == dY0 + 20)
    }

    @Test
    func removingPhantomRestoresHeight() throws {
        let h0 = layoutManager.lineStorage.height
        let id = layoutManager.insertPhantomLine(makePhantom(at: Self.lineCOffset, height: 20))
        layout()
        #expect(layoutManager.lineStorage.height == h0 + 20)

        layoutManager.removePhantomLine(id: id)
        layout()
        #expect(layoutManager.lineStorage.height == h0)
    }

    @Test
    func multiplePhantomsAtSameAnchorStackHeights() throws {
        let h0 = layoutManager.lineStorage.height
        layoutManager.insertPhantomLine(makePhantom(at: Self.lineCOffset, height: 12))
        layoutManager.insertPhantomLine(makePhantom(at: Self.lineCOffset, height: 13))
        layoutManager.insertPhantomLine(makePhantom(at: Self.lineCOffset, height: 15))
        layout()
        #expect(layoutManager.lineStorage.height == h0 + 40)
    }

    @Test
    func repeatedLayoutPassesAreStable() throws {
        layoutManager.insertPhantomLine(makePhantom(at: Self.lineCOffset, height: 20))
        layout()
        let h1 = layoutManager.lineStorage.height
        // Re-laying out without changes must not keep accumulating height
        // (regression guard for the `lineNotEntirelyLaidOut` thrash fix).
        layout()
        layout()
        #expect(layoutManager.lineStorage.height == h1)
    }

    // MARK: - End-of-document anchors

    @Test
    func eofPhantomOnNewlineTerminatedDocRendersExactlyOnce() throws {
        // "A\nB\n" lays out a trailing empty line at offset == length. A
        // phantom anchored at textStorage.length must bake its height exactly
        // once (not vanish, not double via the penultimate line's max == len).
        textStorage.mutableString.setString("A\nB\n")
        layout()
        let h0 = layoutManager.lineStorage.height
        layoutManager.insertPhantomLine(PhantomLine(
            anchorOffset: textStorage.length,
            content: AttributedString("deleted-at-eof"),
            preferredHeight: 20
        ))
        layout()
        #expect(layoutManager.lineStorage.height == h0 + 20)
        // Stable across repeated passes (no per-pass re-accumulation).
        layout()
        #expect(layoutManager.lineStorage.height == h0 + 20)
    }

    @Test
    func eofPhantomOnNonTerminatedDocRendersExactlyOnce() throws {
        textStorage.mutableString.setString("A\nB") // no trailing newline
        layout()
        let h0 = layoutManager.lineStorage.height
        layoutManager.insertPhantomLine(PhantomLine(
            anchorOffset: textStorage.length,
            content: AttributedString("deleted-at-eof"),
            preferredHeight: 20
        ))
        layout()
        #expect(layoutManager.lineStorage.height == h0 + 20)
    }

    @Test
    func eofPhantomOnEmptyDocRendersOnce() throws {
        textStorage.mutableString.setString("")
        layout()
        let h0 = layoutManager.lineStorage.height
        layoutManager.insertPhantomLine(PhantomLine(
            anchorOffset: 0,
            content: AttributedString("only"),
            preferredHeight: 20
        ))
        layout()
        #expect(layoutManager.lineStorage.height == h0 + 20)
    }

    // MARK: - Offset-space invariant

    @Test
    func phantomDoesNotChangeDocumentLineRanges() throws {
        let before = Array(layoutManager.lineStorage.linesInRange(textView.documentRange)).map(\.range)
        layoutManager.insertPhantomLine(makePhantom(at: Self.lineCOffset, height: 20))
        layout()
        let after = Array(layoutManager.lineStorage.linesInRange(textView.documentRange)).map(\.range)
        #expect(before == after)
    }

    @Test
    func phantomDoesNotShiftSelectionOffsets() throws {
        textView.selectionManager.setSelectedRange(NSRange(location: 6, length: 1)) // line "D"
        let before = textView.selectionManager.textSelections.map(\.range)

        layoutManager.insertPhantomLine(makePhantom(at: Self.lineCOffset, height: 20))
        layout()

        let after = textView.selectionManager.textSelections.map(\.range)
        // The selection lives in pure document-offset space; a phantom adds
        // visual height only and must never translate offsets.
        #expect(before == after)
    }
}

/// Storage-level tests for `PhantomLineStorage` independent of layout.
@Suite
struct PhantomLineStorageTests {
    private func phantom(at offset: Int, _ tag: String = "x") -> PhantomLine {
        PhantomLine(anchorOffset: offset, content: AttributedString(tag), preferredHeight: 10)
    }

    @Test
    func insertAndQueryByAnchorPreservesInsertionOrder() {
        let storage = PhantomLineStorage()
        storage.insert(phantom(at: 4, "a"))
        storage.insert(phantom(at: 4, "b"))
        storage.insert(phantom(at: 4, "c"))
        let lines = storage.phantomLines(at: 4)
        #expect(lines.count == 3)
        #expect(lines.map { String($0.content.characters) } == ["a", "b", "c"])
        #expect(storage.count == 3)
    }

    @Test
    func removeByIdDropsOnlyThatLine() {
        let storage = PhantomLineStorage()
        let id = storage.insert(phantom(at: 4, "a"))
        storage.insert(phantom(at: 4, "b"))
        storage.remove(id: id)
        #expect(storage.phantomLines(at: 4).map { String($0.content.characters) } == ["b"])
    }

    @Test
    func textUpdatedShiftsAnchorsAfterEdit() {
        let storage = PhantomLineStorage()
        storage.insert(phantom(at: 10))
        // Insert 3 chars at offset 4 -> anchor at 10 shifts to 13.
        storage.textUpdated(editRange: NSRange(location: 4, length: 0), delta: 3)
        #expect(storage.phantomLines(at: 10).isEmpty)
        #expect(storage.phantomLines(at: 13).count == 1)
    }

    @Test
    func textUpdatedLeavesEarlierAnchorsUntouched() {
        let storage = PhantomLineStorage()
        storage.insert(phantom(at: 2))
        storage.textUpdated(editRange: NSRange(location: 10, length: 0), delta: 5)
        #expect(storage.phantomLines(at: 2).count == 1)
    }

    @Test
    func textUpdatedDropsAnchorsInsideDeletedRange() {
        let storage = PhantomLineStorage()
        storage.insert(phantom(at: 7))
        // Delete chars [5, 10) -> anchor at 7 is inside the deletion, dropped.
        storage.textUpdated(editRange: NSRange(location: 5, length: 5), delta: -5)
        #expect(storage.isEmpty)
    }

    @Test
    func resolvedTotalHeightUsesFallbackForNilHeights() {
        let storage = PhantomLineStorage()
        storage.insert(PhantomLine(anchorOffset: 4, content: AttributedString("a"), preferredHeight: nil))
        storage.insert(PhantomLine(anchorOffset: 4, content: AttributedString("b"), preferredHeight: 12))
        #expect(storage.resolvedTotalHeight(at: 4, fallbackHeight: 10) == 22)
        #expect(storage.totalHeight(at: 4) == 12) // nil treated as 0
    }
}
