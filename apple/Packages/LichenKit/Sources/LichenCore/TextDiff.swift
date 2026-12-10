import Foundation

public enum DiffLineKind: Sendable, Equatable {
	case same
	case add
	case del
}

public struct DiffLine: Sendable, Equatable, Identifiable {
	public let id: Int
	public let kind: DiffLineKind
	public let text: String

	public init(id: Int, kind: DiffLineKind, text: String) {
		self.id = id
		self.kind = kind
		self.text = text
	}
}

public struct WordDiffSpan: Sendable, Equatable, Identifiable {
	public let id: Int
	public let kind: DiffLineKind
	public let text: String

	public init(id: Int, kind: DiffLineKind, text: String) {
		self.id = id
		self.kind = kind
		self.text = text
	}
}

public struct WordDiffLine: Sendable, Equatable, Identifiable {
	public let id: Int
	public let hasAdditions: Bool
	public let hasDeletions: Bool
	public let spans: [WordDiffSpan]

	public init(id: Int, hasAdditions: Bool, hasDeletions: Bool, spans: [WordDiffSpan]) {
		self.id = id
		self.hasAdditions = hasAdditions
		self.hasDeletions = hasDeletions
		self.spans = spans
	}
}

/// Deterministic line-based Myers diff for snapshot history display.
public enum TextDiff {
	private static func normalize(_ text: String) -> String {
		text.replacingOccurrences(of: "\r\n", with: "\n")
	}

	private static func splitLines(_ text: String) -> [String] {
		if text.isEmpty { return [] }
		return normalize(text).components(separatedBy: "\n")
	}

	private static func matchingPairs(_ a: [String], _ b: [String]) -> [(Int, Int)] {
		var prefix = 0
		let minLen = min(a.count, b.count)
		while prefix < minLen && a[prefix] == b[prefix] {
			prefix += 1
		}

		var suffix = 0
		while suffix < minLen - prefix && a[a.count - 1 - suffix] == b[b.count - 1 - suffix] {
			suffix += 1
		}

		var pairs: [(Int, Int)] = []
		pairs.reserveCapacity(minLen)
		for i in 0..<prefix {
			pairs.append((i, i))
		}

		let aMid = Array(a[prefix..<(a.count - suffix)])
		let bMid = Array(b[prefix..<(b.count - suffix)])
		if !aMid.isEmpty && !bMid.isEmpty {
			for (ai, bi) in myersMatches(aMid, bMid) {
				pairs.append((prefix + ai, prefix + bi))
			}
		}

		for i in 0..<suffix {
			pairs.append((a.count - suffix + i, b.count - suffix + i))
		}
		return pairs
	}

	private static func myersMatches(_ a: [String], _ b: [String]) -> [(Int, Int)] {
		let n = a.count
		let m = b.count
		let maxD = min(n + m, 1500)
		let offset = maxD
		var v = [Int](repeating: -1, count: 2 * maxD + 1)
		v[offset + 1] = 0

		var trace: [[Int]] = []
		trace.reserveCapacity(min(maxD + 1, 128))
		var foundD = -1

		outer: for d in 0...maxD {
			// Diagonal k only reads k±1, which this round never writes, so `v` updates in place.
			trace.append(v)
			var k = -d
			while k <= d {
				let xStart: Int = if k == -d || (k != d && v[offset + k - 1] < v[offset + k + 1]) {
					v[offset + k + 1]
				} else {
					v[offset + k - 1] + 1
				}
				var x = xStart
				var y = x - k
				while x < n && y < m && a[x] == b[y] {
					x += 1
					y += 1
				}
				v[offset + k] = x
				if x >= n && y >= m {
					foundD = d
					break outer
				}
				k += 2
			}
		}

		guard foundD >= 0 else { return [] }

		var matches: [(Int, Int)] = []
		var x = n
		var y = m

		for d in stride(from: foundD, through: 0, by: -1) {
			let prevV = trace[d]
			let k = x - y
			let prevK: Int = if k == -d || (k != d && prevV[offset + k - 1] < prevV[offset + k + 1]) {
				k + 1
			} else {
				k - 1
			}
			let prevX = prevV[offset + prevK]
			let prevY = prevX - prevK

			while x > prevX && y > prevY {
				x -= 1
				y -= 1
				matches.append((x, y))
			}
			if d > 0 {
				x = prevX
				y = prevY
			}
		}

		matches.reverse()
		return matches
	}

