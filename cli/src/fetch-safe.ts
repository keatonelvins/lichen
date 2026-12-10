const MAX_REDIRECTS = 5;
const DEFAULT_TIMEOUT_MS = 15_000;
const DEFAULT_MAX_BYTES = 5 * 1024 * 1024;
const USER_AGENT = "Lichen/1.0 (+https://lichen.keatonelvins.com)";

export class SafeFetchError extends Error {
	constructor(message: string) {
		super(message);
		this.name = "SafeFetchError";
	}
}

export function validateExternalUrl(rawUrl: string): URL {
	const trimmed = rawUrl.trim();
	const hasExplicitScheme = /^[a-z][a-z0-9+.-]*:(?!\d+([/?#]|$))/i.test(trimmed);
	const withScheme = hasExplicitScheme ? trimmed : `https://${trimmed}`;
	let parsed: URL;
	try {
		parsed = new URL(withScheme);
	} catch {
		throw new SafeFetchError("Invalid URL");
	}
	if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
		throw new SafeFetchError("Only http and https URLs are allowed");
	}
	if (parsed.username || parsed.password) {
		throw new SafeFetchError("URLs with embedded credentials are not allowed");
	}
	return parsed;
}

export interface SafeFetchResult {
	status: number;
	finalUrl: string;
	text: string;
}

function isTextContentType(raw: string | null): boolean {
	if (!raw) return true;
	const mime = raw.split(";")[0]?.trim().toLowerCase() ?? "";
	return (
		mime.length === 0 ||
		mime.startsWith("text/") ||
		mime === "application/xhtml+xml" ||
		mime === "application/xml" ||
		mime.endsWith("+xml")
	);
}

export async function safeFetchText(
	rawUrl: string,
	options?: {
		maxBytes?: number;
		fetchFn?: typeof fetch;
	},
): Promise<SafeFetchResult> {
	const fetchImpl = options?.fetchFn ?? fetch;
	const maxBytes = options?.maxBytes ?? DEFAULT_MAX_BYTES;

	let currentUrl = validateExternalUrl(rawUrl);

	for (let hop = 0; hop <= MAX_REDIRECTS; hop++) {
		const response = await fetchImpl(currentUrl.toString(), {
			method: "GET",
			redirect: "manual",
			signal: AbortSignal.timeout(DEFAULT_TIMEOUT_MS),
			headers: {
				"User-Agent": USER_AGENT,
				Accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.8",
			},
		});

		if (
			response.status === 301 ||
			response.status === 302 ||
			response.status === 303 ||
			response.status === 307 ||
			response.status === 308
		) {
			const location = response.headers.get("Location");
			await response.body?.cancel();
			if (!location) {
				throw new SafeFetchError(`Redirect (${response.status}) missing Location header`);
			}
			if (hop === MAX_REDIRECTS) {
				throw new SafeFetchError("Too many redirects");
			}
			currentUrl = validateExternalUrl(new URL(location, currentUrl).toString());
			continue;
		}

		const contentType = response.headers.get("Content-Type");
		if (response.status >= 200 && response.status < 300 && !isTextContentType(contentType)) {
			await response.body?.cancel();
			throw new SafeFetchError(`Unsupported content type: ${contentType}`);
		}

		const text = await readBoundedText(response, maxBytes);
		return {
			status: response.status,
			finalUrl: currentUrl.toString(),
			text,
		};
	}

	throw new SafeFetchError("Too many redirects");
}

async function readBoundedText(response: Response, maxBytes: number): Promise<string> {
	const contentLength = response.headers.get("Content-Length");
	if (contentLength) {
		const parsedLen = Number(contentLength);
		if (Number.isFinite(parsedLen) && parsedLen > maxBytes) {
			await response.body?.cancel();
			throw new SafeFetchError(`Upstream response exceeds ${maxBytes} bytes`);
		}
	}

	if (!response.body) return "";

	const reader = response.body.getReader();
	const decoder = new TextDecoder("utf-8");
	let totalBytes = 0;
	const chunks: string[] = [];

	try {
		while (true) {
			const { done, value } = await reader.read();
			if (done) break;
			if (!value) continue;
			totalBytes += value.byteLength;
			if (totalBytes > maxBytes) {
				await reader.cancel();
				throw new SafeFetchError(`Upstream response exceeds ${maxBytes} bytes`);
			}
			chunks.push(decoder.decode(value, { stream: true }));
		}
		chunks.push(decoder.decode());
		return chunks.join("");
	} finally {
		reader.releaseLock();
	}
}
