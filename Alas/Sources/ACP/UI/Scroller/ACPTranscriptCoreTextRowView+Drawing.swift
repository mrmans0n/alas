import AppKit
import CoreText

extension ACPTranscriptCoreTextRowView {
    // MARK: - Layout

    /// Something to draw, positioned in view coordinates.
    enum Item {
        case fill(CGRect, NSColor, cornerRadius: CGFloat)
        /// A one-line label; `origin` is its baseline start.
        case text(CTLine, origin: CGPoint)
        case symbol(CGImage, CGRect)
        /// Markdown lines and backgrounds, offset by `origin`; `ascents` parallels its lines.
        case markdown(ACPTranscriptMarkdownLayout, origin: CGPoint, ascents: [CGFloat])
        case bubble(CGRect)
    }

    struct Layout {
        let width: CGFloat
        let height: CGFloat
        let column: CGRect
        /// Where the "…" menu's lane starts: the column's edge, or the breakout
        /// width's in an agent row, whose code and tables run that far.
        var actionsEdge: CGFloat
        /// What is left beside the widest content any row can have.
        let trailingGutter: CGFloat
        let items: [Item]
        /// The header line a click expands or collapses, for rows that have one.
        var toggleRect: CGRect?
        /// The "Reported changes" control under a user bubble.
        var reportedChangesRect: CGRect?
    }

    func layout(forWidth width: CGFloat) -> Layout {
        if let cachedLayout, cachedLayout.width == width { return cachedLayout }
        let layout = makeLayout(width: width)
        cachedLayout = layout
        refreshTextElement(from: layout)
        return layout
    }

    private func makeLayout(width: CGFloat) -> Layout {
        let columns = ACPChatLayout.transcriptColumns(rowWidth: width, readingMax: contentMaxWidth)
        let column = CGRect(x: columns.minX, y: 0, width: columns.readingWidth, height: 0)
        let trailingGutter = width - columns.breakoutMaxX
        guard let content, let palette, let theme else {
            return Layout(width: width, height: 0, column: column, actionsEdge: column.maxX, trailingGutter: trailingGutter, items: [])
        }
        var builder = LayoutBuilder(x: column.minX, maxX: column.maxX, palette: palette, symbols: symbols, scale: scale)
        var reportedChangesRect: CGRect?
        if inToolCallGroup {
            builder.x += Self.groupMemberIndent
            builder.addLane()
        }
        switch content {
        case .agent(let markdown, let commentary):
            if commentary {
                builder.addLane()
                builder.addNarrationHeader(symbol: .leading, label: "Working…")
                builder.y += Self.narrationHeaderSpacing
            }
            builder.addMarkdown(
                markdown, width: builder.maxX - builder.x, wideWidth: columns.breakoutMaxX - builder.x, theme: theme, typography: typography
            )
        case .thought(let label):
            builder.addLane()
            builder.addNarrationHeader(symbol: .leading, label: label)
        case .toolCall(let presentation, let target, let duration, let timestamp, _):
            builder.addToolCall(
                target: target, duration: duration, timestamp: isHovering ? timestamp : nil, label: presentation.label
            )
        case .toolGroupHeader(let label, _, _, let failure):
            builder.addGroupHeader(label: label, failure: failure)
        case .user(let markdown, let reportedChanges):
            builder.addUserBubble(markdown, contentMaxWidth: contentMaxWidth, theme: theme, typography: typography)
            reportedChangesRect = reportedChanges.map { builder.addReportedChanges(title: $0) }
        }
        var layout = builder.finish(width: width, column: column, trailingGutter: trailingGutter)
        if case .agent = content { layout.actionsEdge = columns.breakoutMaxX }
        layout.reportedChangesRect = reportedChangesRect
        switch content {
        case .thought, .toolCall, .toolGroupHeader:
            // These rows are their header line, so the whole column width
            // and height is the click target.
            layout.toggleRect = CGRect(x: column.minX, y: 0, width: column.width, height: layout.height)
        case .agent, .user:
            break
        }
        return layout
    }

