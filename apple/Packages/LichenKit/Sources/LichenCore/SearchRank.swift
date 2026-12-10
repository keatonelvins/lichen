import Foundation

/// How well a `⌘K` query matches, best first. Every result kind (notes, pages, actions) is ranked on
/// the same scale, so a strong action match is never buried under a loose note match.
public enum SearchRank: Int, Comparable, Sendable {
	case exact
	case prefix
	/// Every query word starts a word in the text: `fell` → "grants & fellowships".
	case wordPrefix
	case substring
	/// Found in a note's body or author, or an action's keywords.
	case body
	/// The query's letters start successive words: `cu` → "clip url".
	case initials

	public static func < (lhs: SearchRank, rhs: SearchRank) -> Bool {
		lhs.rawValue < rhs.rawValue
	}

	/// A query trimmed, lowercased and split once, for ranking many texts against it.
	public struct Query: Sendable {
		let text: String
		let words: [Substring]
		/// The query's letters when it could be initials (one word, two or more letters).
		let initials: [Character]?

		public init(_ raw: String) {
			text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
			words = SearchRank.words(text)
			initials = text.count > 1 && !text.contains(" ") ? Array(text) : nil
		}
	}

	/// Ranks `text` as a title. Never returns `.body`; letters scattered across words don't match.
	public static func title(query: String, text: String) -> SearchRank? {
		title(query: Query(query), text: text)
	}

	public static func title(query: Query, text: String) -> SearchRank? {
		let q = query.text
		let t = text.lowercased()
		guard !q.isEmpty, !t.isEmpty else { return nil }
		if t == q { return .exact }
		if t.hasPrefix(q) { return .prefix }
		let textWords = words(t)
		if !query.words.isEmpty, query.words.allSatisfy({ word in textWords.contains { $0.hasPrefix(word) } }) {
			return .wordPrefix
		}
		if t.contains(q) { return .substring }
		if let initials = query.initials, isSubsequence(initials, of: textWords.compactMap(\.first)) { return .initials }
		return nil
	}

	private static func words(_ text: String) -> [Substring] {
		text.split { !$0.isLetter && !$0.isNumber }
	}

	private static func isSubsequence(_ needle: [Character], of haystack: [Character]) -> Bool {
		var remaining = needle[...]
		for character in haystack where character == remaining.first {
			remaining = remaining.dropFirst()
		}
		return remaining.isEmpty
	}
}
