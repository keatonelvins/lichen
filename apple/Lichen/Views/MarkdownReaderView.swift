import SwiftUI

enum MarkdownBlock: Identifiable, Equatable {
	case heading(id: Int, level: Int, text: String)
	case blockquote(id: Int, text: String)
	case code(id: Int, text: String)
	case image(id: Int, url: URL, alt: String)
	case listItem(id: Int, marker: String, text: String)
	case thematicBreak(id: Int)
	case paragraph(id: Int, text: String)

	var id: Int {
		switch self {
		case .heading(let id, _, _),
			 .blockquote(let id, _),
			 .code(let id, _),
			 .image(let id, _, _),
			 .listItem(let id, _, _),
			 .thematicBreak(let id),
			 .paragraph(let id, _):
			id
		}
	}

	static func parse(_ markdown: String) -> [MarkdownBlock] {
		let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
		let lines = normalized.components(separatedBy: "\n")
		var blocks: [MarkdownBlock] = []
		var nextID = 0
		var i = 0

		while i < lines.count {
			let line = lines[i]
			let trimmed = line.trimmingCharacters(in: .whitespaces)

			if trimmed.isEmpty {
				i += 1
				continue
			}

			// Fenced code block
			if trimmed.hasPrefix("```") {
				var codeLines: [String] = []
				i += 1
				while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
					codeLines.append(lines[i])
					i += 1
				}
				if i < lines.count { i += 1 }
				blocks.append(.code(id: nextID, text: codeLines.joined(separator: "\n")))
				nextID += 1
				continue
			}

			// Thematic break (---, ***, ___)
			if isThematicBreak(trimmed) {
				blocks.append(.thematicBreak(id: nextID))
				nextID += 1
				i += 1
				continue
			}

			// ATX Heading (# .. ###### followed by space)
			if let heading = parseHeading(trimmed) {
				blocks.append(.heading(id: nextID, level: heading.level, text: heading.text))
				nextID += 1
				i += 1
				continue
			}

			// Standalone or linked hotlinked image `![alt](url)` or `[![alt](url)](href)`
			if let image = parseImage(trimmed) {
				blocks.append(.image(id: nextID, url: image.url, alt: image.alt))
				nextID += 1
				i += 1
				continue
			}

			// Blockquote (> ...)
			if trimmed.hasPrefix(">") {
				var quoteLines: [String] = []
				while i < lines.count {
					let t = lines[i].trimmingCharacters(in: .whitespaces)
					guard t.hasPrefix(">") else { break }
					let stripped = t.dropFirst().trimmingCharacters(in: .whitespaces)
					if !stripped.isEmpty {
						quoteLines.append(stripped)
					}
					i += 1
				}
				if !quoteLines.isEmpty {
					blocks.append(.blockquote(id: nextID, text: quoteLines.joined(separator: " ")))
					nextID += 1
				}
				continue
			}

			// Unordered or ordered list item
			if let item = parseListItem(trimmed) {
				blocks.append(.listItem(id: nextID, marker: item.marker, text: item.text))
				nextID += 1
				i += 1
				continue
			}

			// Paragraph: ALWAYS consume the first line so non-heading `#hashtag` / `###` lines never hang
			var paraLines: [String] = [trimmed]
			i += 1
			while i < lines.count {
				let t = lines[i].trimmingCharacters(in: .whitespaces)
				if t.isEmpty || isBlockStart(t) {
					break
				}
				paraLines.append(t)
				i += 1
			}
			blocks.append(.paragraph(id: nextID, text: paraLines.joined(separator: " ")))
			nextID += 1
		}

