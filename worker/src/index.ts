import { verifyBearerToken } from "./auth.ts";
import { LichenStore } from "./store.ts";
import type { MutationSource, NoteSpace, SyncRequest } from "./types.ts";
import { newUlid } from "./ulid.ts";
import { cutSourceUrl } from "./url.ts";

export { LichenStore };

const MAX_JSON_BODY_BYTES = 2 * 1024 * 1024;
const STORE_INSTANCE_NAME = "primary";

class HttpError extends Error {
	readonly status: number;

	constructor(message: string, status: number) {
		super(message);
		this.name = "HttpError";
		this.status = status;
	}
}

function jsonResponse(body: unknown, status = 200): Response {
	return Response.json(body, {
		status,
		headers: {
			"Cache-Control": "no-store",
		},
	});
}

async function readJsonBody<T>(request: Request): Promise<T> {
	// On a 413 the apps resend a sync batch one mutation at a time.
	if (Number(request.headers.get("Content-Length")) > MAX_JSON_BODY_BYTES) {
		throw new HttpError("Request body too large", 413);
	}
	try {
		return await request.json<T>();
	} catch {
		throw new HttpError("Invalid JSON body", 400);
	}
}

function getStore(ctx: ExecutionContext): DurableObjectStub<LichenStore> {
	return ctx.exports.LichenStore.getByName(STORE_INSTANCE_NAME);
}

function requireCutSourceUrl(raw: unknown, field: string): string {
	if (typeof raw !== "string" || raw.trim().length === 0) {
		throw new HttpError(`Missing ${field}`, 400);
	}
	const normalized = cutSourceUrl(raw);
	if (!normalized) {
		throw new HttpError(`Invalid ${field}: expected an http(s) URL`, 400);
	}
	return normalized;
}

function optionalString(raw: unknown): string | null {
	// A page's title can hold escape sequences that a terminal would run when `lichen ls` prints it.
	return typeof raw === "string" ? raw.replace(/\p{Cc}+/gu, " ").trim() || null : null;
}

function parseSpaceParam(value: string | null): NoteSpace | undefined {
	if (value === null || value === "") return undefined;
	if (value === "note" || value === "journal" || value === "cut") return value;
	throw new HttpError(`Invalid space parameter: ${value}`, 400);
}

function decodeSegment(raw: string): string {
	try {
		return decodeURIComponent(raw);
	} catch {
		throw new HttpError("Invalid URL encoding", 400);
	}
}

