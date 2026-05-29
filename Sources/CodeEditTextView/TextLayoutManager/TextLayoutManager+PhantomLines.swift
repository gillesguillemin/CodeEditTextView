//
//  TextLayoutManager+PhantomLines.swift
//  CodeEditTextView
//
//  Phase 0 spike: parallel decoration storage for phantom lines.
//
//  Phantom lines are rendered lines that exist *outside* the buffer.
//  They are NOT in NSTextStorage; they do NOT participate in the
//  document's character-offset coordinate space; they cannot be
//  selected, copied, IME-composed, or found.
//
//  Rationale: Termos's pane-editor-aux design (see
//  `Termos/docs/plans/2026-05-28-pane-editor-aux-design.md`) needs
//  block-height non-buffer content for two features:
//   - Click-to-expand inline reveal of git-deleted lines (via aux's
//     overlay path — the overlay itself is a sibling NSView, but
//     when an aux switches to `.unifiedInline` mode, deleted hunks
//     render as phantom lines interleaved with the working copy).
//   - Asymmetric-hunk gap rendering in `.splitDiff` mode — when a
//     hunk has more lines on one side than the other, the deficit
//     side renders a phantom-line gap so wedge connectors between
//     the two paired editors can draw straight.
//
//  Track choice: parallel decoration storage (this file) interleaved
//  at layout time. The TextAttachmentManager track was investigated
//  and rejected (IMPL3-1, IMPL5 review) — its protocol is inline-
//  width-only with no height axis, and `TextAttachmentManager.add`
//  actively collapses the lines an attachment spans, which is the
//  opposite of what phantom lines need.
//
//  Critical invariant (per Phase 0 spike item 7 / IMPL5-1): the
//  parallel offset translation done by this storage to map document
//  offsets to y-positions MUST NOT propagate back into selection
//  ranges fed to `TextSelectionManager.setSelectedRange`. If it
//  does, undo of a real edit adjacent to a phantom region will land
//  the cursor at a phantom-translated offset, breaking redo
//  locality. Tests must explicitly cover this leak path.
//

import Foundation
import AppKit

// MARK: - PhantomLine

/// A single rendered line of content that exists outside the document
/// buffer, anchored to a document offset.
///
/// Phantom lines are inserted *between* real lines at a given document
/// offset. The offset is the location in `NSTextStorage` where the
/// phantom line is anchored — the phantom renders just before the
/// real line that begins at that offset.
public struct PhantomLine: Identifiable, Sendable {
    public let id: UUID
    /// Document offset (location in `NSTextStorage`) immediately
    /// after which this phantom line renders.
    public let anchorOffset: Int
    /// Pre-rendered content. Stored as `AttributedString` for
    /// font/color flexibility; layout draws this via Core Text.
    public let content: AttributedString
    /// Total height in points. If `nil`, the layout manager computes
    /// height from `content`'s typographic bounds (one-shot, cached).
    public let preferredHeight: CGFloat?

    public init(
        id: UUID = UUID(),
        anchorOffset: Int,
        content: AttributedString,
        preferredHeight: CGFloat? = nil
    ) {
        self.id = id
        self.anchorOffset = anchorOffset
        self.content = content
        self.preferredHeight = preferredHeight
    }
}

// MARK: - PhantomLineStorage

/// Sparse storage for phantom lines, keyed by anchor offset.
///
/// Multiple phantom lines may share an anchor offset (e.g. an N-line
/// deletion expanded inline). They are rendered in insertion order.
///
/// This class is the *parallel decoration storage* that Phase 0
/// commits to. It deliberately does not use `TextLineStorage<TextLine>`
/// because that storage is keyed by document offset and assumes a 1:1
/// map to `NSTextStorage` ranges — which phantom lines must NOT have.
public final class PhantomLineStorage {
    private var byAnchor: [Int: [PhantomLine]] = [:]
    private(set) var allIds: Set<UUID> = []

    public init() {}

    public var isEmpty: Bool { byAnchor.isEmpty }

    /// Total number of phantom lines across all anchors.
    public var count: Int {
        byAnchor.values.reduce(0) { $0 + $1.count }
    }

    /// All phantom lines anchored at `offset`, in insertion order.
    public func phantomLines(at offset: Int) -> [PhantomLine] {
        byAnchor[offset] ?? []
    }

    /// Total phantom-line height contributed at `offset` (sum across
    /// all lines anchored there). Used by `+Layout` to advance the
    /// y-cursor past the phantom block.
    ///
    /// Caller is responsible for resolving `preferredHeight == nil`
    /// to a concrete height before storing — this method does not
    /// recompute heights from `content`.
    public func totalHeight(at offset: Int) -> CGFloat {
        guard let lines = byAnchor[offset] else { return 0 }
        return lines.reduce(0) { $0 + ($1.preferredHeight ?? 0) }
    }

    /// Total phantom-line height at `offset`, resolving any line with a
    /// `nil` `preferredHeight` to `fallbackHeight`. This is the height
    /// the layout pass actually consumes (it resolves `nil` heights to
    /// the estimated line height), so it must be used by the layout
    /// equality checks too — otherwise phantom-bearing lines thrash
    /// full-relayout every pass.
    public func resolvedTotalHeight(at offset: Int, fallbackHeight: CGFloat) -> CGFloat {
        guard let lines = byAnchor[offset] else { return 0 }
        return lines.reduce(0) { $0 + ($1.preferredHeight ?? fallbackHeight) }
    }