		return blocks
	}

	private static func isBlockStart(_ trimmed: String) -> Bool {
		trimmed.hasPrefix("```")
			|| trimmed.hasPrefix(">")
			|| isThematicBreak(trimmed)
			|| parseHeading(trimmed) != nil
			|| parseImage(trimmed) != nil
			|| parseListItem(trimmed) != nil
	}

	private static func isThematicBreak(_ trimmed: String) -> Bool {
		let compact = trimmed.filter { !$0.isWhitespace }
		guard compact.count >= 3, let first = compact.first, first == "-" || first == "*" || first == "_" else {
			return false
		}
		return compact.allSatisfy { $0 == first }
	}

	private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
		guard trimmed.hasPrefix("#") else { return nil }
		let hashes = trimmed.prefix { $0 == "#" }.count
		guard (1...6).contains(hashes) else { return nil }
		let after = trimmed.dropFirst(hashes)
		guard after.first == " " || after.first == "\t" else { return nil }
		let text = String(after).trimmingCharacters(in: .whitespaces)
		guard !text.isEmpty else { return nil }
		return (hashes, text)
	}

	private static func parseListItem(_ trimmed: String) -> (marker: String, text: String)? {
		if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
			return ("–", String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
		}
		// Ordered list item: `1. text`
		let digits = trimmed.prefix { $0.isNumber }
		if !digits.isEmpty, digits.count <= 4 {
			let rest = trimmed.dropFirst(digits.count)
			if rest.hasPrefix(". ") {
				return ("\(digits).", String(rest.dropFirst(2)).trimmingCharacters(in: .whitespaces))
			}
		}
		return nil
	}

	private static func parseImage(_ trimmed: String) -> (url: URL, alt: String)? {
		// Unwrap linked image `[![alt](img)](link)` -> `![alt](img)`
		var candidate = trimmed
		if candidate.hasPrefix("[!["), let sep = candidate.range(of: ")]("), candidate.hasSuffix(")") {
			candidate = String(candidate[candidate.index(after: candidate.startIndex)...sep.lowerBound])
		}
		guard candidate.hasPrefix("!["),
			  let closeBracket = candidate.firstIndex(of: "]"),
			  candidate.index(after: closeBracket) < candidate.endIndex,
			  candidate[candidate.index(after: closeBracket)] == "(",
			  candidate.hasSuffix(")")
		else {
			return nil
		}
		let alt = String(candidate[candidate.index(candidate.startIndex, offsetBy: 2)..<closeBracket])
		let urlStart = candidate.index(closeBracket, offsetBy: 2)
		let urlEnd = candidate.index(before: candidate.endIndex)
		let rawURL = String(candidate[urlStart..<urlEnd])
			.trimmingCharacters(in: .whitespaces)
			.components(separatedBy: .whitespaces)
			.first ?? ""
		guard let url = URL(string: rawURL),
			  let scheme = url.scheme?.lowercased(),
			  scheme == "http" || scheme == "https"
		else {
			return nil
		}
		return (url, alt)
	}
}

/// Kozo Markdown reader for Cuts: one face, one size, the 24pt line grid, strictly three colours, and zero
/// faux bold/italic. Headings and quotes are set apart by space and indent alone.
struct MarkdownReaderView: View {
	let markdown: String

	@State private var parsed = ParsedMarkdown()

	var body: some View {
		// Plain VStack: MarkdownReaderView sits inside SpineTracks on macOS, where a nested
		// LazyVStack breaks scroll-viewport height estimation and loads rows piecemeal.
		VStack(alignment: .leading, spacing: 0) {
			ForEach(parsed.segments(for: markdown)) { segment in
				MarkdownSegmentView(segment: segment)
			}
		}
		.frame(maxWidth: .infinity, alignment: .leading)
		.textSelection(.enabled)
		.writingToolsBehavior(.disabled)
		.tint(Color(.ink))
	}
}

/// What the reader stacks: prose runs in a text view each, so a selection can cross their paragraphs, and
/// between them the blocks a text view can't hold as they are (code scrolls sideways, images load late).
enum MarkdownSegment: Identifiable {
	/// `top` and `bottom` are the space around the run; the space between its paragraphs is in `text`.
	case prose(id: Int, text: NSAttributedString, top: CGFloat, bottom: CGFloat)
	case code(id: Int, text: String)
	case image(id: Int, url: URL, alt: String)
	case space(id: Int)

	var id: Int {
		switch self {
		case .prose(let id, _, _, _), .code(let id, _), .image(let id, _, _), .space(let id): id
		}
	}

