import Foundation
import LichenShared
import Testing

/// Runs the real extractor inside the app, proving the vendored defuddle script ships in the
/// app bundle and WebKit is usable from the app sandbox (package tests can't show either).
@MainActor
struct ArticleExtractorHostTests {
	@Test(.timeLimit(.minutes(1)))
	func `extractor finds its bundled script and extracts an article inside the app`() async throws {
		let html = """
		<!doctype html><html><head><title>Hosted Clip</title></head><body>
		<nav><a href="/">Home</a></nav>
		<article><h1>Hosted Clip</h1>
		<p>The share sheet and the palette both extract on the device, so this paragraph has to survive the trip through the bundled extractor intact.</p>
		<p>A second paragraph gives the extractor enough prose to treat this as the main content of the page.</p>
		</article></body></html>
		"""
		let article = try await WebArticleExtractor.extract(
			html: html,
			baseURL: URL(string: "https://example.org/hosted-clip")!
		)
		#expect(article.title == "Hosted Clip")
		#expect(article.bodyMarkdown.contains("extract on the device"))
		#expect(!article.bodyMarkdown.contains("<p>"))
	}
}
