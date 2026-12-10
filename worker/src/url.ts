/** Query parameters that only track how a link was shared, never which page it is. */
const TRACKING_PARAM = /^(utm_.+|fbclid|gclid)$/i;

/**
 * `/document/d/<id>/…`, also under `/u/<n>/` (account) or a legacy `/a/<domain>/` prefix; published
 * `/document/d/e/…` ids are too short to match. The CLI (`cli/src/extract.ts`) and the apps
 * (`WebArticleExtractor.swift`) match Google Docs with the same pattern.
 */
const GOOGLE_DOC_PATH = /^(?:\/a\/[^/]+)?\/document(?:\/u\/\d+)?\/d\/([\w-]{20,})(?:\/|$)/;

/**
 * The source URL a Cut is stored and matched under, so clipping the same page again finds it.
 * A bare host (including `host:port`) gets `https://`; an anchor fragment and tracking parameters
 * are dropped (a `#/…` or `#!…` route is kept, since it names the page); a Google Doc collapses to
 * its `/edit` address whatever view, tab, or account it was shared from. Returns null for
 * non-http(s) URLs.
 * The Worker never fetches these URLs: articles are fetched and extracted by the clients.
 */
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

	if (!/^#[/!]/.test(parsed.hash)) parsed.hash = "";
	// Drop tracking and empty pairs from the raw query; `URLSearchParams` would re-encode the rest.
	const pairs = parsed.search.slice(1).split("&");
	const kept = pairs.filter(
		(pair) => pair !== "" && !TRACKING_PARAM.test(pair.split("=", 1)[0] ?? ""),
	);
	if (kept.length < pairs.length) parsed.search = kept.join("&");
	return parsed.toString();
}