    /// Inserts a phantom line at its anchor offset.
    /// - Returns: the line's id, useful for later removal.
    @discardableResult
    public func insert(_ line: PhantomLine) -> UUID {
        byAnchor[line.anchorOffset, default: []].append(line)
        allIds.insert(line.id)
        return line.id
    }

    /// Removes a phantom line by id. No-op if not present.
    public func remove(id: UUID) {
        guard allIds.remove(id) != nil else { return }
        for (anchor, lines) in byAnchor {
            if let idx = lines.firstIndex(where: { $0.id == id }) {
                var updated = lines
                updated.remove(at: idx)
                if updated.isEmpty {
                    byAnchor.removeValue(forKey: anchor)
                } else {
                    byAnchor[anchor] = updated
                }
                return
            }
        }
    }

    /// Removes all phantom lines anchored at `offset`.
    public func removeAll(at offset: Int) {
        guard let removed = byAnchor.removeValue(forKey: offset) else { return }
        for line in removed {
            allIds.remove(line.id)
        }
    }

    /// Removes every phantom line.
    public func removeAll() {
        byAnchor.removeAll()
        allIds.removeAll()
    }

    /// All anchor offsets with at least one phantom line, sorted
    /// ascending. Used by `+Layout` to interleave phantoms during
    /// iteration over `lineStorage`.
    public var sortedAnchors: [Int] {
        byAnchor.keys.sorted()
    }

    // MARK: Edit-tracking

    /// Adjusts anchor offsets in response to a buffer mutation.
    ///
    /// Mirrors the delta logic used by `TextAttachmentManager.textUpdated`:
    /// when text is inserted/deleted in the buffer, anchors at offsets
    /// at or after the edit's start shift by the edit's length delta.
    /// Anchors *inside* a deleted range are dropped entirely (the
    /// containing real line is gone — the phantom has no anchor).
    ///
    /// - Parameters:
    ///   - editRange: The range that was edited in the original buffer.
    ///   - delta: Positive for insertion, negative for deletion (i.e.
    ///            `replacementLength - editRange.length`).
    func textUpdated(editRange: NSRange, delta: Int) {
        var rebuilt: [Int: [PhantomLine]] = [:]
        var keptIds: Set<UUID> = []
        for (anchor, lines) in byAnchor {
            // Anchors strictly before the edit are unaffected.
            if anchor <= editRange.location {
                rebuilt[anchor] = lines
                keptIds.formUnion(lines.map(\.id))
                continue
            }
            // Anchors inside the deleted range are dropped.
            if anchor < editRange.location + editRange.length {
                continue
            }
            // Anchors at or after the edit's end shift by delta.
            let newAnchor = anchor + delta
            // Reconstruct the lines with the new anchor.
            let shifted = lines.map { line in
                PhantomLine(
                    id: line.id,
                    anchorOffset: newAnchor,
                    content: line.content,
                    preferredHeight: line.preferredHeight
                )
            }
            rebuilt[newAnchor, default: []].append(contentsOf: shifted)
            keptIds.formUnion(shifted.map(\.id))
        }
        byAnchor = rebuilt
        allIds = keptIds
    }
}

// MARK: - TextLayoutManager Public API

extension TextLayoutManager {
    /// Inserts a phantom line at a document offset.
    ///
    /// This is the primary public entry point for the phantom-line
    /// feature. The line renders during the next layout pass at its
    /// anchor offset, between the real lines on either side.
    ///
    /// - Parameters:
    ///   - line: The phantom line to insert.
    /// - Returns: The phantom line's id, useful for removal.
    @discardableResult
    public func insertPhantomLine(_ line: PhantomLine) -> UUID {
        let id = phantomLineStorage.insert(line)
        setNeedsLayout()
        return id
    }

    /// Removes a phantom line by id. No-op if not present.
    public func removePhantomLine(id: UUID) {
        guard phantomLineStorage.allIds.contains(id) else { return }
        phantomLineStorage.remove(id: id)
        setNeedsLayout()
    }

    /// Removes all phantom lines anchored at `offset`.
    public func removeAllPhantomLines(at offset: Int) {
        guard phantomLineStorage.phantomLines(at: offset).isEmpty == false else { return }
        phantomLineStorage.removeAll(at: offset)
        setNeedsLayout()
    }

    /// Removes every phantom line.
    public func removeAllPhantomLines() {
        guard !phantomLineStorage.isEmpty else { return }
        phantomLineStorage.removeAll()
        setNeedsLayout()
    }
}

// MARK: - Storage Property (stub)

// The actual storage instance lives on TextLayoutManager itself. To
// avoid touching the main TextLayoutManager.swift in this skeleton
// commit, the property is added in a follow-up step alongside the
// layout-pass interleaving. For the purposes of the spike skeleton
// this extension declares the API surface; Day 1's remaining work
// adds:
//   1. `package var phantomLineStorage = PhantomLineStorage()` on
//      TextLayoutManager itself.
//   2. The interleaving logic in `+Layout.swift` that draws phantom
//      lines between real lines and advances y-cursor by their
//      heights.
//   3. The `+Edits.swift` hook that calls
//      `phantomLineStorage.textUpdated(editRange:delta:)` after
//      every buffer mutation.
//
// Subsequent days handle: hit-testing (Day 1 item 3), selection
// (Day 1 item 2), copy/paste (Day 1 item 6), undo with offset-leak
// guard (Day 1 item 7), IME (Day 3), find (Day 3), VoiceOver (Day 4),
// asymmetric-hunk gap primitive (Day 5).
