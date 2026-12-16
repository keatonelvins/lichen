import { runInNewContext } from "node:vm";
import { Defuddle } from "defuddle/node";
import { parseHTML } from "linkedom";
import { GOOGLE_DOC_PATH } from "../../worker/src/url.ts";
import { SafeFetchError, safeFetchText, validateExternalUrl } from "./fetch-safe.ts";

export interface ExtractedArticle {
	url: string;
	title: string;
	author: string | null;
	/** As the page wrote it; the Worker normalizes it. */
	published_at: string | null;
	body_md: string;
}

/** linkedom's document plus the DOM properties defuddle reads and linkedom lacks. */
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

/** The Google Docs editor draws on a canvas; `/mobilebasic` is the same doc as HTML, if it's shared by link. */
export function googleDocTextUrl(url: URL): URL | null {
	if (url.hostname !== "docs.google.com") return null;
	const id = GOOGLE_DOC_PATH.exec(url.pathname)?.[1];
	return id ? new URL(`https://docs.google.com/document/d/${id}/mobilebasic`) : null;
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

export async function extractArticleFromHtml(
	html: string,
	url: string,
	timeout = 25_000,
): Promise<ExtractedArticle> {
	const wrappedHtml = /<html[\s>]/i.test(html)
		? html
		: `<!doctype html><html><body><article>${html}</article></body></html>`;

	const doc = parseDocument(wrappedHtml, url);
	const run = () => Defuddle(doc, url, { markdown: true, useAsync: false });
	// Parsing blocks the event loop, and a `vm` timeout is the only timer that can stop it.
	const result = await (runInNewContext("run()", { run }, { timeout }) as ReturnType<typeof run>);

	const title =
		result.title && result.title.trim().length > 0
			? result.title.trim()
			: fallbackTitleFromUrl(url);
	const author = result.author && result.author.trim().length > 0 ? result.author.trim() : null;
	const bodyMd = (result.content ?? "").trim();
	if (bodyMd.length === 0) {
		throw new SafeFetchError("No article content found on page");
	}

	return {
		url,
		title,
		author,
		published_at: result.published || null,
		body_md: bodyMd,
	};
}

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
	const plainText = fetched.isHtml ? "" : fetched.text.trim();
	if (plainText) {
		const url = fetched.finalUrl;
		const title = fallbackTitleFromUrl(url);
		return { url, title, author: null, published_at: null, body_md: plainText };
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