    /// Accumulates items left to right and top to bottom from `x`/`y`.
    @MainActor
    private struct LayoutBuilder {
        var x: CGFloat
        let maxX: CGFloat
        let palette: Palette
        let symbols: [SymbolRole: Symbol]
        let scale: DesignScale
        var y: CGFloat = 0
        var items: [Item] = []
        var lanes: [CGFloat] = []

        typealias V = ACPTranscriptCoreTextRowView

        mutating func addLane() {
            lanes.append(x)
            x += V.laneBarWidth + V.laneSpacing
        }

        /// Icon and label, as the narration rows' header `HStack(spacing: 7)`.
        mutating func addNarrationHeader(symbol role: SymbolRole, label: String) {
            let font = scale.metaNSFont
            let symbol = symbols[role]
            let height = max(V.lineHeight(font), symbol?.size.height ?? 0)
            var cursor = x
            if let symbol {
                place(symbol, x: cursor, rowTop: y, rowHeight: height)
                cursor += symbol.size.width + V.narrationIconSpacing
            }
            let line = V.line(label, font: font, color: palette.fgDim, maxWidth: maxX - cursor, truncation: .end)
            addText(line, x: cursor, rowTop: y, rowHeight: height)
            y += height
        }

        mutating func addMarkdown(_ source: String, width: CGFloat, wideWidth: CGFloat, theme: Theme, typography: ACPChatTypography) {
            guard let markdown = ACPTranscriptMarkdownLayout.make(
                source: source, width: width, wideWidth: wideWidth, theme: theme, typography: typography, scale: scale
            )
            else { return }
            items.append(.markdown(markdown, origin: CGPoint(x: x, y: y), ascents: V.ascents(of: markdown)))
            y += markdown.height
        }

        /// The collapsed `ACPToolCallCard` header: icon, label, target chip,
        /// spacer, duration, failure mark, chevron.
        mutating func addToolCall(target: String?, duration: String?, timestamp: String?, label: String) {
            let labelFont = scale.metaNSFont
            let targetFont = scale.meta.monospacedNSFont()
            let durationFont = scale.caption.monospacedNSFont()
            let chipHeight = V.lineHeight(targetFont) + 2 * V.toolTargetVerticalPadding
            let symbolHeights = [SymbolRole.leading, .status, .chevron].compactMap { symbols[$0]?.size.height }
            let height = ([V.lineHeight(labelFont), chipHeight] + symbolHeights).max() ?? 0
            let top = y + V.toolVerticalPadding

            // Trailing items, right to left.
            var trailing = maxX
            if let chevron = symbols[.chevron] {
                trailing -= chevron.size.width
                place(chevron, x: trailing, rowTop: top, rowHeight: height)
                trailing -= V.toolSpacing
            }
            if let status = symbols[.status] {
                trailing -= status.size.width
                place(status, x: trailing, rowTop: top, rowHeight: height)
                trailing -= V.toolSpacing
            }
            if let duration {
                let line = V.line(duration, font: durationFont, color: palette.fgFaint)
                trailing -= V.width(of: line)
                addText(line, x: trailing, rowTop: top, rowHeight: height)
                trailing -= V.toolSpacing
            }
            if let timestamp {
                let line = V.line(timestamp, font: durationFont, color: palette.fgFaint)
                trailing -= V.width(of: line)
                addText(line, x: trailing, rowTop: top, rowHeight: height)
                trailing -= V.toolSpacing
            }
            trailing += V.toolSpacing - V.toolSpacerMinLength

            var cursor = x
            if let icon = symbols[.leading] {
                place(icon, x: cursor + (V.iconFrameWidth - icon.size.width) / 2, rowTop: top, rowHeight: height)
            }
            cursor += V.iconFrameWidth + V.toolSpacing
            let labelLine = V.line(label, font: labelFont, color: palette.fgDim, maxWidth: trailing - cursor, truncation: .end)
            addText(labelLine, x: cursor, rowTop: top, rowHeight: height)
            cursor += V.width(of: labelLine) + V.toolSpacing
            let targetWidth = trailing - cursor - 2 * V.toolTargetHorizontalPadding
            if let target, targetWidth > 0 {
                let line = V.line(target, font: targetFont, color: palette.fgDim, maxWidth: targetWidth, truncation: .middle)
                let chip = CGRect(
                    x: cursor, y: top + (height - chipHeight) / 2,
                    width: V.width(of: line) + 2 * V.toolTargetHorizontalPadding, height: chipHeight
                )
                items.append(.fill(chip, palette.bg2, cornerRadius: scale.radius.small))
                addText(line, x: cursor + V.toolTargetHorizontalPadding, rowTop: top, rowHeight: height)
            }
            y = top + height + V.toolVerticalPadding
        }

