import SwiftUI

/// The reader for Cuts. Headings, quotes and tables are set apart by space alone.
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

/// What the reader stacks. A run of prose shares one text view, so a selection can cross its paragraphs.
enum MarkdownSegment: Identifiable {
	/// `top` and `bottom` are the space around the run; the space between its paragraphs is in `text`.
	case prose(id: Int, text: NSAttributedString, top: CGFloat, bottom: CGFloat)
	/// Code and tables, which scroll sideways instead of wrapping.
	case wide(id: Int, text: String, color: ColorResource)
	case image(id: Int, url: URL, alt: String)
	case space(id: Int)

	var id: Int {
		switch self {
		case .prose(let id, _, _, _), .wide(let id, _, _), .image(let id, _, _), .space(let id): id
		}
	}

	static func segments(for markdown: String) -> [MarkdownSegment] {
		// Foundation loses the picture in a linked image, so unlink those first.
		let source = markdown.replacing(/\[(!\[[^\]]*\]\([^)]*\))\]\([^)]*\)/) { $0.output.1 }
		guard let article = try? AttributedString(markdown: source, options: .init(interpretedSyntax: .full)) else {
			return [.prose(id: 0, text: plain(markdown), top: 0, bottom: 0)]
		}

		let row = LichenMetrics.kozoRowHeight
		var segments: [MarkdownSegment] = []
		var run: [Paragraph] = []
		var table: [[Int: String]] = []
		var tableRow = 0
		var lastItem = 0

		func closeTable() {
			guard let header = table.first else { return }
			let widths = (0...(table.flatMap(\.keys).max() ?? 0)).map { column in table.map { $0[column]?.count ?? 0 }.max() ?? 0 }
			func line(_ cells: [Int: String]) -> String {
				widths.enumerated().map { (cells[$0] ?? "").padding(toLength: $1, withPad: " ", startingAt: 0) }.joined(separator: "  ")
			}
			let lines = [line(header), ""] + table.dropFirst().map(line)
			segments.append(.wide(id: segments.count, text: lines.joined(separator: "\n"), color: .ink))
			table = []
		}
		func closeRun() {
			guard let first = run.first, let last = run.last else { return }
			let text = NSMutableAttributedString()
			for (index, paragraph) in run.enumerated() {
				let next = index + 1 < run.count ? run[index + 1] : nil
				let style = NSMutableParagraphStyle()
				style.minimumLineHeight = LichenMetrics.kozoLineHeight
				style.maximumLineHeight = LichenMetrics.kozoLineHeight
				// Breaks lines as SwiftUI's `Text` did: no lone last word, Korean kept whole.
				style.lineBreakStrategy = .standard
				style.firstLineHeadIndent = paragraph.indent
				style.headIndent = paragraph.indent + paragraph.hang
				if let next {
					let tight = paragraph.isInList && next.hang > 0
					style.paragraphSpacing = (tight ? LichenMetrics.kozoParagraphSpacing : row) + paragraph.below + next.above
				}
				let start = text.length
				text.append(paragraph.text)
				if next != nil { text.append(plain("\n")) }
				text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: start, length: text.length - start))
			}
			segments.append(.prose(id: segments.count, text: text, top: first.above, bottom: row + last.below))
			run = []
		}

		for (intent, range) in article.runs[\.presentationIntent] {
			let parts = intent?.components ?? []
			if case .tableCell(let column) = parts.first?.kind {
				closeRun()
				if table.isEmpty || parts[1].identity != tableRow { table.append([:]) }
				tableRow = parts[1].identity
				table[table.count - 1][column] = String(article[range].characters)
				continue
			}
			closeTable()

			var indent = 0
			var marker = ""
			var item = 0
			var isOrdered = false
			for part in parts.reversed() {
				switch part.kind {
				case .blockQuote: indent += 2
				case .orderedList: isOrdered = true
				case .unorderedList: isOrdered = false
				case .listItem(let ordinal):
					indent += marker.count
					marker = isOrdered ? "\(ordinal). " : "– "
					item = part.identity
				default: break
				}
			}
			// Only an item's first paragraph shows its marker.
			if item != 0, item == lastItem {
				indent += marker.count
				marker = ""
			}
			lastItem = item

			var isHeading = false
			switch parts.first?.kind {
			case .thematicBreak:
				if run.isEmpty {
					segments.append(.space(id: segments.count))
				} else {
					run[run.count - 1].below += row
				}
				continue
			case .codeBlock:
				closeRun()
				let code = String(article[range].characters).trimmingCharacters(in: .newlines)
				segments.append(.wide(id: segments.count, text: code, color: .muted))
				continue
			case .header: isHeading = true
			default: break
			}

			var text = plain(marker, color: .muted)
			func closeParagraph() {
				guard text.string.contains(where: { !$0.isWhitespace }) else { return }
				run.append(Paragraph(
					text: text,
					// Kozo is monospaced, so wrapped lines hang a whole number of cells past the marker.
					indent: CGFloat(indent) * LichenMetrics.kozoCellWidth,
					hang: CGFloat(marker.count) * LichenMetrics.kozoCellWidth,
					isInList: item != 0,
					// The article's first line sits level with the title.
					above: isHeading && !(run.isEmpty && segments.isEmpty) ? row : 0
				))
				text = plain("")
			}
			for piece in article[range].runs {
				let characters = String(article[piece.range].characters)
				if let url = piece.imageURL, url.isWeb {
					closeParagraph()
					closeRun()
					segments.append(.image(id: segments.count, url: url, alt: characters))
				} else {
					let intent = piece.inlinePresentationIntent ?? []
					let part = plain(intent.contains(.lineBreak) ? "\u{2028}" : characters, color: intent.contains(.code) ? .muted : .ink)
					if let link = piece.link, link.isWeb {
						part.addAttribute(.link, value: link, range: NSRange(location: 0, length: part.length))
					}
					text.append(part)
				}
			}
			closeParagraph()
		}
		closeTable()
		closeRun()
		return segments
	}

	private struct Paragraph {
		let text: NSAttributedString
		let indent: CGFloat
		/// How far wrapped lines sit past the first one. Only a list item's first paragraph has any.
		let hang: CGFloat
		let isInList: Bool
		let above: CGFloat
		var below: CGFloat = 0
	}

	#if os(macOS)
	private typealias PlatformColor = NSColor
	#else
	private typealias PlatformColor = UIColor
	#endif

	private static func plain(_ text: String, color: ColorResource = .ink) -> NSMutableAttributedString {
		NSMutableAttributedString(string: text, attributes: [
			.font: Typeface.kozo.platformFont(size: LichenMetrics.kozoSize),
			.foregroundColor: PlatformColor(resource: color),
		])
	}
}

private extension URL {
	var isWeb: Bool { scheme == "https" || scheme == "http" }
}

/// Parses an article and its inline Markdown once, and again only when its text changes, however often a parent re-creates the reader.
private final class ParsedMarkdown {
	private var source: String?
	private var segments: [MarkdownSegment] = []

	func segments(for markdown: String) -> [MarkdownSegment] {
		if source != markdown {
			segments = MarkdownSegment.segments(for: markdown)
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

		case .wide(_, let text, let color):
			ScrollView(.horizontal, showsIndicators: false) {
				Text(verbatim: text)
					.font(.kozo)
					.foregroundStyle(Color(color))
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
