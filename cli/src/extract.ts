import { Defuddle } from "defuddle/node";
import { parseHTML } from "linkedom";
import { SafeFetchError, safeFetchText, validateExternalUrl } from "./fetch-safe.ts";

export interface ExtractedArticle {
	url: string;
	title: string;
	author: string | null;
	published_at: string | null;
	body_md: string;
}

/**
 * Parse HTML via linkedom with the minimal DOM shims defuddle expects
 * (`styleSheets`, `defaultView.getComputedStyle`, `document.URL`).
 */
function parseDocument(html: string, url: string): Parameters<typeof Defuddle>[0] {
	const { document } = parseHTML(html);
	const mutable = document as unknown as {
		styleSheets?: unknown[];
		URL?: string;
		defaultView?: { getComputedStyle?: () => { display: string } };
	};
	if (!mutable.styleSheets) {
		mutable.styleSheets = [];
	}
	if (mutable.defaultView && !mutable.defaultView.getComputedStyle) {
		mutable.defaultView.getComputedStyle = () => ({ display: "" });
	}
	mutable.URL = url;
	unwrapGoogleRedirects(document);
	return document as unknown as Parameters<typeof Defuddle>[0];
}

/** Google Docs (and other Google pages) route every link through `google.com/url?q=<target>`. */
function unwrapGoogleRedirects(document: ReturnType<typeof parseHTML>["document"]): void {
	for (const link of document.querySelectorAll('a[href^="https://www.google.com/url?"]')) {
		const target = new URL(link.getAttribute("href") ?? "").searchParams.get("q");
		if (target && /^https?:\/\//i.test(target)) link.setAttribute("href", target);
	}
}

/** Same pattern as `worker/src/url.ts` and `WebArticleExtractor.swift`. */
const GOOGLE_DOC_PATH = /^(?:\/a\/[^/]+)?\/document(?:\/u\/\d+)?\/d\/([\w-]{20,})(?:\/|$)/;

/**
 * Google Docs draws a document on a canvas, so the editor's HTML holds no text to extract. The
 * same doc's `/mobilebasic` page is plain HTML for anyone the doc is shared with by link.
 * Returns null for anything but a Google Doc (published `/d/e/…` pages are already plain HTML).
 */
export function googleDocTextUrl(url: URL): URL | null {
	if (url.hostname !== "docs.google.com") return null;
	const id = GOOGLE_DOC_PATH.exec(url.pathname)?.[1];
	return id ? new URL(`https://docs.google.com/document/d/${id}/mobilebasic`) : null;
}

function normalizeDate(raw: string | undefined | null): string | null {
	if (!raw) return null;
	const trimmed = raw.trim();
	if (trimmed.length === 0) return null;
	const ms = Date.parse(trimmed);
	if (Number.isNaN(ms)) return null;
	return new Date(ms).toISOString();
}

function fallbackTitleFromUrl(url: string): string {
	try {
		const parsed = new URL(url);
		const seg = parsed.pathname.split("/").filter(Boolean).pop();
		if (seg) {
			const decoded = decodeURIComponent(seg)
				.replace(/\.[a-z0-9]{1,5}$/i, "")
				.replace(/[-_]+/g, " ")
				.trim();
			if (decoded.length > 0) {
				return decoded;
			}
		}
		return parsed.hostname.replace(/^www\./, "");
	} catch {
		return "Untitled";
	}
}

/**
 * Extract clean Markdown + metadata from an HTML string using defuddle + linkedom.
 */
export async function extractArticleFromHtml(html: string, url: string): Promise<ExtractedArticle> {
	const wrappedHtml = /<html[\s>]/i.test(html)
		? html
		: `<!doctype html><html><body><article>${html}</article></body></html>`;

	const doc = parseDocument(wrappedHtml, url);
	const result = await Defuddle(doc, url, {
		markdown: true,
		useAsync: false,
	});

	const title =
		result.title && result.title.trim().length > 0
			? result.title.trim()
			: fallbackTitleFromUrl(url);
	const author = result.author && result.author.trim().length > 0 ? result.author.trim() : null;
	const publishedAt = normalizeDate(result.published);
	const bodyMd = (result.content ?? "").trim();
	if (bodyMd.length === 0) {
		throw new SafeFetchError("No article content found on page");
	}

	return {
		url,
		title,
		author,
		published_at: publishedAt,
		body_md: bodyMd,
	};
}

/**
 * Fetch an external URL safely and extract a Cut article in clean Markdown.
 */
export async function clipUrl(
	rawUrl: string,
	options?: { fetchFn?: typeof fetch },
): Promise<ExtractedArticle> {
	const validated = validateExternalUrl(rawUrl);
	const docText = googleDocTextUrl(validated);
	const fetched = await safeFetchText((docText ?? validated).toString(), {
		fetchFn: options?.fetchFn,
	});

	if (fetched.status < 200 || fetched.status >= 300) {
		throw new SafeFetchError(`Upstream returned HTTP ${fetched.status}`);
	}
	if (!docText) {
		return extractArticleFromHtml(fetched.text, fetched.finalUrl);
	}
	// A doc that isn't shared by link redirects to Google's sign-in page.
	if (new URL(fetched.finalUrl).hostname !== "docs.google.com") {
		throw new SafeFetchError("Google Doc isn't shared with anyone who has the link");
	}
	const article = await extractArticleFromHtml(fetched.text, fetched.finalUrl);
	return { ...article, url: validated.toString() };
}