        /// `ACPToolCallGroupHeaderRow`'s toggle: icon in a 16pt frame, label, chevron.
        /// `failure`, the end of `label`, follows in the failure colour after a small glyph.
        /// The rest is `fg-muted`, a step above the tool rows, so it holds up beside the red.
        mutating func addGroupHeader(label: String, failure: String?) {
            let font = scale.metaNSFont
            let symbolHeights = [SymbolRole.leading, .chevron].compactMap { symbols[$0]?.size.height }
            let height = ([V.lineHeight(font)] + symbolHeights).max() ?? 0
            var cursor = x
            if let icon = symbols[.leading] {
                place(icon, x: cursor + (V.iconFrameWidth - icon.size.width) / 2, rowTop: y, rowHeight: height)
            }
            cursor += V.iconFrameWidth + V.groupHeaderSpacing
            let chevron = symbols[.chevron]
            let chevronSpace = chevron.map { $0.size.width + V.groupHeaderSpacing } ?? 0
            var failureSpace: CGFloat = 0
            var failureLine: CTLine?
            let glyph = failure == nil ? nil : symbols[.status]
            if let failure {
                // Truncated too, so a narrow row never pushes the chevron past `maxX`.
                let glyphSpace = glyph.map { $0.size.width + V.failureGlyphSpacing } ?? 0
                let line = V.line(
                    failure, font: font, color: palette.del,
                    maxWidth: maxX - cursor - chevronSpace - glyphSpace, truncation: .end
                )
                failureLine = line
                failureSpace = V.width(of: line) + glyphSpace
            }
            let before = failure.map { String(label.dropLast($0.count)) } ?? label
            let line = V.line(before, font: font, color: palette.fgMuted, maxWidth: maxX - cursor - chevronSpace - failureSpace, truncation: .end)
            addText(line, x: cursor, rowTop: y, rowHeight: height)
            cursor += V.width(of: line)
            if let glyph {
                place(glyph, x: cursor, rowTop: y, rowHeight: height)
                cursor += glyph.size.width + V.failureGlyphSpacing
            }
            if let failureLine {
                addText(failureLine, x: cursor, rowTop: y, rowHeight: height)
                cursor += V.width(of: failureLine)
            }
            cursor += V.groupHeaderSpacing
            if let chevron { place(chevron, x: cursor, rowTop: y, rowHeight: height) }
            y += height
        }

        /// The bubble hugs its text up to three quarters of the column, as
        /// `UserMessageRow` frames it, leaving at least its leading spacer.
        mutating func addUserBubble(_ source: String, contentMaxWidth: CGFloat, theme: Theme, typography: ACPChatTypography) {
            let maxBubble = max(0, min(contentMaxWidth * V.bubbleMaxWidthFraction, maxX - x - V.bubbleLeadingMinSpace))
            let textWidth = max(1, maxBubble - 2 * V.bubbleHorizontalPadding)
            var markdown = ACPTranscriptMarkdownLayout.make(source: source, width: textWidth, theme: theme, typography: typography, scale: scale)
            let used = markdown.map(V.usedWidth(of:)) ?? 0
            // Refit a short prompt to the bubble, so hit testing, selection and
            // the accessibility frame end where the bubble does. Every line fits
            // `used`, so the breaks and height are the same.
            if let wide = markdown, ceil(used) < textWidth,
               let fitted = ACPTranscriptMarkdownLayout.make(source: source, width: ceil(used), theme: theme, typography: typography, scale: scale),
               fitted.height == wide.height {
                markdown = fitted
            }
            let bubbleWidth = min(maxBubble, ceil(used) + 2 * V.bubbleHorizontalPadding)
            let bubble = CGRect(
                x: maxX - bubbleWidth, y: y, width: bubbleWidth,
                height: (markdown?.height ?? 0) + 2 * V.bubbleVerticalPadding
            )
            items.append(.bubble(bubble))
            if let markdown {
                let origin = CGPoint(x: bubble.minX + V.bubbleHorizontalPadding, y: bubble.minY + V.bubbleVerticalPadding)
                items.append(.markdown(markdown, origin: origin, ascents: V.ascents(of: markdown)))
            }
            y = bubble.maxY
        }

