import { randomUUID } from "node:crypto";
import type {
	NoteRecord,
	NoteRevisionRecord,
	NoteSession,
	NoteSpace,
	NoteSummary,
	SearchResult,
	SyncResponse,
} from "../../worker/src/types.ts";

export type { NoteRecord, NoteSpace };

const MAX_CUT_BODY_CHARS = 350_000;
const EXPORT_PAGE_LIMIT = 100;
const MAX_EXPORT_PAGES = 1_000;

/** An API call the server answered with an error; `status` is the HTTP status (401 when no token is set). */
export class LichenApiError extends Error {
	readonly status: number;

	constructor(message: string, status: number) {
		super(message);
		this.name = "LichenApiError";
		this.status = status;
	}
}

export class LichenClient {
	private readonly baseUrl: string;
	private readonly token: string;
	private readonly fetchImpl: typeof fetch;

	constructor(options: { url: string; token: string; fetchFn?: typeof fetch }) {
		if (!options.token) {
			throw new LichenApiError(
				"Missing Lichen API token. Set LICHEN_TOKEN or run `lichen auth --token-stdin`.",
				401,
			);
		}
		this.baseUrl = options.url;
		this.token = options.token;
		this.fetchImpl = options.fetchFn ?? fetch;
	}

	private async request<T>(path: string, init?: RequestInit): Promise<T> {
		const headers = new Headers(init?.headers);
		headers.set("Authorization", `Bearer ${this.token}`);
		if (init?.body && !headers.has("Content-Type")) {
			headers.set("Content-Type", "application/json");
		}
		let res: Response;
		try {
			res = await this.fetchImpl(`${this.baseUrl}${path}`, {
				...init,
				headers,
				signal: AbortSignal.timeout(30_000),
			});
		} catch (error) {
			const msg = error instanceof Error ? error.message : String(error);
			const cause =
				error instanceof Error && error.cause instanceof Error
					? `: ${error.cause.message}`
					: error instanceof Error && typeof error.cause === "string"
						? `: ${error.cause}`
						: "";
			throw new Error(`Network request failed (${this.baseUrl}${path}): ${msg}${cause}`);
		}

		const text = await res.text();
		if (text.length === 0) {
			if (!res.ok) throw new LichenApiError(`HTTP ${res.status}`, res.status);
			throw new Error("Server returned an empty response body");
		}

		let parsed: unknown;
		try {
			parsed = JSON.parse(text);
		} catch {
			if (!res.ok) {
				throw new LichenApiError(`HTTP ${res.status}: ${text.slice(0, 200)}`, res.status);
			}
			throw new Error("Invalid JSON response from server");
		}

		if (!res.ok) {
			const msg =
				parsed &&
				typeof parsed === "object" &&
				"error" in parsed &&
				typeof parsed.error === "string"
					? parsed.error
					: `HTTP ${res.status}`;
			throw new LichenApiError(msg, res.status);
		}
		return parsed as T;
	}

	async listNotes(space?: NoteSpace): Promise<NoteSummary[]> {
		const qs = space ? `?space=${encodeURIComponent(space)}` : "";
		const res = await this.request<{ notes: NoteSummary[] }>(`/notes${qs}`);
		return res.notes;
	}

	async getSessions(): Promise<NoteSession[]> {
		const res = await this.request<{ sessions: NoteSession[] }>("/sessions");
		return res.sessions;
	}

	async search(query: string, space?: NoteSpace, limit?: number): Promise<SearchResult[]> {
		const params = new URLSearchParams({ q: query });
		if (space) params.set("space", space);
		if (limit !== undefined) params.set("limit", String(limit));
		const res = await this.request<{ results: SearchResult[] }>(`/search?${params.toString()}`);
		return res.results;
	}

	async getNote(slug: string): Promise<NoteRecord> {
		const res = await this.request<{ note: NoteRecord }>(`/notes/${encodeURIComponent(slug)}`);
		return res.note;
	}

	async writeNote(
		slug: string,
		input: {
			body: string;
			title?: string;
			space?: NoteSpace;
			/** Fail with 409 unless the note is at exactly this rev. */
			if_rev?: number;
			/** Fail with 409 if a live or trashed note is already at this slug (or journal day). */
			if_absent?: boolean;
		},
	): Promise<NoteRecord> {
		const res = await this.request<{ note: NoteRecord }>(`/notes/${encodeURIComponent(slug)}`, {
			method: "PUT",
			body: JSON.stringify({
				...input,
				mutation_id: randomUUID(),
				source: "cli",
			}),
		});
		return res.note;
	}

	async appendNote(
		slug: string,
		text: string,
		options?: { journalDate?: string },
	): Promise<NoteRecord> {
		const res = await this.request<{ note: NoteRecord }>(
			`/notes/${encodeURIComponent(slug)}/append`,
			{
				method: "POST",
				body: JSON.stringify({
					text,
					journal_date: options?.journalDate,
					mutation_id: randomUUID(),
					source: "cli",
				}),
			},
		);
		return res.note;
	}

	/**
	 * Save an article that was already extracted on this machine as a Cut. Clipping a URL again
	 * overwrites its Cut; `replaced` says this request did that.
	 */
	async cut(article: {
		url: string;
		title: string;
		body_md: string;
		author?: string | null;
		published_at?: string | null;
	}): Promise<{ note: NoteRecord; replaced: boolean }> {
		const res = await this.request<{ note: NoteRecord; replaced: boolean }>("/cut", {
			method: "POST",
			body: JSON.stringify({
				...article,
				body_md:
					article.body_md.length > MAX_CUT_BODY_CHARS
						? `${article.body_md.slice(0, MAX_CUT_BODY_CHARS)}\n\n[truncated]`
						: article.body_md,
				mutation_id: randomUUID(),
				source: "cli",
			}),
		});
		return { note: res.note, replaced: res.replaced === true };
	}

	async getHistory(slug: string): Promise<{ note: NoteRecord; revisions: NoteRevisionRecord[] }> {
		return this.request(`/history/${encodeURIComponent(slug)}`);
	}

	/** Paginate all live notes through POST /sync so exports stay within Worker CPU/RPC budgets. */
	async exportNotes(): Promise<NoteRecord[]> {
		const byId = new Map<string, NoteRecord>();
		let sinceRev = 0;

		for (let pageIndex = 0; pageIndex < MAX_EXPORT_PAGES; pageIndex++) {
			const page = await this.request<SyncResponse>("/sync", {
				method: "POST",
				body: JSON.stringify({
					v: 1,
					since_rev: sinceRev,
					limit: EXPORT_PAGE_LIMIT,
					mutations: [],
				}),
			});
			for (const change of page.changes) {
				byId.set(change.data.id, change.data);
			}
			if (!page.has_more) {
				return Array.from(byId.values()).filter(
					(note) => note.deleted_at === null && note.purged_at === null,
				);
			}
			if (page.next_since_rev <= sinceRev) {
				throw new Error("Sync pagination cursor did not advance during export");
			}
			sinceRev = page.next_since_rev;
		}

		throw new Error(`Export exceeded ${MAX_EXPORT_PAGES} sync pages`);
	}
}
