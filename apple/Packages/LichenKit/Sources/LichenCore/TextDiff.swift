import Foundation

public enum DiffLineKind: Sendable, Equatable {
	case same
	case add
	case del
}

public struct WordDiffSpan: Sendable, Equatable, Identifiable {
	public let id: Int
	public let kind: DiffLineKind
	public let text: String
}

public struct WordDiffLine: Sendable, Equatable, Identifiable {
	public let id: Int
	public let hasAdditions: Bool
	public let hasDeletions: Bool
	public let spans: [WordDiffSpan]
}

public enum TextDiff {
	private static func splitLines(_ text: String) -> [String] {
		if text.isEmpty { return [] }
		return text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
	}

	/// Every token of `old` and `new` in reading order, a removal before what replaced it.
	private static func diff(old: [String], new: [String]) -> [(kind: DiffLineKind, text: String)] {
		var removed: Set<Int> = []
		var inserted: Set<Int> = []
		for change in new.difference(from: old) {
			switch change {
			case .remove(let offset, _, _): removed.insert(offset)
			case .insert(let offset, _, _): inserted.insert(offset)
			}
		}
		var out: [(kind: DiffLineKind, text: String)] = []
		var oldIndex = 0
		var newIndex = 0
		while oldIndex < old.count || newIndex < new.count {
			if removed.contains(oldIndex) {
				out.append((.del, old[oldIndex]))
				oldIndex += 1
			} else if inserted.contains(newIndex) {
				out.append((.add, new[newIndex]))
				newIndex += 1
			} else {
				out.append((.same, old[oldIndex]))
				oldIndex += 1
				newIndex += 1
			}
		}
		return out
	}

	/// Additions show what restoring a conflict copy brings back, or what changed since any other version.
	static func historyDiff(currentBody: String, revision: NoteRevision) -> [(kind: DiffLineKind, text: String)] {
		let current = splitLines(currentBody)
		let saved = splitLines(revision.body)
		return revision.source == .conflict ? diff(old: current, new: saved) : diff(old: saved, new: current)
	}

	public static func historyWordDiff(currentBody: String, revision: NoteRevision) -> [WordDiffLine] {
		let lineDiff = historyDiff(currentBody: currentBody, revision: revision)
		var result: [WordDiffLine] = []
		var i = 0
		var nextID = 0

		while i < lineDiff.count {
			if lineDiff[i].kind == .same {
				result.append(
					WordDiffLine(
						id: nextID,
						hasAdditions: false,
						hasDeletions: false,
						spans: [WordDiffSpan(id: 0, kind: .same, text: lineDiff[i].text)]
					)
				)
				nextID += 1
				i += 1
				continue
			}

			var dels: [String] = []
			var adds: [String] = []
			while i < lineDiff.count && lineDiff[i].kind != .same {
				if lineDiff[i].kind == .del {
					dels.append(lineDiff[i].text)
				} else {
					adds.append(lineDiff[i].text)
				}
				i += 1
			}

			let pairCount = min(dels.count, adds.count)
			for p in 0..<pairCount {
				let spans = diffWords(old: dels[p], new: adds[p])
				result.append(
					WordDiffLine(
						id: nextID,
						hasAdditions: spans.contains { $0.kind == .add },
						hasDeletions: spans.contains { $0.kind == .del },
						spans: spans
					)
				)
				nextID += 1
			}
			for p in pairCount..<dels.count {
				result.append(
					WordDiffLine(
						id: nextID,
						hasAdditions: false,
						hasDeletions: true,
						spans: [WordDiffSpan(id: 0, kind: .del, text: dels[p])]
					)
				)
				nextID += 1
			}
			for p in pairCount..<adds.count {
				result.append(
					WordDiffLine(
						id: nextID,
						hasAdditions: true,
						hasDeletions: false,
						spans: [WordDiffSpan(id: 0, kind: .add, text: adds[p])]
					)
				)
				nextID += 1
			}
		}
		return result
	}

	/// Words and the whitespace between them, alternating.
	private static func tokenizeWords(_ line: String) -> [String] {
		guard !line.isEmpty else { return [] }
		var tokens: [String] = []
		var current = ""
		var inWhitespace = line.first?.isWhitespace == true
		for ch in line {
			let ws = ch.isWhitespace
			if ws != inWhitespace {
				tokens.append(current)
				current = String(ch)
				inWhitespace = ws
			} else {
				current.append(ch)
			}
		}
		if !current.isEmpty { tokens.append(current) }
		return tokens
	}

	private static func diffWords(old: String, new: String) -> [WordDiffSpan] {
		var merged: [WordDiffSpan] = []
		for (kind, text) in diff(old: tokenizeWords(old), new: tokenizeWords(new)) {
			if let last = merged.last, last.kind == kind {
				merged[merged.count - 1] = WordDiffSpan(id: last.id, kind: kind, text: last.text + text)
			} else {
				merged.append(WordDiffSpan(id: merged.count, kind: kind, text: text))
			}
		}
		return merged
	}

	public static func wordDelta(currentBody: String, revision: NoteRevision) -> (added: Int, removed: Int) {
		let lines = historyWordDiff(currentBody: currentBody, revision: revision)
		var added = 0
		var removed = 0
		for line in lines {
			for span in line.spans {
				guard span.kind != .same else { continue }
				let words = span.text.split(whereSeparator: \.isWhitespace).count
				if span.kind == .add { added += words }
				else if span.kind == .del { removed += words }
			}
		}
		return (added, removed)
	}

	/// `+4 words`, `−2 words`, `+6 −2 words` or `no change`.
	public static func revisionSizeLabel(currentBody: String, revision: NoteRevision) -> String {
		let (added, removed) = wordDelta(currentBody: currentBody, revision: revision)
		if added == 0 && removed == 0 { return "no change" }
		if added > 0 && removed == 0 { return "+\(added) \(added == 1 ? "word" : "words")" }
		if removed > 0 && added == 0 { return "−\(removed) \(removed == 1 ? "word" : "words")" }
		return "+\(added) −\(removed) words"
	}
}