	/// Compute line diff from `oldText` to `newText`.
	public static func diffLines(old oldText: String, new newText: String) -> [DiffLine] {
		let a = splitLines(oldText)
		let b = splitLines(newText)
		let matches = matchingPairs(a, b)
		var out: [DiffLine] = []
		var ai = 0
		var bi = 0
		var idx = 0

		for (ma, mb) in matches {
			while ai < ma {
				out.append(DiffLine(id: idx, kind: .del, text: a[ai]))
				idx += 1
				ai += 1
			}
			while bi < mb {
				out.append(DiffLine(id: idx, kind: .add, text: b[bi]))
				idx += 1
				bi += 1
			}
			out.append(DiffLine(id: idx, kind: .same, text: a[ma]))
			idx += 1
			ai = ma + 1
			bi = mb + 1
		}
		while ai < a.count {
			out.append(DiffLine(id: idx, kind: .del, text: a[ai]))
			idx += 1
			ai += 1
		}
		while bi < b.count {
			out.append(DiffLine(id: idx, kind: .add, text: b[bi]))
			idx += 1
			bi += 1
		}
		return out
	}

	/// Diff helper:
	/// - Conflict snapshot: additions show what restoring the overwritten revision brings back.
	/// - Normal snapshot: additions show what changed since that snapshot.
	public static func historyDiff(currentBody: String, revision: NoteRevision) -> [DiffLine] {
		if revision.source == .conflict {
			return diffLines(old: currentBody, new: revision.body)
		}
		return diffLines(old: revision.body, new: currentBody)
	}

	/// Word-level diff grouped by display line so inline prose edits highlight changed words
	/// without `+`/`-` prefixes colliding with `- ` bullet lists.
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

	/// Tokenize a single line into alternating word and whitespace tokens for clean word-level diffs.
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
		let a = tokenizeWords(old)
		let b = tokenizeWords(new)
		let matches = matchingPairs(a, b)
		var raw: [(DiffLineKind, String)] = []
		var ai = 0
		var bi = 0
		for (ma, mb) in matches {
			while ai < ma { raw.append((.del, a[ai])); ai += 1 }
			while bi < mb { raw.append((.add, b[bi])); bi += 1 }
			raw.append((.same, a[ma]))
			ai = ma + 1
			bi = mb + 1
		}
		while ai < a.count { raw.append((.del, a[ai])); ai += 1 }
		while bi < b.count { raw.append((.add, b[bi])); bi += 1 }

		// Coalesce adjacent spans of the same kind for clean AttributedString rendering.
		var merged: [WordDiffSpan] = []
		for (kind, text) in raw {
			if let last = merged.last, last.kind == kind {
				merged[merged.count - 1] = WordDiffSpan(id: last.id, kind: kind, text: last.text + text)
			} else {
				merged.append(WordDiffSpan(id: merged.count, kind: kind, text: text))
			}
		}
		return merged
	}

	/// Word-level addition/removal counts between `currentBody` and `revision`.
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

	/// Human-readable revision size label (`+4 words`, `−2 words`, `+6 −2 words`, or `no change`).
	public static func revisionSizeLabel(currentBody: String, revision: NoteRevision) -> String {
		let (added, removed) = wordDelta(currentBody: currentBody, revision: revision)
		if added == 0 && removed == 0 { return "no change" }
		if added > 0 && removed == 0 { return "+\(added) \(added == 1 ? "word" : "words")" }
		if removed > 0 && added == 0 { return "−\(removed) \(removed == 1 ? "word" : "words")" }
		return "+\(added) −\(removed) words"
	}
}
