import Foundation

/// Minimal, GRDB-free web clipper client shared by the main app and Share Extension.
public struct ClipClient: Sendable {
	private let transport: any HTTPTransport

	public init(transport: any HTTPTransport = URLSessionTransport()) {
		self.transport = transport
	}

	/// Posts an article that was already extracted on this device. The Worker only stores it.
	public func postCut(
		_ article: ExtractedArticle,
		title: String? = nil,
		mutationID: String = ULID.generate(),
		credentials: LichenCredentials
	) async throws {
		let http = LichenHTTPClient(credentials: credentials, transport: transport)
		let data = try JSONEncoder().encode(
			CutRequestBody(article: article, title: title, mutationID: mutationID)
		)
		_ = try await http.sendRaw(path: "/cut", method: "POST", body: data)
	}

	/// Extract on this device and `POST /cut`.
	///
	/// When the App Group inbox is available the URL is written there **first**, so a share sheet
	/// that is dismissed or killed mid-extraction loses nothing; the entry is removed once the Cut
	/// is saved. The queued entry and the POST share one `mutationID`, so a timed-out but
	/// server-applied POST never duplicates a Cut when the main app retries it.
	///
	/// Returns `true` when the Cut was saved immediately, `false` when it is waiting in the inbox.
	/// Permanent payload/extraction failures remove the entry and propagate; auth/network failures
	/// preserve the queued entry so nothing is lost if the token needs re-entry.
	public func clipOrQueue(
		url: String,
		title: String? = nil,
		credentials: LichenCredentials?,
		inbox: ClipInbox?,
		extract: ArticleExtractor
	) async throws -> Bool {
		let mutationID = ULID.generate()
		var queuedInInbox = false
		if let inbox {
			do {
				_ = try inbox.enqueue(id: mutationID, url: url, title: title)
				queuedInInbox = true
			} catch {
				// If signed out, failing to persist offline is fatal; if signed in, still try direct POST.
				if credentials == nil { throw error }
			}
		}
		guard let credentials else {
			if !queuedInInbox { throw LichenAPIError.missingCredentials }
			return false
		}
		do {
			guard let pageURL = URL(string: url) else { throw ArticleExtractionError.invalidURL }
			let article = try await extract(pageURL)
			try await postCut(article, title: title, mutationID: mutationID, credentials: credentials)
			if queuedInInbox { try? inbox?.remove(id: mutationID) }
			return true
		} catch let apiError as LichenAPIError where apiError.isPermanentClientError {
			if queuedInInbox { try? inbox?.remove(id: mutationID) }
			throw apiError
		} catch let extractionError as ArticleExtractionError where extractionError.isPermanent {
			if queuedInInbox { try? inbox?.remove(id: mutationID) }
			throw extractionError
		} catch {
			// Offline, 401, slow page, or 5xx: keep the queued entry (if any) for the main app to retry.
			guard queuedInInbox else { throw error }
			return false
		}
	}
}

/// Wire format of `POST /cut`, shared by the Share Extension client and `LichenAPI`.
public struct CutRequestBody: Encodable, Sendable {
	public let url: String
	public let title: String
	public let body_md: String
	public let author: String?
	public let published_at: String?
	/// Sent only for a link-only Cut, so the Worker keeps any Cut already saved from this URL.
	public let link_only: Bool?
	public let mutation_id: String
	public let source: String

	static let maxBodyCharacters = 350_000

	public init(article: ExtractedArticle, title: String? = nil, mutationID: String) {
		let override = title?.trimmingCharacters(in: .whitespacesAndNewlines)
		self.url = article.url
		self.title = override.flatMap { $0.isEmpty ? nil : $0 } ?? article.title
		self.body_md = article.bodyMarkdown.count > Self.maxBodyCharacters
			? String(article.bodyMarkdown.prefix(Self.maxBodyCharacters)) + "\n\n[truncated]"
			: article.bodyMarkdown
		self.author = article.author
		self.published_at = article.publishedAt
		self.link_only = article.isLinkOnly ? true : nil
		self.mutation_id = mutationID
		self.source = "app"
	}
}