        /// A small chip at the bubble's trailing edge, as `ACPReportedChangesButton`.
        mutating func addReportedChanges(title: String) -> CGRect {
            let font = scale.metaNSFont
            let padding = V.toolTargetHorizontalPadding
            let line = V.line(title, font: font, color: palette.fgFaint, maxWidth: maxX - x - 2 * padding, truncation: .end)
            let textHeight = V.lineHeight(font)
            let top = y + V.reportedChangesTopSpacing
            let width = ceil(V.width(of: line)) + 2 * padding
            let chip = CGRect(x: maxX - width, y: top, width: width, height: textHeight + 2 * V.toolTargetVerticalPadding)
            items.append(.fill(chip, palette.bg2, cornerRadius: scale.radius.small))
            addText(line, x: chip.minX + padding, rowTop: chip.minY + V.toolTargetVerticalPadding, rowHeight: textHeight)
            y = chip.maxY
            return chip
        }

        mutating func place(_ symbol: Symbol, x: CGFloat, rowTop: CGFloat, rowHeight: CGFloat) {
            let rect = CGRect(x: x, y: rowTop + (rowHeight - symbol.size.height) / 2, width: symbol.size.width, height: symbol.size.height)
            items.append(.symbol(symbol.image, rect))
        }

        /// Centers the line's glyph box in the row, as an `HStack` does.
        mutating func addText(_ line: CTLine, x: CGFloat, rowTop: CGFloat, rowHeight: CGFloat) {
            var ascent: CGFloat = 0, descent: CGFloat = 0
            _ = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            items.append(.text(line, origin: CGPoint(x: x, y: rowTop + (rowHeight + ascent - descent) / 2)))
        }

        func finish(width: CGFloat, column: CGRect, trailingGutter: CGFloat) -> Layout {
            let height = ceil(y)
            let lanes = lanes.map { lane -> Item in
                .fill(CGRect(
                    x: lane, y: V.laneBarVerticalPadding,
                    width: V.laneBarWidth, height: max(0, height - 2 * V.laneBarVerticalPadding)
                ), palette.bg4, cornerRadius: 0) // design-literal: a lane is a plain rule
            }
            return Layout(
                width: width, height: height, column: column, actionsEdge: column.maxX, trailingGutter: trailingGutter,
                items: lanes + items
            )
        }
    }

    // MARK: - Text helpers

    private static func lineHeight(_ font: NSFont) -> CGFloat {
        font.ascender - font.descender + font.leading
    }

