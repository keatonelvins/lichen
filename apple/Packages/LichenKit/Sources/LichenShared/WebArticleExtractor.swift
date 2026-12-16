import Foundation
import WebKit

/// The web view shares no logins with Safari, and defuddle runs apart from the page's own scripts. WebKit's
/// callbacks can't be cancelled, so every wait on one goes through `Abort.race`.
@MainActor
public enum WebArticleExtractor {
	public static let defaultTimeout: Duration = .seconds(25)

	public static func extract(from url: URL, timeout: Duration = defaultTimeout) async throws -> ExtractedArticle {
		guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host() != nil else {
			throw ArticleExtractionError.invalidURL
		}
		guard let docText = googleDocTextURL(url) else {
			return try await run(timeout: timeout) { webView in
				webView.load(URLRequest(url: url))
			}
		}
		var article = try await run(timeout: timeout, isGoogleDoc: true) { webView in
			webView.load(URLRequest(url: docText))
		}
		article.url = url.absoluteString
		return article
	}

	/// A Google Doc is drawn on a canvas, but its `/mobilebasic` page is plain HTML, as `/d/e/…` pages already are.
	/// Same pattern as `worker/src/url.ts` and `cli/src/extract.ts`.
	static func googleDocTextURL(_ url: URL) -> URL? {
		guard url.host()?.lowercased() == "docs.google.com",
		      let match = url.path().firstMatch(of: /^(?:\/a\/[^\/]+)?\/document(?:\/u\/\d+)?\/d\/([\w-]{20,})(?:\/|$)/)
		else { return nil }
		return URL(string: "https://docs.google.com/document/d/\(match.1)/mobilebasic")
	}

	/// For tests, which extract without a network.
	public static func extract(html: String, baseURL: URL, timeout: Duration = defaultTimeout) async throws -> ExtractedArticle {
		try await run(timeout: timeout) { webView in
			webView.loadHTMLString(html, baseURL: baseURL)
		}
	}

	// MARK: - Pipeline

	private static let contentWorld = WKContentWorld.world(name: "LichenArticleExtractor")

	/// Pages that build their article with JavaScript often have nothing to extract at `load`.
	/// When the first pass finds nothing, look again after each of these pauses.
	private static let lateRenderPauses: [Duration] = [.milliseconds(400), .milliseconds(800), .milliseconds(1600)]