async function routeRequest(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
	const url = new URL(request.url);
	const method = request.method.toUpperCase();
	const path = url.pathname.replace(/\/+$/, "") || "/";

	const authorized = await verifyBearerToken(request.headers.get("Authorization"), env.AUTH_TOKEN);
	if (!authorized) {
		return jsonResponse({ error: "Unauthorized" }, 401);
	}

	const store = getStore(ctx);

	if (method === "POST" && path === "/sync") {
		const body = await readJsonBody<SyncRequest>(request);
		if (body.v !== 1) {
			throw new HttpError("Unsupported sync protocol version (expected v: 1)", 400);
		}
		const response = await store.sync(body);
		return jsonResponse(response);
	}

	// The phone's latest log, replaced whole each time.
	if (path === "/sessions" && method === "PUT") {
		const { sessions } = await readJsonBody<{ sessions?: unknown }>(request);
		if (!Array.isArray(sessions)) {
			throw new HttpError("Missing sessions", 400);
		}
		await store.putSessions(sessions);
		return jsonResponse({ ok: true });
	}
	if (path === "/sessions" && method === "GET") {
		return jsonResponse({ sessions: await store.getSessions() });
	}

	if (method === "GET" && path === "/notes") {
		const space = parseSpaceParam(url.searchParams.get("space"));
		const notes = await store.listNotes({ space });
		return jsonResponse({ notes });
	}

	const appendMatch = /^\/notes\/([^/]+)\/append$/.exec(path);
	if (method === "POST" && appendMatch?.[1]) {
		const slug = decodeSegment(appendMatch[1]);
		const body = await readJsonBody<{
			text?: string;
			journal_date?: string;
			mutation_id?: string;
			source?: MutationSource;
		}>(request);
		if (typeof body.text !== "string" || body.text.trim().length === 0) {
			throw new HttpError("Missing non-empty text", 400);
		}
		// By id where there is one, so appending to a trashed note restores it, as PUT does.
		const existing = await store.getNote(slug);
		const { result, note } = await store.applyMutation({
			mutation_id: body.mutation_id ?? newUlid(),
			op: "note.append",
			source: body.source ?? "cli",
			id: existing?.id,
			slug,
			journal_date: body.journal_date,
			text: body.text,
		});
		if (result.status === "error") {
			throw new HttpError(result.error ?? "Append failed", 400);
		}
		return jsonResponse({ result, note });
	}

	const noteMatch = /^\/notes\/([^/]+)$/.exec(path);
	if (noteMatch?.[1]) {
		const idOrSlug = decodeSegment(noteMatch[1]);
		if (method === "GET") {
			const note = await store.getNote(idOrSlug);
			if (!note) throw new HttpError("Note not found", 404);
			return jsonResponse({ note });
		}
		if (method === "PUT") {
			const body = await readJsonBody<{
				title?: string;
				body?: string;
				space?: NoteSpace;
				if_rev?: number;
				if_absent?: boolean;
				mutation_id?: string;
				source?: MutationSource;
			}>(request);
			if (body.if_rev !== undefined && !(Number.isInteger(body.if_rev) && body.if_rev >= 0)) {
				throw new HttpError("if_rev must be a non-negative integer", 400);
			}
			if (body.if_absent !== undefined && typeof body.if_absent !== "boolean") {
				throw new HttpError("if_absent must be a boolean", 400);
			}
			if (body.if_rev !== undefined && body.if_absent) {
				throw new HttpError("Pass if_rev or if_absent, not both", 400);
			}
			const put = await store.putNote(idOrSlug, {
				mutation_id: body.mutation_id ?? newUlid(),
				source: body.source ?? "cli",
				space: body.space,
				title: body.title,
				body: body.body,
				if_rev: body.if_rev,
				if_absent: body.if_absent,
			});
			if ("conflict" in put) {
				return jsonResponse({ error: put.conflict, current_rev: put.current_rev }, 409);
			}
			const { result, note } = put;
			if (result.status === "error") {
				throw new HttpError(result.error ?? "Upsert failed", 400);
			}
			return jsonResponse({ result, note });
		}
		if (method === "DELETE") {
			if (url.searchParams.get("permanent") !== "1") {
				throw new HttpError("Use /sync note.delete to trash a note, or ?permanent=1 to purge", 400);
			}
			const purge = await store.permanentDeleteNote(idOrSlug);
			if (!purge.ok) throw new HttpError(purge.error, purge.status);
			return jsonResponse({ deleted: true });
		}
	}

	if (method === "GET" && path === "/search") {
		const q = url.searchParams.get("q") ?? "";
		const space = parseSpaceParam(url.searchParams.get("space"));
		const limitParam = url.searchParams.get("limit");
		const limit = limitParam ? Number(limitParam) : undefined;
		const results = await store.searchNotes(q, {
			space,
			limit: limit && Number.isFinite(limit) ? limit : undefined,
		});
		return jsonResponse({ results });
	}

	const historyMatch = /^\/history\/([^/]+)$/.exec(path);
	if (method === "GET" && historyMatch?.[1]) {
		const idOrSlug = decodeSegment(historyMatch[1]);
		const history = await store.getHistory(idOrSlug);
		if (!history) throw new HttpError("Note not found", 404);
		return jsonResponse(history);
	}

	// Clients fetch and extract the article; the Worker only stores it, one Cut per source URL.
	if (method === "POST" && path === "/cut") {
		const body = await readJsonBody<{
			url?: string;
			title?: string;
			body_md?: string;
			author?: string | null;
			published_at?: string | null;
			link_only?: boolean;
			mutation_id?: string;
			source?: MutationSource;
		}>(request);
		const sourceUrl = requireCutSourceUrl(body.url, "url");
		if (typeof body.body_md !== "string") {
			throw new HttpError("Missing body_md (extract the article on the client)", 400);
		}
		const title = optionalString(body.title);
		if (!title) {
			throw new HttpError("Missing title", 400);
		}
		let publishedAt: string | null = null;
		const rawPublished = optionalString(body.published_at);
		if (rawPublished) {
			const ms = Date.parse(rawPublished);
			publishedAt = Number.isNaN(ms) ? null : new Date(ms).toISOString();
		}
		const { result, note, replaced } = await store.saveCut({
			mutation_id: body.mutation_id ?? newUlid(),
			source: body.source ?? "cli",
			source_url: sourceUrl,
			title,
			body: body.body_md,
			author: optionalString(body.author),
			published_at: publishedAt,
			link_only: body.link_only === true,
		});
		if (result.status === "error") {
			throw new HttpError(result.error ?? "Failed to save cut", 400);
		}
		const created = result.status === "applied" && !replaced;
		return jsonResponse({ result, note, replaced }, created ? 201 : 200);
	}

	return jsonResponse({ error: "Not found" }, 404);
}

export default {
	async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
		try {
			return await routeRequest(request, env, ctx);
		} catch (error) {
			if (error instanceof HttpError) {
				return jsonResponse({ error: error.message }, error.status);
			}
			const message = error instanceof Error ? error.message : String(error);
			console.error(
				JSON.stringify({
					message: "unhandled worker error",
					method: request.method,
					path: new URL(request.url).pathname,
					error: message,
				}),
			);
			return jsonResponse({ error: "Internal server error" }, 500);
		}
	},
} satisfies ExportedHandler<Env>;