    private static func line(
        _ string: String, font: NSFont, color: NSColor, maxWidth: CGFloat? = nil, truncation: CTLineTruncationType = .end
    ) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
        guard let maxWidth, width(of: line) > maxWidth else { return line }
        let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
        // Nil when not even the ellipsis fits; then nothing is drawn rather than too much.
        return CTLineCreateTruncatedLine(line, Double(max(0, maxWidth)), truncation, ellipsis)
            ?? CTLineCreateWithAttributedString(NSAttributedString(string: "", attributes: attributes))
    }

    private static func width(of line: CTLine) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private static func ascents(of markdown: ACPTranscriptMarkdownLayout) -> [CGFloat] {
        markdown.lines.map { line in
            var ascent: CGFloat = 0
            _ = CTLineGetTypographicBounds(line.line, &ascent, nil, nil)
            return ascent
        }
    }

    /// How wide the markdown actually draws: its widest line, background, or
    /// table, which fills the width it is given as the SwiftUI table does.
    private static func usedWidth(of markdown: ACPTranscriptMarkdownLayout) -> CGFloat {
        let lines = markdown.lines.map { $0.origin.x + width(of: $0.line) }
        let backgrounds = markdown.backgrounds.map(\.rect.maxX)
        return (lines + backgrounds + markdown.tables.map(\.rect.maxX)).max() ?? 0
    }

    // MARK: - Symbols

    enum SymbolRole: Hashable {
        case leading, status, chevron
    }

    struct Symbol {
        let image: CGImage
        let size: CGSize
    }

    static func renderSymbols(for content: Content, palette: Palette, scale: DesignScale) -> [SymbolRole: Symbol] {
        var specs: [SymbolRole: (name: String, size: CGFloat, weight: NSFont.Weight, color: NSColor)] = [:]
        switch content {
        case .agent(_, let commentary):
            if commentary { specs[.leading] = ("hammer", scale.meta.size, .regular, palette.fgFaint) }
        case .thought:
            specs[.leading] = ("brain", scale.meta.size, .regular, palette.fgFaint)
        case .toolCall(let presentation, _, _, _, let failed):
            specs[.leading] = (presentation.iconSystemName, scale.meta.size, .regular, palette.fgFaint)
            if failed { specs[.status] = ("xmark", scale.glyph.size, .bold, palette.del) }
            specs[.chevron] = ("chevron.down", scale.glyph.size, .regular, palette.fgFaint)
        case .toolGroupHeader(_, let iconSystemName, let expanded, let failure):
            specs[.leading] = (iconSystemName, scale.meta.size, .regular, palette.fgFaint)
            if failure != nil { specs[.status] = ("xmark", scale.glyph.size, .bold, palette.del) }
            specs[.chevron] = (expanded ? "chevron.down" : "chevron.right", scale.glyph.size, .regular, palette.fgFaint)
        case .user:
            break
        }
        return specs.compactMapValues { renderSymbol($0.name, pointSize: $0.size, weight: $0.weight, color: $0.color) }
    }

    private struct SymbolKey: Hashable {
        let name: String
        let pointSize: CGFloat
        let weight: NSFont.Weight
        let color: NSColor
    }

    /// Rows draw a few icons in a few theme colours, so each is rendered once.
    /// Emptied when themes and sizes have piled up.
    private static var renderedSymbols: [SymbolKey: Symbol] = [:]

    /// A symbol drawn into a bitmap tinted `color`.
    private static func renderSymbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight, color: NSColor) -> Symbol? {
        let key = SymbolKey(name: name, pointSize: pointSize, weight: weight, color: color)
        if let symbol = renderedSymbols[key] { return symbol }
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)),
            let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let size = image.size
        guard size.width > 0, size.height > 0, let context = CGContext(
            data: nil, width: Int(ceil(size.width * symbolScale)), height: Int(ceil(size.height * symbolScale)),
            bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.scaleBy(x: symbolScale, y: symbolScale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        context.setBlendMode(.sourceIn)
        context.setFillColor(color.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        guard let symbol = context.makeImage().map({ Symbol(image: $0, size: size) }) else { return nil }
        if renderedSymbols.count >= 256 { renderedSymbols.removeAll() }
        renderedSymbols[key] = symbol
        return symbol
    }

    // MARK: - Palette

    /// Theme colors resolved once per configure.
    @MainActor
    struct Palette {
        let fgFaint: NSColor
        let fgDim: NSColor
        let fgMuted: NSColor
        let bg2: NSColor
        let bg4: NSColor
        let del: NSColor
        let bubbleGradient: CGGradient?

        init(theme: Theme) {
            fgFaint = theme.nsColor("fg-faint")
            fgDim = theme.nsColor("fg-dim")
            fgMuted = theme.nsColor("fg-muted")
            bg2 = theme.nsColor("bg-2")
            bg4 = theme.nsColor("bg-4")
            del = theme.nsColor("del")
            let accent = theme.nsColor("accent")
            let bg1 = theme.nsColor("bg-1")
            // The transcript sits on `bg-1`, so the bubble's translucent
            // accent gradient is flattened onto it.
            let top = Self.opaque(accent.withAlphaComponent(ACPTranscriptCoreTextRowView.bubbleTopAlpha), over: bg1)
            let bottom = Self.opaque(accent.withAlphaComponent(ACPTranscriptCoreTextRowView.bubbleBottomAlpha), over: bg1)
            bubbleGradient = CGGradient(
                colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                colors: [top.cgColor, bottom.cgColor] as CFArray, locations: [0, 1]
            )
        }

        /// `top` composited onto `base` in sRGB, or `top` itself when `base`
        /// is translucent; as `DiffSplitCoreTextRowView.Palette.opaque`.
        static func opaque(_ top: NSColor, over base: NSColor) -> NSColor {
            guard let top = top.usingColorSpace(.sRGB), let base = base.usingColorSpace(.sRGB),
                  base.alphaComponent >= 1 else { return top }
            let a = top.alphaComponent
            func mix(_ t: CGFloat, _ b: CGFloat) -> CGFloat { t * a + b * (1 - a) }
            return NSColor(
                srgbRed: mix(top.redComponent, base.redComponent), green: mix(top.greenComponent, base.greenComponent),
                blue: mix(top.blueComponent, base.blueComponent), alpha: 1
            )
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        drawContent(dirtyRect)
    }

    func drawContent(_ requestedRect: NSRect) {
        let dirtyRect = requestedRect.intersection(bounds)
        guard !dirtyRect.isEmpty, bounds.width > 0, let palette,
              let context = NSGraphicsContext.current?.cgContext else { return }
        let layout = layout(forWidth: bounds.width)
        context.saveGState()
        defer { context.restoreGState() }
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for item in layout.items {
            switch item {
            case .fill(let rect, let color, let radius):
                guard rect.intersects(dirtyRect) else { continue }
                color.setFill()
                if radius > 0 {
                    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
                } else {
                    rect.fill()
                }
            case .text(let line, let origin):
                context.textPosition = origin
                CTLineDraw(line, context)
            case .symbol(let image, let rect):
                guard rect.intersects(dirtyRect) else { continue }
                context.saveGState()
                context.translateBy(x: rect.minX, y: rect.maxY)
                context.scaleBy(x: 1, y: -1)
                context.draw(image, in: CGRect(origin: .zero, size: rect.size))
                context.restoreGState()
            case .markdown(let markdown, let origin, let ascents):
                drawMarkdown(markdown, origin: origin, ascents: ascents, dirtyRect: dirtyRect, context: context)
            case .bubble(let rect):
                guard rect.intersects(dirtyRect) else { continue }
                drawBubble(rect, palette: palette, context: context)
            }
        }
    }

    private func drawMarkdown(
        _ markdown: ACPTranscriptMarkdownLayout, origin: CGPoint, ascents: [CGFloat], dirtyRect: CGRect, context: CGContext
    ) {
        let local = dirtyRect.offsetBy(dx: -origin.x, dy: -origin.y)
        for background in markdown.backgrounds where background.rect.intersects(local) {
            background.color.setFill()
            let rect = background.rect.offsetBy(dx: origin.x, dy: origin.y)
            let radius = background.cornerRadius
            let shape = radius > 0 ? NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius) : NSBezierPath(rect: rect)
            shape.fill()
            if let header = background.header {
                NSGraphicsContext.saveGraphicsState()
                shape.addClip()
                header.fill.setFill()
                CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: header.height).fill()
                header.divider.setFill()
                CGRect(x: rect.minX, y: rect.minY + header.height - 0.5, width: rect.width, height: 0.5).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            if let border = background.border {
                strokeHairline(around: rect, radius: radius, color: border)
            }
        }
        for table in markdown.tables where table.rect.intersects(local) {
            drawTable(table, origin: origin)
        }
        for icon in markdown.icons where icon.rect.intersects(local) {
            icon.image.draw(
                in: icon.rect.offsetBy(dx: origin.x, dy: origin.y), from: .zero, operation: .sourceOver, fraction: 1,
                respectFlipped: true, hints: nil
            )
        }
        let lines = markdown.linesIntersecting(local)
        drawTextSelection(markdown, origin: origin, lines: lines, context: context)
        for index in lines.indices {
            let line = markdown.lines[index]
            context.textPosition = CGPoint(x: origin.x + line.origin.x, y: origin.y + line.origin.y + ascents[index])
            let linePosition = context.textPosition
            CTLineDraw(line.line, context)
            for underline in line.underlines {
                underline.color.setFill()
                CGRect(
                    x: linePosition.x + underline.minX, y: linePosition.y + underline.offset,
                    width: underline.width, height: underline.thickness
                ).fill()
            }
        }
        drawCopyButtons(markdown, origin: origin, dirtyRect: dirtyRect, context: context)
    }

    /// A table's fill, header band, rules and column dividers, clipped to its rounded rect.
    private func drawTable(_ table: ACPTranscriptMarkdownLayout.Table, origin: CGPoint) {
        typealias L = ACPTranscriptMarkdownLayout
        let rect = table.rect.offsetBy(dx: origin.x, dy: origin.y)
        let radius = table.cornerRadius
        let hairline = L.tableDividerWidth
        let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        table.fill.setFill()
        shape.fill()
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        if let headerBottom = table.rowBottoms.first {
            table.headerFill.setFill()
            CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: headerBottom - table.rect.minY).fill()
            table.headerRule.setFill()
            CGRect(x: rect.minX, y: origin.y + headerBottom, width: rect.width, height: hairline).fill()
        }
        table.divider.setFill()
        for bottom in table.rowBottoms.dropFirst().dropLast() {
            CGRect(x: rect.minX, y: origin.y + bottom, width: rect.width, height: hairline).fill()
        }
        for x in table.columnXs {
            CGRect(x: rect.minX + x, y: rect.minY, width: hairline, height: rect.height).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        strokeHairline(around: rect, radius: radius, color: table.border)
    }

    /// A half-point line just inside `rect`, as SwiftUI's `strokeBorder` draws it.
    private func strokeHairline(around rect: CGRect, radius: CGFloat, color: NSColor) {
        let inset = ACPTranscriptMarkdownLayout.tableDividerWidth / 2
        let path = NSBezierPath(
            roundedRect: rect.insetBy(dx: inset, dy: inset),
            xRadius: max(0, radius - inset), yRadius: max(0, radius - inset)
        )
        path.lineWidth = ACPTranscriptMarkdownLayout.tableDividerWidth
        color.setStroke()
        path.stroke()
    }

    /// The selected text's background, in the system selection color, dimmed
    /// when this row is not the focused view, as `NSTextView` draws it.
    private func drawTextSelection(
        _ markdown: ACPTranscriptMarkdownLayout, origin: CGPoint, lines: ArraySlice<ACPTranscriptMarkdownLayout.Line>,
        context: CGContext
    ) {
        guard let selection = textSelection, !selection.isEmpty else { return }
        let focused = window?.firstResponder === self && window?.isKeyWindow == true
        var color = CGColor.clear
        // System colors are dynamic; resolve against the row's appearance.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = (focused ? NSColor.selectedTextBackgroundColor : NSColor.unemphasizedSelectedTextBackgroundColor).cgColor
        }
        context.setFillColor(color)
        // A selection running past a line's end fills to the text's edge;
        // the bubble's edge is its widest line, not the width it wraps to.
        var edge = markdown.width
        if case .user = content { edge = Self.usedWidth(of: markdown) }
        for line in lines {
            guard let block = line.block,
                  let span = selection.span(inBlock: block, length: (markdown.texts[block] as NSString).length)
            else { continue }
            let visibleEnd = line.range.location + line.visibleLength
            let breakPosition = TextSelection.Position(block: block, index: visibleEnd)
            let runsOn = selection.start <= breakPosition && selection.end > breakPosition
            let lower = max(span.lowerBound, line.range.location)
            let upper = min(span.upperBound, visibleEnd)
            guard span.lowerBound <= visibleEnd, span.upperBound >= line.range.location, lower < upper || runsOn else { continue }
            let runsTo = runsOn ? Self.selectionRunOnEdge(of: line, in: markdown, edge: edge) - line.origin.x : nil
            let extent = Self.selectionExtent(
                of: line.line, from: lower, to: upper, hasText: line.visibleLength > 0, runsTo: runsTo
            )
            context.fill(CGRect(
                x: origin.x + line.origin.x + extent.lowerBound, y: origin.y + line.origin.y,
                width: extent.upperBound - extent.lowerBound, height: line.height
            ))
        }
    }

    /// Where a selection running past `line`'s end stops, in markdown
    /// coordinates: a table cell's right edge, so it never paints over the
    /// next column, or `edge` for any other text.
    static func selectionRunOnEdge(
        of line: ACPTranscriptMarkdownLayout.Line, in markdown: ACPTranscriptMarkdownLayout, edge: CGFloat
    ) -> CGFloat {
        guard let block = line.block, markdown.table(containing: block) != nil else {
            // A code line that breaks out runs past the prose edge.
            return line.maxX > markdown.width ? line.maxX : edge
        }
        return line.maxX + ACPTranscriptMarkdownLayout.tableCellHorizontalPadding
    }

    /// The x range to highlight for `lower..<upper` of `line`, or from `lower` to
    /// `edge` when the selection runs on past the line. A right-to-left run's
    /// caret offsets fall right to left, so the two are ordered here.
    static func selectionExtent(
        of line: CTLine, from lower: Int, to upper: Int, hasText: Bool, runsTo edge: CGFloat?
    ) -> ClosedRange<CGFloat> {
        let start = hasText ? CTLineGetOffsetForStringIndex(line, lower, nil) : 0
        if let edge { return min(start, edge)...max(start, edge) }
        let end = CTLineGetOffsetForStringIndex(line, upper, nil)
        return min(start, end)...max(start, end)
    }

    /// Each code block's "Copy" button, or "Copied" just after a click.
    private func drawCopyButtons(_ markdown: ACPTranscriptMarkdownLayout, origin: CGPoint, dirtyRect: CGRect, context: CGContext) {
        typealias L = ACPTranscriptMarkdownLayout
        let style = markdown.copyButtonStyle
        for index in markdown.codeBlocks.indices {
            let copied = copiedCodeBlock == index
            let rect = markdown.copyButtonRect(index, copied: copied).offsetBy(dx: origin.x, dy: origin.y)
            guard rect.intersects(dirtyRect) else { continue }
            (copied ? style.copiedFill : style.fill).setFill()
            NSBezierPath(roundedRect: rect, xRadius: L.copyButtonCornerRadius, yRadius: L.copyButtonCornerRadius).fill()
            let icon = copied ? style.copiedIcon : style.copyIcon
            let iconRect = CGRect(
                x: rect.minX + L.copyButtonHorizontalPadding, y: rect.midY - icon.size.height / 2,
                width: icon.size.width, height: icon.size.height
            )
            icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            context.textPosition = CGPoint(
                x: iconRect.maxX + L.copyButtonIconSpacing, y: rect.minY + L.copyButtonVerticalPadding + style.ascent
            )
            CTLineDraw(copied ? style.copied : style.copy, context)
        }
    }

    /// `ACPUserBubbleChrome`: a top-to-bottom accent gradient with a tail
    /// corner at the bottom trailing edge.
    private func drawBubble(_ rect: CGRect, palette: Palette, context: CGContext) {
        let path = Self.bubblePath(in: rect, radius: scale.radius.medium, tail: scale.radius.small)
        context.saveGState()
        context.addPath(path)
        context.clip()
        if let gradient = palette.bubbleGradient {
            context.drawLinearGradient(
                gradient, start: CGPoint(x: rect.midX, y: rect.minY), end: CGPoint(x: rect.midX, y: rect.maxY), options: []
            )
        }
        context.restoreGState()
    }

    /// A rounded rect whose bottom-trailing corner is the small tail corner,
    /// in flipped coordinates.
    private static func bubblePath(in rect: CGRect, radius: CGFloat, tail: CGFloat) -> CGPath {
        let large = min(radius, rect.width / 2, rect.height / 2)
        let tail = min(tail, large)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + large, y: rect.minY))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: large)
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY), radius: tail)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.minY), radius: large)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.minY), radius: large)
        path.closeSubpath()
        return path
    }
}
