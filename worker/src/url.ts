/** Query parameters that only track how a link was shared, never which page it is. */
const TRACKING_PARAM = /^(utm_.+|fbclid|gclid)$/i;

/** Skips published `/document/d/e/…` pages, whose `e` is too short. `WebArticleExtractor.swift` has a copy. */
export const GOOGLE_DOC_PATH = /^(?:\/a\/[^/]+)?\/document(?:\/u\/\d+)?\/d\/([\w-]{20,})(?:\/|$)/;

/** The URL a Cut is stored and matched under, so clipping the same page again finds it. */
export function cutSourceUrl(rawUrl: string): string | null {
	const trimmed = rawUrl.trim();
	if (trimmed.length === 0) return null;
	const hasExplicitScheme = /^[a-z][a-z0-9+.-]*:(?!\d+([/?#]|$))/i.test(trimmed);
	let parsed: URL;
	try {
		parsed = new URL(hasExplicitScheme ? trimmed : `https://${trimmed}`);
	} catch {
		return null;
	}
	if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
	if (parsed.username || parsed.password) return null;

	const docId =
		parsed.hostname === "docs.google.com" ? GOOGLE_DOC_PATH.exec(parsed.pathname)?.[1] : undefined;
	if (docId) return `https://docs.google.com/document/d/${docId}/edit`;

	// `#/…` and `#!…` are routes that name the page; any other fragment is an anchor.
	if (!/^#[/!]/.test(parsed.hash)) parsed.hash = "";
	// Drop tracking and empty pairs from the raw query; `URLSearchParams` would re-encode the rest.
	const pairs = parsed.search.slice(1).split("&");
	const kept = pairs.filter(
		(pair) => pair !== "" && !TRACKING_PARAM.test(pair.split("=", 1)[0] ?? ""),
	);
	if (kept.length < pairs.length) parsed.search = kept.join("&");
	return parsed.toString();
}
