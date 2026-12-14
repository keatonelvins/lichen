import Foundation

/// A web link in a note's plain text. Links are found as a note is shown and never stored.
public struct NoteLink: Equatable, Sendable {
	/// Where the link sits in the text (UTF-16, as `NSString` counts).
	public let range: NSRange
	public let url: URL
	/// The part a blurred note keeps visible (`crowdsupply.com`), or `nil` when the link is shown whole.
	public let shortRange: NSRange?

	/// What a shortened link hides: everything around `shortRange`.
	public var hiddenRanges: [NSRange] {
		guard let shortRange else { return [] }
		return [
			NSRange(location: range.location, length: shortRange.location - range.location),
			NSRange(location: NSMaxRange(shortRange), length: NSMaxRange(range) - NSMaxRange(shortRange)),
		].filter { $0.length > 0 }
	}
}

public enum NoteLinks {
	/// `http(s)` links, plus bare domains like `mouthwash.studio` that Apple's detector misses.
	public static func find(in text: String) -> [NoteLink] {
		let ns = text as NSString
		let all = NSRange(location: 0, length: ns.length)
		var links: [NoteLink] = []
		for match in detector.matches(in: text, range: all) {
			guard let detected = match.url, ["http", "https"].contains(detected.scheme?.lowercased() ?? "") else { continue }
			let range = trimmingTrailingPunctuation(match.range, in: ns)
			let written = ns.substring(with: range)
			if !isSpelledOut(written), looksLikeFilename(written) { continue }
			// A link written without a scheme opens over https, whichever scheme the detector guessed.
			let url = !written.contains("://") ? URL(string: "https://\(written)") : range == match.range ? detected : URL(string: written)
			guard let url else { continue }
			links.append(NoteLink(range: range, url: url, shortRange: shortRange(of: written, at: range.location, url: url)))
		}
		for match in bareDomain.matches(in: text, range: all) {
			let range = trimmingTrailingPunctuation(match.range, in: ns)
			guard !links.contains(where: { NSIntersectionRange($0.range, range).length > 0 }) else { continue }
			let written = ns.substring(with: range)
			guard !looksLikeFilename(written), let url = URL(string: "https://\(written)") else { continue }
			links.append(NoteLink(range: range, url: url, shortRange: nil))
		}
		return links.sorted { $0.range.location < $1.range.location }
	}

	nonisolated(unsafe) private static let detector = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

	/// `name.tld` with an optional path, not inside an email address or a longer dotted word.
	nonisolated(unsafe) private static let bareDomain = try! NSRegularExpression(
		pattern: #"(?<![\w@./-])(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,24}(?:/[^\s<>"'`]*|(?![\w-]))"#,
		options: .caseInsensitive
	)

	/// Endings that are far more often file names than websites in notes (`SPEC.md`, `install.sh`, `Lichen.app`).
	private static let fileExtensions: Set<String> = [
		"md", "txt", "js", "ts", "tsx", "jsx", "json", "swift", "py", "rb", "rs", "go", "c", "h", "m", "cpp",
		"java", "kt", "png", "jpg", "jpeg", "gif", "webp", "svg", "pdf", "html", "css", "yml", "yaml", "toml",
		"lock", "zip", "tar", "gz", "csv", "log", "mov", "mp4", "mp3", "wav", "sh", "plist", "xml", "sql", "db",
		"sqlite", "dmg", "pkg", "app",
	]

	private static func isSpelledOut(_ written: String) -> Bool {
		let lower = written.lowercased()
		return lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www.")
	}

	private static func looksLikeFilename(_ written: String) -> Bool {
		let host = written.split(separator: "/", maxSplits: 1).first ?? ""
		return fileExtensions.contains(host.split(separator: ".").last?.lowercased() ?? "")
	}

	/// Drops sentence punctuation, and closing brackets the link didn't open: `(see foo.com/a_(b)).`
	private static func trimmingTrailingPunctuation(_ range: NSRange, in text: NSString) -> NSRange {
		let openers: [Character: Character] = [")": "(", "]": "[", "}": "{"]
		var range = range
		while range.length > 0, let last = text.substring(with: range).last, ".,;:!?'\")]}".contains(last) {
			if let opener = openers[last] {
				let written = text.substring(with: range)
				if written.filter({ $0 == opener }).count >= written.filter({ $0 == last }).count { break }
			}
			range.length -= 1
		}
		return range
	}

	/// Shortens only links written out in full: the scheme, `www.`, and anything past the first two
	/// path parts are hidden, so `https://www.github.com/eikopf/femto?tab=readme` shows as
	/// `github.com/eikopf/femto`. Bare domains are short already.
	private static func shortRange(of written: String, at location: Int, url: URL) -> NSRange? {
		guard isSpelledOut(written), var host = url.host?.lowercased() else { return nil }
		if host.hasPrefix("www.") {
			host.removeFirst(4)
		}
		// Longest first; a percent-encoded path may not match as written, so fall back to shorter forms.
		let segments = url.path.split(separator: "/").prefix(2)
		let candidates = (0...segments.count).reversed().map { ([host] + segments.prefix($0).map(String.init)).joined(separator: "/") }
		for visible in candidates {
			let within = (written as NSString).range(of: visible, options: .caseInsensitive)
			guard within.location != NSNotFound else { continue }
			return within.length < (written as NSString).length
				? NSRange(location: location + within.location, length: within.length)
				: nil
		}
		return nil
	}
}