	static func segments(for blocks: [MarkdownBlock]) -> [MarkdownSegment] {
		var segments: [MarkdownSegment] = []
		var run: [Paragraph] = []
		func closeRun() {
			guard let first = run.first, let last = run.last else { return }
			let text = NSMutableAttributedString()
			for (index, paragraph) in run.enumerated() {
				let isLast = index == run.count - 1
				let style = NSMutableParagraphStyle()
				style.minimumLineHeight = LichenMetrics.kozoLineHeight
				style.maximumLineHeight = LichenMetrics.kozoLineHeight
				// Breaks lines as SwiftUI's `Text` did: no lone last word, Korean kept whole.
				style.lineBreakStrategy = .standard
				style.firstLineHeadIndent = paragraph.indent
				style.headIndent = paragraph.indent + paragraph.hang
				style.paragraphSpacing = isLast ? 0 : paragraph.below + run[index + 1].above
				let start = text.length
				text.append(paragraph.text)
				if !isLast { text.append(plain("\n")) }
				text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: start, length: text.length - start))
			}
			segments.append(.prose(id: first.id, text: text, top: first.above, bottom: last.below))
			run = []
		}

		let row = LichenMetrics.kozoRowHeight
		let cell = LichenMetrics.kozoCellWidth
		for (index, block) in blocks.enumerated() {
			switch block {
			case .heading(let id, _, let text):
				// The article's first line sits level with the title, so a heading there takes no space above.
				run.append(Paragraph(id: id, text: plain(text), above: index == 0 ? 0 : row, below: row))
			case .paragraph(let id, let text):
				run.append(Paragraph(id: id, text: inline(text), below: row))
			case .blockquote(let id, let text):
				run.append(Paragraph(id: id, text: inline(text), indent: 2 * cell, below: row))
			case .listItem(let id, let marker, let text):
				var closesList = true
				if index + 1 < blocks.count, case .listItem = blocks[index + 1] { closesList = false }
				// Kozo is monospaced: the marker and its space are whole cells, and wrapped lines hang past them.
				let item = plain(marker + " ", color: .muted)
				item.append(inline(text))
				run.append(Paragraph(
					id: id,
					text: item,
					hang: CGFloat(marker.count + 1) * cell,
					below: closesList ? row : LichenMetrics.kozoParagraphSpacing
				))
			case .thematicBreak(let id):
				if run.isEmpty {
					segments.append(.space(id: id))
				} else {
					run[run.count - 1].below += row
				}
			case .code(let id, let text):
				closeRun()
				segments.append(.code(id: id, text: text))
			case .image(let id, let url, let alt):
				closeRun()
				segments.append(.image(id: id, url: url, alt: alt))
			}
		}
		closeRun()
		return segments
	}

	private struct Paragraph {
		let id: Int
		let text: NSMutableAttributedString
		var indent: CGFloat = 0
		/// How far wrapped lines sit past the first one.
		var hang: CGFloat = 0
		var above: CGFloat = 0
		var below: CGFloat
	}

	#if os(macOS)
	private typealias PlatformColor = NSColor
	#else
	private typealias PlatformColor = UIColor
	#endif

	private static func attributes(color: ColorResource) -> [NSAttributedString.Key: Any] {
		[.font: Typeface.kozo.platformFont(size: LichenMetrics.kozoSize), .foregroundColor: PlatformColor(resource: color)]
	}

	private static func plain(_ text: String, color: ColorResource = .ink) -> NSMutableAttributedString {
		NSMutableAttributedString(string: text, attributes: attributes(color: color))
	}

	/// Renders inline Markdown strictly within Lichen's 3-colour, one-face rules:
	/// - Links stay Ink + underline (the text view's link style; never system blue).
	/// - Inline code renders in Muted.
	/// - Emphasis and strong emphasis render as plain Kozo (there is no italic or bold, and none is faked).
	private static func inline(_ raw: String) -> NSMutableAttributedString {
		guard let parsed = try? AttributedString(
			markdown: raw,
			options: AttributedString.MarkdownParsingOptions(
				interpretedSyntax: .inlineOnlyPreservingWhitespace
			)
		) else {
			return plain(raw)
		}
		let result = NSMutableAttributedString()
		for run in parsed.runs {
			var attributes = attributes(color: run.inlinePresentationIntent?.contains(.code) == true ? .muted : .ink)
			attributes[.link] = run.link
			result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
		}
		return result
	}
}

/// Parses an article and its inline Markdown once, and again only when its text changes, however often a parent re-creates the reader.
private final class ParsedMarkdown {
	private var source: String?
	private var segments: [MarkdownSegment] = []

	func segments(for markdown: String) -> [MarkdownSegment] {
		if source != markdown {
			segments = MarkdownSegment.segments(for: MarkdownBlock.parse(markdown))
			source = markdown
		}
		return segments
	}
}

private struct MarkdownSegmentView: View {
	let segment: MarkdownSegment

	var body: some View {
		switch segment {
		case .prose(_, let text, let top, let bottom):
			ReaderTextView(text: text)
				.padding(.top, top)
				.padding(.bottom, bottom)

		case .code(_, let text):
			ScrollView(.horizontal, showsIndicators: false) {
				Text(verbatim: text)
					.font(.kozo)
					.foregroundStyle(Color(.muted))
					.gridLines(.kozo)
			}
			.padding(.bottom, LichenMetrics.kozoRowHeight)

		case .image(_, let url, let alt):
			VStack(alignment: .leading, spacing: 6) {
				AsyncImage(url: url) { phase in
					switch phase {
					case .success(let img):
						img
							.resizable()
							.scaledToFit()
							.frame(maxWidth: LichenMetrics.measureWidth)
					default:
						EmptyView()
					}
				}
				if !alt.isEmpty {
					Text(verbatim: alt.lowercased())
						.font(.kozo)
						.foregroundStyle(Color(.muted))
				}
			}
			.padding(.bottom, LichenMetrics.kozoRowHeight)

		case .space:
			Color.clear
				.frame(height: LichenMetrics.kozoRowHeight)
		}
	}
}
