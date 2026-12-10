import Foundation

/// An article reduced to clean Markdown on this device, ready to be stored as a Cut.
public struct ExtractedArticle: Codable, Sendable, Equatable {
	public var url: String
	public var title: String
	public var author: String?
	/// Publication date exactly as the page reported it; the Worker normalizes it.
	public var publishedAt: String?
	public var bodyMarkdown: String
	/// The page couldn't be extracted, so this keeps just its link. The Worker never lets one
	/// replace a Cut already saved from the same URL.
	public var isLinkOnly: Bool

	public init(
		url: String,
		title: String,
		author: String? = nil,
		publishedAt: String? = nil,
		bodyMarkdown: String,
		isLinkOnly: Bool = false
	) {
		self.url = url
		self.title = title
		self.author = author
		self.publishedAt = publishedAt
		self.bodyMarkdown = bodyMarkdown
		self.isLinkOnly = isLinkOnly
	}

	/// A Cut that keeps just the link, for a page that could not be extracted. Used by
	/// unattended paths (the offline inbox) so a clipped URL is never silently lost.
	public static func linkOnly(url: String, title: String?) -> ExtractedArticle {
		let host = URL(string: url)?.host()?.replacing(/^www\./, with: "")
		let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
		return ExtractedArticle(
			url: url,
			title: trimmed.flatMap { $0.isEmpty ? nil : $0 } ?? host ?? "Saved link",
			bodyMarkdown: "[\(url)](\(url))",
			isLinkOnly: true
		)
	}
}

public enum ArticleExtractionError: Error, LocalizedError, Sendable, Equatable {
	case invalidURL
	case timedOut
	case loadFailed(String)
	case httpStatus(Int)
	case notAWebPage
	case scriptFailed(String)
	case noContent
	/// Google sent the visitor to sign in: the doc isn't shared with anyone who has the link.
	case docNotShared

	/// The page itself is the problem, so retrying later cannot help.
	public var isPermanent: Bool {
		switch self {
		case .invalidURL, .noContent, .notAWebPage, .docNotShared: true
		case .httpStatus(let code): (400...499).contains(code) && code != 408 && code != 429
		case .timedOut, .loadFailed, .scriptFailed: false
		}
	}

	public var errorDescription: String? {
		switch self {
		case .invalidURL: "not a web address"
		case .timedOut: "page took too long to load"
		case .loadFailed(let reason): "couldn't load page: \(reason)"
		case .httpStatus(let code): "page returned http \(code)"
		case .notAWebPage: "not a readable web page"
		case .scriptFailed(let reason): "couldn't read page: \(reason)"
		case .noContent: "no article found on page"
		case .docNotShared: "google doc isn't shared with anyone who has the link"
		}
	}
}

/// Turns a web address into an `ExtractedArticle`. The app and Share Extension pass
/// `WebArticleExtractor.extract`; tests pass a stub.
public typealias ArticleExtractor = @Sendable (URL) async throws -> ExtractedArticle