	/// `isGoogleDoc`: a doc that isn't shared by link redirects off `docs.google.com` to sign in.
	private static func run(
		timeout: Duration,
		isGoogleDoc: Bool = false,
		startLoad: (WKWebView) -> WKNavigation?
	) async throws -> ExtractedArticle {
		let script = try defuddleSource() + "\n" + extractionScript

		let configuration = WKWebViewConfiguration()
		configuration.websiteDataStore = .nonPersistent()
		configuration.mediaTypesRequiringUserActionForPlayback = .all
		let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 1400), configuration: configuration)
		let abort = Abort()
		let loader = PageLoader()
		webView.navigationDelegate = loader

		let deadline = Task {
			try await Task.sleep(for: timeout)
			abort.fire(ArticleExtractionError.timedOut)
		}
		defer {
			deadline.cancel()
			webView.stopLoading()
			webView.navigationDelegate = nil
		}

		return try await withTaskCancellationHandler {
			try await abort.race { (finish: @escaping @MainActor (Result<Void, any Error>) -> Void) in
				loader.onFinish = finish
				_ = startLoad(webView)
			}
			if isGoogleDoc, webView.url?.host()?.lowercased() != "docs.google.com" {
				throw ArticleExtractionError.docNotShared
			}

			var pauses = lateRenderPauses[...]
			while true {
				let raw = try await evaluate(script, in: webView, abort: abort)
				if !raw.markdown.isEmpty {
					return article(from: raw, pageURL: webView.url)
				}
				guard let pause = pauses.popFirst() else {
					throw ArticleExtractionError.noContent
				}
				try await Task.sleep(for: pause)
			}
		} onCancel: {
			Task { @MainActor in abort.fire(CancellationError()) }
		}
	}

	/// What the extraction script hands back, already reduced to `Sendable` strings.
	private struct RawExtraction: Sendable {
		var title = ""
		var author = ""
		var published = ""
		var markdown = ""
		var url = ""
	}

	private static func evaluate(_ script: String, in webView: WKWebView, abort: Abort) async throws -> RawExtraction {
		try await abort.race { (finish: @escaping @MainActor (Result<RawExtraction, any Error>) -> Void) in
			webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: contentWorld) { result in
				switch result {
				case .failure(let error):
					finish(.failure(ArticleExtractionError.scriptFailed(error.localizedDescription)))
				case .success(let value):
					guard let fields = value as? [String: Any] else {
						finish(.failure(ArticleExtractionError.scriptFailed("unexpected result")))
						return
					}
					func text(_ key: String) -> String {
						(fields[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
					}
					finish(.success(RawExtraction(
						title: text("title"),
						author: text("author"),
						published: text("published"),
						markdown: text("markdown"),
						url: text("url")
					)))
				}
			}
		}
	}

	/// Runs in the same function as the defuddle bundle, which defines `Defuddle`. Google sends every link in a
	/// doc through `google.com/url?q=<target>`, so those are pointed back first.
	private static let extractionScript = """
	for (const link of document.querySelectorAll('a[href^="https://www.google.com/url?"]')) {
		const target = new URL(link.href).searchParams.get("q");
		if (target && (target.startsWith("https://") || target.startsWith("http://"))) {
			link.setAttribute("href", target);
		}
	}
	const parsed = new Defuddle(document, { markdown: true, url: document.URL }).parse();
	return {
		title: parsed.title || "",
		author: parsed.author || "",
		published: parsed.published || "",
		markdown: parsed.content || "",
		url: document.URL || ""
	};
	"""

	private static func article(from raw: RawExtraction, pageURL: URL?) -> ExtractedArticle {
		let webURL = pageURL.flatMap { $0.scheme?.hasPrefix("http") == true ? $0 : nil }
		let fallbackTitle = webURL?.host()?.replacing(/^www\./, with: "") ?? "Untitled"
		return ExtractedArticle(
			url: webURL?.absoluteString ?? raw.url,
			title: raw.title.isEmpty ? fallbackTitle : raw.title,
			author: raw.author.isEmpty ? nil : raw.author,
			publishedAt: raw.published.isEmpty ? nil : raw.published,
			bodyMarkdown: raw.markdown
		)
	}

	private static func defuddleSource() throws -> String {
		guard let fileURL = Bundle.module.url(forResource: "defuddle.full", withExtension: "js") else {
			throw ArticleExtractionError.scriptFailed("extractor script missing from bundle")
		}
		do {
			return try String(contentsOf: fileURL, encoding: .utf8)
		} catch {
			throw ArticleExtractionError.scriptFailed(error.localizedDescription)
		}
	}
}

/// Lets a deadline or cancellation end a wait on a WebKit callback, and every wait after it.
@MainActor
private final class Abort {
	private var error: (any Error)?
	private var fail: (@MainActor (any Error) -> Void)?

	func fire(_ error: any Error) {
		guard self.error == nil else { return }
		self.error = error
		fail?(error)
	}

	func race<Value: Sendable>(
		_ start: (@escaping @MainActor (Result<Value, any Error>) -> Void) -> Void
	) async throws -> Value {
		if let error { throw error }
		return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, any Error>) in
			var resumed = false
			let finish: @MainActor (Result<Value, any Error>) -> Void = { [weak self] result in
				guard !resumed else { return }
				resumed = true
				self?.fail = nil
				continuation.resume(with: result)
			}
			fail = { finish(.failure($0)) }
			start(finish)
		}
	}
}

@MainActor
private final class PageLoader: NSObject, WKNavigationDelegate {
	var onFinish: (@MainActor (Result<Void, any Error>) -> Void)?

	private func finish(_ result: Result<Void, any Error>) {
		onFinish?(result)
		onFinish = nil
	}

	func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
		finish(.success(()))
	}

	func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
		finish(.failure(ArticleExtractionError.loadFailed(error.localizedDescription)))
	}

	func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
		finish(.failure(ArticleExtractionError.loadFailed(error.localizedDescription)))
	}

	func webView(
		_ webView: WKWebView,
		decidePolicyFor navigationResponse: WKNavigationResponse
	) async -> WKNavigationResponsePolicy {
		guard navigationResponse.isForMainFrame else { return .allow }
		if let http = navigationResponse.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
			finish(.failure(ArticleExtractionError.httpStatus(http.statusCode)))
			return .cancel
		}
		// A PDF, image or download is not an article; rendering it as text would save garbage.
		if let mime = navigationResponse.response.mimeType?.lowercased(),
		   !(mime.contains("html") || mime.contains("xml") || mime == "text/plain")
		{
			finish(.failure(ArticleExtractionError.notAWebPage))
			return .cancel
		}
		return .allow
	}

	func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
		finish(.failure(ArticleExtractionError.loadFailed("web content process ended")))
	}
}
