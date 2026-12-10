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
		LazyVStack(alignment: .leading, spacing: 0) {
			ForEach(parsed.rows(for: markdown), id: \.block.id) { row in
				MarkdownBlockRow(block: row.block, isFirst: row.isFirst, closesList: row.closesList)
			}
		}
		.frame(maxWidth: .infinity, alignment: .leading)
		.textSelection(.enabled)
		.writingToolsBehavior(.disabled)
		.tint(Color(.ink))
	}
}

/// Parses an article once and again only when its text changes, however often a parent re-creates the reader.
private final class ParsedMarkdown {
	typealias Row = (block: MarkdownBlock, isFirst: Bool, closesList: Bool)
	private var source: String?
	private var rows: [Row] = []

	func rows(for markdown: String) -> [Row] {
		if source != markdown {
			let blocks = MarkdownBlock.parse(markdown)
			rows = blocks.indices.map { index in
				var closesList = false
				if case .listItem = blocks[index] {
					if index + 1 < blocks.count, case .listItem = blocks[index + 1] {} else { closesList = true }
				}
				return (blocks[index], index == 0, closesList)
			}
			source = markdown
		}
		return rows
	}
}

private struct MarkdownBlockRow: View {
	let block: MarkdownBlock
	/// The article's first line sits level with the title, so a heading there takes no space above.
	let isFirst: Bool
	let closesList: Bool

	var body: some View {
		switch block {
		case .heading(_, _, let text):
			Text(verbatim: text)
				.font(.kozo)
				.foregroundStyle(Color(.ink))
				.gridLines(.kozo)
				.padding(.top, isFirst ? 0 : LichenMetrics.kozoLineHeight)
				.padding(.bottom, LichenMetrics.kozoLineHeight)

		case .blockquote(_, let text):
			styledInlineText(text)
				.foregroundStyle(Color(.ink))
				.gridLines(.kozo)
				.padding(.leading, 2 * LichenMetrics.kozoCellWidth)
				.padding(.bottom, LichenMetrics.kozoLineHeight)

		case .code(_, let text):
			ScrollView(.horizontal, showsIndicators: false) {
				Text(verbatim: text)
					.font(.kozo)
					.foregroundStyle(Color(.muted))
					.gridLines(.kozo)
			}
			.padding(.bottom, LichenMetrics.kozoLineHeight)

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
			.padding(.bottom, LichenMetrics.kozoLineHeight)

		case .listItem(_, let marker, let text):
			HStack(alignment: .firstTextBaseline, spacing: LichenMetrics.kozoCellWidth) {
				Text(verbatim: marker)
					.font(.kozo)
					.foregroundStyle(Color(.muted))
				styledInlineText(text)
					.foregroundStyle(Color(.ink))
					.gridLines(.kozo)
			}
			.padding(.bottom, closesList ? LichenMetrics.kozoLineHeight : 0)

		case .thematicBreak:
			Color.clear
				.frame(height: LichenMetrics.kozoLineHeight)

		case .paragraph(_, let text):
			styledInlineText(text)
				.foregroundStyle(Color(.ink))
				.gridLines(.kozo)
				.padding(.bottom, LichenMetrics.kozoLineHeight)
		}
	}

	/// Renders inline Markdown strictly within Lichen's 3-colour, one-face, zero-faux-synthesis rules:
	/// - Links stay Ink + underline (never system blue).
	/// - Inline code renders in Muted.
	/// - Emphasis and strong emphasis render as plain Kozo (there is no italic or bold, and none is faked).
	private func styledInlineText(_ raw: String) -> Text {
		guard var attributed = try? AttributedString(
			markdown: raw,
			options: AttributedString.MarkdownParsingOptions(
				interpretedSyntax: .inlineOnlyPreservingWhitespace
			)
		) else {
			return Text(verbatim: raw).font(.kozo)
		}

		for run in attributed.runs {
			let range = run.range
			attributed[range].font = .kozo
			if run.inlinePresentationIntent?.contains(.code) == true {
				attributed[range].foregroundColor = Color(.muted)
			}
			// Clear presentation intent so SwiftUI never synthesizes faux bold/italic on Kozo.
			attributed[range].inlinePresentationIntent = nil

			if run.link != nil {
				attributed[range].foregroundColor = Color(.ink)
				attributed[range].underlineStyle = .single
			}
		}

		return Text(attributed)
	}
}
