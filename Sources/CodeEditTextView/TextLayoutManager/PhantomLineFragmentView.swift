//
//  PhantomLineFragmentView.swift
//  CodeEditTextView
//
//  Renders a single phantom line as a sibling NSView in the layout
//  view's hierarchy. Mirrors LineFragmentView's contract (isFlipped,
//  hit-test passthrough) so that mouse events on a phantom region
//  don't capture clicks intended for surrounding real text.
//

import AppKit

open class PhantomLineFragmentView: NSView {
    public private(set) var phantomID: UUID?
    private var attributedContent: AttributedString = AttributedString()

    open override var isFlipped: Bool { true }
    open override var isOpaque: Bool { false }

    /// Hit-test passthrough: clicks on phantom regions resolve to the
    /// nearest real line in the parent view's coordinate space, NOT
    /// to the phantom itself. This is critical for the Phase 0
    /// invariant that phantom content is non-selectable and not
    /// addressable by document offset.
    open override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    required public init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    open override func prepareForReuse() {
        super.prepareForReuse()
        phantomID = nil
        attributedContent = AttributedString()
    }

    public func setPhantom(_ phantom: PhantomLine) {
        self.phantomID = phantom.id
        self.attributedContent = phantom.content
        self.needsDisplay = true
    }

    open override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        let nsAttributed = NSAttributedString(attributedContent)
        guard nsAttributed.length > 0 else { return }

        // Fill the whole row with a background color if the content's first
        // run specifies one. Core Text's `CTLineDraw` does not paint
        // `.backgroundColor`, so the diff viewer relies on this to tint
        // deleted-line phantoms. Drawn before the glyphs so text sits on top.
        var bgRange = NSRange(location: 0, length: 0)
        if let background = nsAttributed.attribute(
            .backgroundColor, at: 0, effectiveRange: &bgRange
        ) as? NSColor,
           // `.cgColor` throws "-colorSpaceName not valid" for catalog/dynamic
           // NSColors (e.g. systemRed, quaternaryLabelColor) in a raw
           // CGContext — resolve to a concrete colorspace first.
           let resolved = background.usingColorSpace(.sRGB) {
            context.saveGState()
            context.setFillColor(resolved.cgColor)
            context.fill(bounds)
            context.restoreGState()
        }

        let typesetter = CTTypesetterCreateWithAttributedString(nsAttributed)
        let line = CTTypesetterCreateLine(typesetter, CFRangeMake(0, nsAttributed.length))

        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        CTLineGetTypographicBounds(line, &ascent, &descent, &leading)

        // Flip the context so text renders correctly inside an
        // isFlipped view.
        context.saveGState()
        context.textMatrix = .identity
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.textPosition = CGPoint(x: 0, y: descent)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}
