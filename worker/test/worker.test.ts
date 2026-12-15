import { runInDurableObject, SELF } from "cloudflare:test";
import { exports } from "cloudflare:workers";
import { describe, expect, it } from "vite-plus/test";
import { initSchema } from "../src/schema.ts";
import type { NoteRecord, NoteRevisionRecord, SearchResult, SyncResponse } from "../src/types.ts";
import { cutSourceUrl } from "../src/url.ts";

const TOKEN = "test-lichen-bearer-token-2026";
const AUTH_HEADERS = {
	Authorization: `Bearer ${TOKEN}`,
	"Content-Type": "application/json",
};

async function api(path: string, init?: RequestInit): Promise<Response> {
	const headers = new Headers(AUTH_HEADERS);
	if (init?.headers) {
		for (const [k, v] of new Headers(init.headers).entries()) {
			headers.set(k, v);
		}
	}
	return SELF.fetch(`https://lichen.test${path}`, {
		...init,
		headers,
	});
}

describe("auth and health", () => {
	it("allows unauthenticated /health and rejects unauthorized requests", async () => {
		const health = await SELF.fetch("https://lichen.test/health");
		expect(health.status).toBe(200);
		expect(await health.json()).toEqual({ ok: true });

		const unauth = await SELF.fetch("https://lichen.test/notes");
		expect(unauth.status).toBe(401);

		const wrong = await SELF.fetch("https://lichen.test/notes", {
			headers: { Authorization: "Bearer wrong-token" },
		});
		expect(wrong.status).toBe(401);

		const ok = await api("/notes");
		expect(ok.status).toBe(200);
	});
});

describe("note sessions", () => {
	it("keeps only the phone's latest log", async () => {
		const line = {
			note: "01N1",
			space: "note",
			start: "2026-12-15T21:00:00.000Z",
			end: "2026-12-15T21:02:00.000Z",
			inserted: 12,
			deleted: 0,
		};
		const read = async () => (await api("/sessions")).json();
		expect(await read()).toEqual({ sessions: [] });

		const put = (body: unknown) => api("/sessions", { method: "PUT", body: JSON.stringify(body) });
		expect((await put({ sessions: [line] })).status).toBe(200);
		expect((await put({ sessions: [line, { ...line, note: "01N2" }] })).status).toBe(200);
		expect((await put({})).status).toBe(400);
		expect(await read()).toEqual({ sessions: [line, { ...line, note: "01N2" }] });
	});
});

describe("sync engine, validation, idempotency, and later-write-wins history", () => {
	it("isolates malformed mutations without poisoning valid siblings in a /sync batch", async () => {
		const res = await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [
					{
						mutation_id: "m-bad-space",
						op: "note.upsert",
						id: "01NOTE00000000000000009001",
						title: "Bad",
						space: "shelf",
					},
					{
						mutation_id: "m-bad-append",
						op: "note.append",
						slug: "journal",
						text: "missing local date",
					},
					{
						mutation_id: "m-good-sibling",
						op: "note.upsert",
						id: "01NOTE00000000000000009002",
						space: "note",
						title: "Good Sibling",
						body: "survived batch",
					},
					{
						// Builds from before notes were all Kozo still send a body face; it's ignored.
						mutation_id: "m-legacy-font",
						op: "note.upsert",
						id: "01NOTE00000000000000009003",
						space: "note",
						title: "Old Build",
						font: "bolex",
						body: "still saved",
					},
				],
			}),
		});
		expect(res.status).toBe(200);
		const data = (await res.json()) as SyncResponse;
		expect(data.results[0]?.status).toBe("error");
		expect(data.results[1]?.status).toBe("error");
		expect(data.results[2]?.status).toBe("applied");
		expect(data.results[3]?.status).toBe("applied");
		const legacy = (
			(await (await api("/notes/01NOTE00000000000000009003")).json()) as { note: NoteRecord }
		).note;
		expect(legacy.body).toBe("still saved");
		expect(legacy).not.toHaveProperty("font");

		const survived = (
			(await (await api("/notes/01NOTE00000000000000009002")).json()) as {
				note: NoteRecord;
			}
		).note;
		expect(survived.body).toBe("survived batch");
	});

	it("supports idempotent mutations and complete gap-free pagination", async () => {
		const store = exports.LichenStore.getByName("pagination-isolated");
		const sync1 = await store.sync({
			v: 1,
			since_rev: 0,
			mutations: [
				{
					mutation_id: "p-1",
					op: "note.upsert",
					id: "01PNOTE0000000000000000001",
					space: "note",
					title: "Now",
					body: "- finish worker",
				},
				{
					mutation_id: "p-2",
					op: "note.upsert",
					id: "journal:2026-12-03",
					space: "journal",
					title: "2026-12-03",
					body: "Quiet evening.",
				},
				{
					mutation_id: "p-3",
					op: "note.upsert",
					id: "01PNOTE0000000000000000002",
					space: "note",
					title: "Essays",
					body: "Long form prose.",
				},
				{
					mutation_id: "p-4",
					op: "note.upsert",
					id: "01PNOTE0000000000000000003",
					space: "cut",
					title: "Article",
					body: "Clipped markdown.",
				},
				{
					mutation_id: "p-5",
					op: "note.upsert",
					id: "01PNOTE0000000000000000004",
					space: "note",
					title: "Ideas",
					body: "- minimal",
				},
			],
		});
		expect(sync1.head_rev).toBe(5);
		expect(sync1.results.every((r) => r.status === "applied")).toBe(true);

		// Retry same mutation_id -> duplicate, head_rev unchanged
		const retry = await store.sync({
			v: 1,
			since_rev: 5,
			mutations: [
				{
					mutation_id: "p-1",
					op: "note.upsert",
					id: "01PNOTE0000000000000000001",
					title: "Now",
					body: "- finish worker",
				},
			],
		});
		expect(retry.results[0]?.status).toBe("duplicate");
		expect(retry.head_rev).toBe(5);

		// Paginate with limit=2 and verify exact completeness
		const pages: SyncResponse[] = [];
		let cursor = 0;
		for (let i = 0; i < 10; i++) {
			const page = await store.sync({ v: 1, since_rev: cursor, limit: 2 });
			pages.push(page);
			cursor = page.next_since_rev;
			if (!page.has_more) break;
		}
		expect(pages).toHaveLength(3);
		expect(pages[0]?.has_more).toBe(true);
		expect(pages[1]?.has_more).toBe(true);
		expect(pages[2]?.has_more).toBe(false);
		expect(cursor).toBe(sync1.head_rev);
		expect(pages.flatMap((p) => p.changes.map((c) => c.rev))).toEqual([1, 2, 3, 4, 5]);
	});

	it("never hijacks an existing note by slug when an explicit new id is supplied, and preserves overwritten body in history", async () => {
		const store = exports.LichenStore.getByName("id-and-lww-isolated");

		const r1 = await store.applyMutation({
			mutation_id: "hijack-1",
			op: "note.upsert",
			id: "01NOTE_A",
			space: "note",
			title: "todo",
			body: "original A",
		});
		expect(r1.note?.slug).toBe("todo");

		const r2 = await store.applyMutation({
			mutation_id: "hijack-2",
			op: "note.upsert",
			id: "01NOTE_B",
			space: "note",
			title: "todo",
			body: "separate B",
		});
		expect(r2.result.entity_id).toBe("01NOTE_B");
		expect(r2.note?.slug).toBe("todo-2");
		expect((await store.getNote("01NOTE_A"))?.body).toBe("original A");

		// Dual offline journal creation without base_rev: later write wins, loser saved as conflict revision
		await store.applyMutation({
			mutation_id: "j-dev-a",
			op: "note.upsert",
			id: "journal:2026-12-03",
			space: "journal",
			title: "2026-12-03",
			body: "morning from mac",
		});
		const jDevB = await store.applyMutation({
			mutation_id: "j-dev-b",
			op: "note.upsert",
			id: "journal:2026-12-03",
			space: "journal",
			title: "2026-12-03",
			body: "morning from iphone",
		});
		expect(jDevB.result.status).toBe("applied");
		expect(jDevB.note?.body).toBe("morning from iphone");
		const jHist = await store.getHistory("journal:2026-12-03");
		expect(
			jHist?.revisions.some((r) => r.source === "conflict" && r.body === "morning from mac"),
		).toBe(true);

		// Stale base_rev write: later write wins, overwritten server body preserved as conflict revision
		const baseRev = jDevB.note!.rev;
		await store.applyMutation({
			mutation_id: "j-dev-c1",
			op: "note.upsert",
			id: "journal:2026-12-03",
			body: "server edit",
			base_rev: baseRev,
		});
		const stale = await store.applyMutation({
			mutation_id: "j-dev-c2",
			op: "note.upsert",
			id: "journal:2026-12-03",
			body: "client stale edit",
			base_rev: baseRev,
		});
		expect(stale.result.status).toBe("applied");
		expect(stale.note?.body).toBe("client stale edit");
		const staleHist = await store.getHistory("journal:2026-12-03");
		expect(
			staleHist?.revisions.some((r) => r.source === "conflict" && r.body === "server edit"),
		).toBe(true);

		// Restore via snapshot_before: snapshots current body even within 5-minute interval
		const restored = await store.applyMutation({
			mutation_id: "j-restore-1",
			op: "note.upsert",
			id: "journal:2026-12-03",
			body: "server edit",
			base_rev: stale.note!.rev,
			snapshot_before: true,
		});
		expect(restored.note?.body).toBe("server edit");
		const afterRestore = await store.getHistory("journal:2026-12-03");
		expect(afterRestore?.revisions.some((r) => r.body === "client stale edit")).toBe(true);
		expect(afterRestore?.revisions[0]?.body).toBe("server edit");
	});

	it("enforces delete-vs-edit (with revision) and restricts permanent delete to trashed notes", async () => {
		const id = "01NOTE00000000000000000300";
		const createRes = await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [
					{
						mutation_id: "d-0",
						op: "note.upsert",
						id,
						space: "note",
						title: "Survive",
						body: "v0",
					},
				],
			}),
		});
		const rev0 = ((await createRes.json()) as SyncResponse).results[0]!.rev!;

		// Permanent delete on a LIVE note must be rejected with 400
		const badPerm = await api(`/notes/${id}?permanent=1`, { method: "DELETE" });
		expect(badPerm.status).toBe(400);

		// DELETE without permanent=1 is rejected with 400
		const badSoft = await api(`/notes/${id}`, { method: "DELETE" });
		expect(badSoft.status).toBe(400);

		// Ordering A: edit wins over stale delete
		await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [
					{ mutation_id: "d-1", op: "note.upsert", id, body: "v1", base_rev: rev0 },
					{ mutation_id: "d-2", op: "note.delete", id, base_rev: rev0 },
				],
			}),
		});
		const alive = ((await (await api(`/notes/${id}`)).json()) as { note: NoteRecord }).note;
		expect(alive.deleted_at).toBeNull();

		// Ordering B: delete via /sync then edit restores note AND records a revision
		await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [{ mutation_id: "d-soft-1", op: "note.delete", id, base_rev: alive.rev }],
			}),
		});
		const beforeHist = (await (await api(`/history/${id}`)).json()) as {
			revisions: NoteRevisionRecord[];
		};
		await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [{ mutation_id: "d-3", op: "note.upsert", id, body: "v2 restored" }],
			}),
		});
		const afterHist = (await (await api(`/history/${id}`)).json()) as {
			note: NoteRecord;
			revisions: NoteRevisionRecord[];
		};
		expect(afterHist.note.deleted_at).toBeNull();
		expect(afterHist.revisions.length).toBeGreaterThan(beforeHist.revisions.length);

		// Soft-delete then permanent purge succeeds and leaves a synced purged_at tombstone
		await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [
					{ mutation_id: "d-soft-2", op: "note.delete", id, base_rev: afterHist.note.rev },
				],
			}),
		});
		const okPerm = await api(`/notes/${id}?permanent=1`, { method: "DELETE" });
		expect(okPerm.status).toBe(200);
		expect((await api(`/notes/${id}`)).status).toBe(404);
	});

	it("never restores a trashed note for a body-face toggle an older build queued", async () => {
		const store = exports.LichenStore.getByName("legacy-font-trash");
		const id = "01LEGACYFONT00000000000001";
		const created = await store.applyMutation({
			mutation_id: "lf-1",
			op: "note.upsert",
			id,
			space: "note",
			title: "Face",
			body: "words",
		});
		await store.applyMutation({
			mutation_id: "lf-2",
			op: "note.delete",
			id,
			base_rev: created.note?.rev,
		});
		// What a pre-Kozo build sends for `font bolex`; the Worker no longer knows the field.
		const legacyToggle = {
			mutation_id: "lf-3",
			op: "note.upsert" as const,
			id,
			font: "bolex",
			base_rev: created.note?.rev,
		};
		const late = await store.applyMutation(legacyToggle);
		expect(late.result.status).toBe("ignored");
		expect((await store.getNote(id))?.deleted_at).not.toBeNull();
	});

	it("keeps a note's place by last edit when it is trashed and restored unchanged", async () => {
		const store = exports.LichenStore.getByName("trash-keeps-updated-at");
		const t0 = Date.parse("2026-12-01T10:00:00.000Z");
		const created = await store.applyMutation(
			{
				mutation_id: "keep-1",
				op: "note.upsert",
				id: "01KEEP",
				space: "note",
				title: "keep",
				body: "words",
			},
			{ nowMs: t0 },
		);
		const editedAt = created.note?.updated_at;
		const trashed = await store.applyMutation(
			{ mutation_id: "keep-2", op: "note.delete", id: "01KEEP", base_rev: created.note?.rev },
			{ nowMs: t0 + 60_000 },
		);
		expect(trashed.note?.deleted_at).toBe(new Date(t0 + 60_000).toISOString());
		expect(trashed.note?.updated_at).toBe(editedAt);

		// The app restores (and undoes a delete) by re-sending the note as it was.
		const restored = await store.applyMutation(
			{
				mutation_id: "keep-3",
				op: "note.upsert",
				id: "01KEEP",
				space: "note",
				slug: "keep",
				title: "keep",
				body: "words",
				base_rev: trashed.note?.rev,
			},
			{ nowMs: t0 + 120_000 },
		);
		expect(restored.note?.deleted_at).toBeNull();
		expect(restored.note?.updated_at).toBe(editedAt);

		// A real edit still moves it.
		const edited = await store.applyMutation(
			{
				mutation_id: "keep-4",
				op: "note.upsert",
				id: "01KEEP",
				body: "more words",
				base_rev: restored.note?.rev,
			},
			{ nowMs: t0 + 180_000 },
		);
		expect(edited.note?.updated_at).toBe(new Date(t0 + 180_000).toISOString());
	});

	it("enforces 5-minute snapshot interval and 30d/1y revision pruning rules", async () => {
		const store = exports.LichenStore.getByName("snapshot-pruning-isolated");
		const noteId = "01SNAP_TEST";
		const dayMs = 24 * 60 * 60 * 1000;
		const now = Date.UTC(2026, 11, 3, 12, 0, 0);

		await store.applyMutation(
			{
				mutation_id: "s-0",
				op: "note.upsert",
				id: noteId,
				space: "note",
				title: "Log",
				body: "y2-a",
			},
			{ nowMs: now - 400 * dayMs },
		);
		await store.applyMutation(
			{ mutation_id: "s-1", op: "note.upsert", id: noteId, body: "y2-b", base_rev: 1 },
			{ nowMs: now - 400 * dayMs + 6 * 60_000 },
		);
		await store.applyMutation(
			{ mutation_id: "s-2", op: "note.upsert", id: noteId, body: "d45-a", base_rev: 2 },
			{ nowMs: now - 45 * dayMs },
		);
		await store.applyMutation(
			{ mutation_id: "s-3", op: "note.upsert", id: noteId, body: "d45-b", base_rev: 3 },
			{ nowMs: now - 45 * dayMs + 10 * 60_000 },
		);
		await store.applyMutation(
			{ mutation_id: "s-4", op: "note.upsert", id: noteId, body: "today-a", base_rev: 4 },
			{ nowMs: now - 2 * 60_000 },
		);
		await store.applyMutation(
			{ mutation_id: "s-5", op: "note.upsert", id: noteId, body: "today-b", base_rev: 5 },
			{ nowMs: now },
		);

		const hist = await store.getHistory(noteId);
		const bodies = hist!.revisions.map((r) => r.body);
		expect(bodies).toContain("y2-b");
		expect(bodies).not.toContain("y2-a");
		expect(bodies).toContain("d45-b");
		expect(bodies).not.toContain("d45-a");
		expect(bodies).toContain("today-a");
		expect(bodies).not.toContain("today-b");
	});
});

describe("atomic append, slug normalization, FTS5 search, and cuts", () => {
	it("normalizes slugs consistently, rejects journal append without journal_date, and deduplicates retried append", async () => {
		const p1 = (await (
			await api("/notes/My%20Note", { method: "PUT", body: JSON.stringify({ body: "first" }) })
		).json()) as { note: NoteRecord };
		const p2 = (await (
			await api("/notes/My%20Note", { method: "PUT", body: JSON.stringify({ body: "second" }) })
		).json()) as { note: NoteRecord };
		expect(p1.note.slug).toBe("my-note");
		expect(p2.note.id).toBe(p1.note.id);
		expect(p2.note.slug).toBe("my-note");

		await api("/notes/todo-idemp", { method: "PUT", body: JSON.stringify({ body: "- milk" }) });
		await api("/notes/todo-idemp/append", {
			method: "POST",
			body: JSON.stringify({ text: "bread", mutation_id: "app-once-1" }),
		});
		const retryApp = (await (
			await api("/notes/todo-idemp/append", {
				method: "POST",
				body: JSON.stringify({ text: "bread", mutation_id: "app-once-1" }),
			})
		).json()) as { result: { status: string }; note: NoteRecord };
		expect(retryApp.result.status).toBe("duplicate");
		expect(retryApp.note.body).toBe("- milk\n- bread");

		const noDate = await api("/notes/journal/append", {
			method: "POST",
			body: JSON.stringify({ text: "hello" }),
		});
		expect(noDate.status).toBe(400);

		const withDate = (await (
			await api("/notes/journal/append", {
				method: "POST",
				body: JSON.stringify({ text: "Morning walk.", journal_date: "2026-12-04" }),
			})
		).json()) as { note: NoteRecord };
		expect(withDate.note.id).toBe("journal:2026-12-04");
		expect(withDate.note.body).toBe("Morning walk.");

		const searchRes = (await (await api("/search?q=Morning")).json()) as {
			results: SearchResult[];
		};
		expect(searchRes.results.some((r) => r.note.id === "journal:2026-12-04")).toBe(true);

		// Lists and search carry everything but the body; `GET /notes/:slug` has that.
		const hit = searchRes.results.find((r) => r.note.id === "journal:2026-12-04");
		expect(hit?.snippet).toContain("Morning");
		expect(hit?.note).not.toHaveProperty("body");
		const listed = (await (await api("/notes?space=journal")).json()) as { notes: object[] };
		expect(listed.notes.length).toBeGreaterThan(0);
		for (const note of listed.notes) {
			expect(note).toHaveProperty("slug");
			expect(note).not.toHaveProperty("body");
			expect(note).not.toHaveProperty("rowid");
		}
		const literal = (await (await api("/search?q=%2A%2A")).json()) as { results: SearchResult[] };
		expect(literal.results.every((r) => !("body" in r.note))).toBe(true);
	});

	it("moves a note's slug with its title, but not a journal day's", async () => {
		const store = exports.LichenStore.getByName("slug-follows-title");
		let n = 0;
		const slugAfter = async (fields: Record<string, unknown>) =>
			(await store.applyMutation({ mutation_id: `follow-${++n}`, op: "note.upsert", ...fields }))
				.note?.slug;

		await slugAfter({ id: "01OTHER", space: "note", title: "grants" });
		expect(await slugAfter({ id: "01FOLLOW", space: "note", title: "draft" })).toBe("draft");
		expect(await slugAfter({ id: "01FOLLOW", title: "Grants" })).toBe("grants-2");
		expect(await slugAfter({ id: "01FOLLOW", slug: "elsewhere", body: "x" })).toBe("grants-2");
		expect(await slugAfter({ id: "01FOLLOW", title: "2026-12-08" })).toBe("grants-2");
		expect(await slugAfter({ id: "01FOLLOW", title: "日本" })).toBe("untitled");
		expect(await slugAfter({ id: "01FOLLOW", title: "✨" })).toBe("untitled");
		expect(
			await slugAfter({ id: "journal:2026-12-01", space: "journal", title: "2026-12-01" }),
		).toBe("2026-12-01");
		expect(await slugAfter({ id: "journal:2026-12-01", title: "a good day" })).toBe("2026-12-01");
	});

	it("stores a pre-extracted Cut idempotently and rejects cuts without extracted content", async () => {
		const payload = {
			url: "example.org/quiet-computing",
			title: "Quiet Computing",
			body_md: "Software should stay silent.\n\n> Simplicity is about subtracting the obvious.",
			author: "Jane Doe",
			published_at: "Fri, 20 Nov 2026 12:00:00 GMT",
			mutation_id: "01CUTCLIENTEXTRACTED0000001",
			source: "app",
		};
		const first = await api("/cut", { method: "POST", body: JSON.stringify(payload) });
		expect(first.status).toBe(201);
		const { note } = (await first.json()) as { note: NoteRecord };
		expect(note.space).toBe("cut");
		expect(note).not.toHaveProperty("font");
		expect(note.title).toBe("Quiet Computing");
		expect(note.source_url).toBe("https://example.org/quiet-computing");
		expect(note.author).toBe("Jane Doe");
		expect(note.published_at).toBe("2026-11-20T12:00:00.000Z");
		expect(note.body).toContain("> Simplicity is about subtracting the obvious.");

		const retry = await api("/cut", { method: "POST", body: JSON.stringify(payload) });
		expect(retry.status).toBe(200);
		const retried = (await retry.json()) as { note: NoteRecord; result: { status: string } };
		expect(retried.result.status).toBe("duplicate");
		expect(retried.note.id).toBe(note.id);

		const bare = await api("/cut", {
			method: "POST",
			body: JSON.stringify({ url: "https://example.org/bare" }),
		});
		expect(bare.status).toBe(400);
		const untitled = await api("/cut", {
			method: "POST",
			body: JSON.stringify({ url: "https://example.org/bare", body_md: "text" }),
		});
		expect(untitled.status).toBe(400);
		const badScheme = await api("/cut", {
			method: "POST",
			body: JSON.stringify({ url: "file:///etc/passwd", title: "x", body_md: "text" }),
		});
		expect(badScheme.status).toBe(400);
	});

	it("overwrites the live Cut of a URL in place when it is clipped again", async () => {
		type CutResponse = { note: NoteRecord; replaced: boolean; result: { status: string } };
		const clip = async (payload: Record<string, unknown>) => {
			const res = await api("/cut", { method: "POST", body: JSON.stringify(payload) });
			return { status: res.status, ...((await res.json()) as CutResponse) };
		};

		const first = await clip({
			url: "https://example.net/travel?utm_source=newsletter&page=2#day-2",
			title: "Travel",
			body_md: "Day one.",
			mutation_id: "01CUTOVERWRITE000000000001",
			source: "app",
		});
		expect(first.status).toBe(201);
		expect(first.replaced).toBe(false);
		expect(first.note.source_url).toBe("https://example.net/travel?page=2");
		const { id } = first.note;

		await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [
					{
						mutation_id: "01CUTOVERWRITE0000000READ1",
						op: "note.upsert",
						id,
						read_at: "2026-12-07T00:00:00.000Z",
						base_rev: first.note.rev,
					},
				],
			}),
		});

		// Same page shared another way, with more text: same Cut, unread again, old text in history.
		const second = await clip({
			url: "example.net/travel?page=2&fbclid=abc",
			title: "Travel, updated",
			body_md: "Day one.\n\nDay two.",
			author: "A. Traveler",
			mutation_id: "01CUTOVERWRITE000000000002",
			source: "app",
		});
		expect(second.status).toBe(200);
		expect(second.replaced).toBe(true);
		expect(second.note).toMatchObject({
			id,
			slug: "travel-updated",
			title: "Travel, updated",
			body: "Day one.\n\nDay two.",
			author: "A. Traveler",
			read_at: null,
		});
		const history = (await (await api(`/history/${id}`)).json()) as {
			revisions: NoteRevisionRecord[];
		};
		const replaced = history.revisions.find((r) => r.body === "Day one.");
		expect(replaced?.title).toBe("Travel");
		expect(replaced?.source).toBe("app");
		expect(history.revisions.some((r) => r.source === "conflict")).toBe(false);
		const cuts = (await (await api("/notes?space=cut")).json()) as { notes: NoteRecord[] };
		expect(
			cuts.notes.filter((n) => n.source_url === "https://example.net/travel?page=2"),
		).toHaveLength(1);

		// A retry of the same request is a duplicate, not a second overwrite.
		const retried = await clip({
			url: "example.net/travel?page=2",
			title: "Travel, updated",
			body_md: "Day one.\n\nDay two.",
			mutation_id: "01CUTOVERWRITE000000000002",
			source: "app",
		});
		expect(retried.result.status).toBe("duplicate");
		expect(retried.replaced).toBe(false);
		expect(retried.note.id).toBe(id);

		// Re-clipping unchanged text from the CLI keeps the read state and the rev.
		await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [
					{
						mutation_id: "01CUTOVERWRITE0000000READ2",
						op: "note.upsert",
						id,
						read_at: "2026-12-07T01:00:00.000Z",
						base_rev: second.note.rev,
					},
				],
			}),
		});
		const read = (await (await api(`/notes/${id}`)).json()) as { note: NoteRecord };
		const unchanged = await clip({
			url: "https://example.net/travel?page=2",
			title: "Travel, updated",
			body_md: "Day one.\n\nDay two.",
			author: "A. Traveler",
			source: "cli",
		});
		expect(unchanged.replaced).toBe(true);
		expect(unchanged.note.read_at).toBe("2026-12-07T01:00:00.000Z");
		expect(unchanged.note.rev).toBe(read.note.rev);

		// A page that couldn't be extracted never replaces the Cut.
		const linkOnly = await clip({
			url: "https://example.net/travel?page=2",
			title: "example.net",
			body_md: "[https://example.net/travel?page=2](https://example.net/travel?page=2)",
			link_only: true,
			mutation_id: "01CUTOVERWRITE000000000003",
			source: "app",
		});
		expect(linkOnly.status).toBe(200);
		expect(linkOnly.replaced).toBe(false);
		expect(linkOnly.result.status).toBe("ignored");
		expect(linkOnly.note).toMatchObject({ id, body: "Day one.\n\nDay two." });

		// A trashed Cut is left in the trash; clipping the URL again starts a new one.
		await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [{ mutation_id: "01CUTOVERWRITE00000000DEL1", op: "note.delete", id }],
			}),
		});
		const fresh = await clip({
			url: "https://example.net/travel?page=2",
			title: "Travel",
			body_md: "Day one again.",
			source: "cli",
		});
		expect(fresh.status).toBe(201);
		expect(fresh.replaced).toBe(false);
		expect(fresh.note.id).not.toBe(id);
		const trashed = (await (await api(`/notes/${id}`)).json()) as { note: NoteRecord };
		expect(trashed.note.deleted_at).not.toBeNull();
		expect(trashed.note.body).toBe("Day one.\n\nDay two.");
	});

	it("canonicalizes Cut URLs without merging different pages or re-encoding the query", () => {
		expect(cutSourceUrl("example.com/a?id=1,2&utm_source=t#comments")).toBe(
			"https://example.com/a?id=1,2",
		);
		expect(cutSourceUrl("https://example.com/a?q=a%20b&fbclid=1")).toBe(
			"https://example.com/a?q=a%20b",
		);
		expect(cutSourceUrl("https://example.com/a?amp&utm_medium=x")).toBe(
			"https://example.com/a?amp",
		);
		expect(cutSourceUrl("https://example.com/a?utm_source=t&gclid=2")).toBe(
			"https://example.com/a",
		);
		expect(cutSourceUrl("https://example.com/a?b=1&utm_source=x&")).toBe(
			"https://example.com/a?b=1",
		);
		expect(cutSourceUrl("https://example.com/a?q=a%20b")).toBe("https://example.com/a?q=a%20b");
		// A hash route names the page; an anchor doesn't.
		expect(cutSourceUrl("https://example.com/#/post/1")).toBe("https://example.com/#/post/1");
		expect(cutSourceUrl("https://example.com/#!post/2")).toBe("https://example.com/#!post/2");
		expect(cutSourceUrl("https://example.com/post#section-2")).toBe("https://example.com/post");
		const doc = "1DocIdUsedOnlyInTests000000000000000000000";
		expect(cutSourceUrl(`https://docs.google.com/a/example.org/document/d/${doc}/edit`)).toBe(
			`https://docs.google.com/document/d/${doc}/edit`,
		);
		expect(cutSourceUrl("ftp://example.com/a")).toBeNull();
	});

	it("records what a re-clip replaces once, under its last writer, and only when the text changed", async () => {
		const stub = exports.LichenStore.getByName("cut-history-test");
		const url = "https://example.net/essay";
		const clip = (
			mutation_id: string,
			source: "app" | "cli",
			body: string,
			author: string | null = null,
		) =>
			stub.saveCut({
				mutation_id,
				source,
				source_url: url,
				title: "Essay",
				body,
				author,
				published_at: null,
				link_only: false,
			});

		const first = await clip("ch-1", "app", "Draft one.");
		const id = first.note!.id;
		// Edited in the app before the next clip, so the edit isn't in history yet.
		await stub.applyMutation({
			mutation_id: "ch-2",
			op: "note.upsert",
			source: "app",
			id,
			body: "Draft one, edited in the app.",
			base_rev: first.note!.rev,
		});
		await clip("ch-3", "cli", "Draft two.\n\nMore.");
		const afterCli = (await stub.getHistory(id))!.revisions;
		expect(afterCli.find((r) => r.body === "Draft one, edited in the app.")?.source).toBe("app");
		expect(afterCli.some((r) => r.source === "conflict")).toBe(false);

		// A quick CLI edit isn't in history yet; restoring in the app files it under the CLI.
		await stub.applyMutation({
			mutation_id: "ch-cli-edit",
			op: "note.upsert",
			source: "cli",
			id,
			body: "A quick CLI tweak.",
		});
		expect(
			(await stub.getHistory(id))!.revisions.some((r) => r.body === "A quick CLI tweak."),
		).toBe(false);
		const restored = await stub.applyMutation({
			mutation_id: "ch-restore",
			op: "note.upsert",
			source: "app",
			id,
			body: "Draft one, edited in the app.",
			snapshot_before: true,
		});
		expect(restored.note?.body).toBe("Draft one, edited in the app.");
		const afterRestore = (await stub.getHistory(id))!.revisions;
		expect(afterRestore.find((r) => r.body === "A quick CLI tweak.")?.source).toBe("cli");
		await clip("ch-3b", "cli", "Draft two.\n\nMore.");

		// Only the author changed, then the same text arrives with Windows line breaks: no new
		// history, and the Cut stays read. (Same writer as the last clip: a switch between the app
		// and the CLI records a snapshot for any note.)
		const before = (await stub.getHistory(id))!.revisions.length;
		const readAt = "2026-12-07T02:00:00.000Z";
		await stub.applyMutation({
			mutation_id: "ch-4",
			op: "note.upsert",
			source: "cli",
			id,
			read_at: readAt,
		});
		const authorOnly = await clip("ch-5", "cli", "Draft two.\n\nMore.", "Ada");
		expect(authorOnly.note?.author).toBe("Ada");
		expect(authorOnly.note?.read_at).toBe(readAt);
		const crlf = await clip("ch-6", "cli", "Draft two.\r\n\r\nMore.", "Ada");
		expect(crlf.note?.body).toBe("Draft two.\n\nMore.");
		expect(crlf.note?.read_at).toBe(readAt);
		expect(crlf.note?.rev).toBe(authorOnly.note?.rev);
		expect((await stub.getHistory(id))!.revisions).toHaveLength(before);

		// A retried link-only clip that created its own Cut answers duplicate, not ignored.
		const linkUrl = "https://example.net/unreadable";
		const linkOnly = {
			mutation_id: "ch-7",
			source: "app" as const,
			source_url: linkUrl,
			title: "example.net",
			body: `[${linkUrl}](${linkUrl})`,
			author: null,
			published_at: null,
			link_only: true,
		};
		const created = await stub.saveCut(linkOnly);
		expect(created.result.status).toBe("applied");
		const retried = await stub.saveCut(linkOnly);
		expect(retried.result.status).toBe("duplicate");
		expect(retried.note?.id).toBe(created.note?.id);
	});

	it("keys a Google Doc Cut by its document, whichever view, tab, or account it was shared from", async () => {
		const doc = "1DocIdUsedOnlyInTests000000000000000000000";
		const clip = async (url: string, body_md: string) =>
			(await (
				await api("/cut", {
					method: "POST",
					body: JSON.stringify({ url, title: "Weekend Away", body_md }),
				})
			).json()) as { note: NoteRecord; replaced: boolean };

		const first = await clip(
			`https://docs.google.com/document/d/${doc}/edit?tab=t.0#heading=h.abc123`,
			"Day one.",
		);
		expect(first.note.source_url).toBe(`https://docs.google.com/document/d/${doc}/edit`);
		const fromPhone = await clip(
			`https://docs.google.com/document/u/1/d/${doc}/mobilebasic`,
			"Day one. Day two.",
		);
		expect(fromPhone.replaced).toBe(true);
		expect(fromPhone.note.id).toBe(first.note.id);

		// A published-to-web doc (`/d/e/…`) is a different page; it keeps its own address.
		const published = await clip(
			"https://docs.google.com/document/d/e/2PACX-1vQabc/pub",
			"Day one.",
		);
		expect(published.note.source_url).toBe("https://docs.google.com/document/d/e/2PACX-1vQabc/pub");
	});

	it("keeps purged tombstones dead, re-initializes purged journal dates, and keeps conflict snapshots lossless", async () => {
		// 1. Purged regular note rejects late upsert and append
		const regularId = "01NOTE00000000000000000800";
		const createRes = await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [
					{
						mutation_id: "p-1",
						op: "note.upsert",
						id: regularId,
						space: "note",
						title: "Temp",
						body: "bye",
					},
				],
			}),
		});
		const rev1 = ((await createRes.json()) as SyncResponse).results[0]!.rev!;
		await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [{ mutation_id: "p-2", op: "note.delete", id: regularId, base_rev: rev1 }],
			}),
		});
		expect((await api(`/notes/${regularId}?permanent=1`, { method: "DELETE" })).status).toBe(200);

		const lateUpsert = (await (
			await api("/sync", {
				method: "POST",
				body: JSON.stringify({
					v: 1,
					since_rev: 0,
					mutations: [
						{
							mutation_id: "p-3",
							op: "note.upsert",
							id: regularId,
							body: "resurrect?",
							base_rev: rev1,
						},
						{ mutation_id: "p-4", op: "note.append", id: regularId, text: "more" },
					],
				}),
			})
		).json()) as SyncResponse;
		expect(lateUpsert.results[0]?.status).toBe("ignored");
		expect(lateUpsert.results[1]?.status).toBe("ignored");
		expect((await api(`/notes/${regularId}`)).status).toBe(404);

		// 2. Purged deterministic journal:YYYY-MM-DD cleanly re-initializes on fresh write/append without PK crash
		const jDay = "2026-12-09";
		const jId = `journal:${jDay}`;
		const j1 = (await (
			await api(`/notes/${jDay}`, {
				method: "PUT",
				body: JSON.stringify({ space: "journal", title: jDay, body: "first", mutation_id: "pj-1" }),
			})
		).json()) as { note: NoteRecord };
		expect(j1.note.id).toBe(jId);
		await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [{ mutation_id: "pj-2", op: "note.delete", id: jId, base_rev: j1.note.rev }],
			}),
		});
		expect((await api(`/notes/${jId}?permanent=1`, { method: "DELETE" })).status).toBe(200);

		// Stale edit onto purged journal is ignored, and retrying preserves original_status: "ignored"
		const staleJournal = (await (
			await api("/sync", {
				method: "POST",
				body: JSON.stringify({
					v: 1,
					since_rev: 0,
					mutations: [
						{
							mutation_id: "pj-3",
							op: "note.upsert",
							id: jId,
							body: "stale",
							base_rev: j1.note.rev,
						},
					],
				}),
			})
		).json()) as SyncResponse;
		expect(staleJournal.results[0]?.status).toBe("ignored");
		const staleJournalRetry = (await (
			await api("/sync", {
				method: "POST",
				body: JSON.stringify({
					v: 1,
					since_rev: 0,
					mutations: [
						{
							mutation_id: "pj-3",
							op: "note.upsert",
							id: jId,
							body: "stale",
							base_rev: j1.note.rev,
						},
					],
				}),
			})
		).json()) as SyncResponse;
		expect(staleJournalRetry.results[0]?.status).toBe("duplicate");
		expect(staleJournalRetry.results[0]?.original_status).toBe("ignored");

		// Fresh write (no base_rev) re-initializes without 500 PK error
		const freshJournal = await api(`/notes/${jDay}`, {
			method: "PUT",
			body: JSON.stringify({ space: "journal", title: jDay, body: "reborn", mutation_id: "pj-4" }),
		});
		expect(freshJournal.status).toBe(200);
		expect(((await freshJournal.json()) as { note: NoteRecord }).note.body).toBe("reborn");

		// Unversioned CLI PUT overwrites with a routine snapshot (not unprunable conflict)
		const cliPut = await api(`/notes/${jDay}`, {
			method: "PUT",
			body: JSON.stringify({ body: "cli rewrite", mutation_id: "pj-5" }),
		});
		expect(cliPut.status).toBe(200);
		const cliHist = (await (await api(`/history/${jId}`)).json()) as {
			revisions: NoteRevisionRecord[];
		};
		expect(cliHist.revisions.some((r) => r.body === "reborn" && r.source !== "conflict")).toBe(
			true,
		);
		expect(cliHist.revisions.some((r) => r.source === "conflict")).toBe(false);

		// 3. Explicit journal:id without space infers space = "journal"
		const stubSync = await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [{ mutation_id: "jf-1", op: "note.upsert", id: "journal:2026-12-10" }],
			}),
		});
		expect(stubSync.status).toBe(200);
		const stubNote = (
			(await (await api("/notes/journal:2026-12-10")).json()) as { note: NoteRecord }
		).note;
		expect(stubNote.space).toBe("journal");

		// 4. Stale cross-source write records conflict once (no duplicate prevBody), and conflict survives pruning
		const stub = exports.LichenStore.getByName("primary");
		const cid = "01NOTE00000000000000000801";
		const day0 = Date.UTC(2025, 0, 1, 12, 0, 0);
		const r0 = await stub.applyMutation(
			{
				mutation_id: "c-0",
				op: "note.upsert",
				source: "app",
				id: cid,
				space: "note",
				title: "T0",
				body: "B0",
			},
			{ nowMs: day0 },
		);
		const r1 = await stub.applyMutation(
			{
				mutation_id: "c-1",
				op: "note.upsert",
				source: "app",
				id: cid,
				body: "B1",
				base_rev: r0.result.rev,
			},
			{ nowMs: day0 + 60_000 },
		);
		await stub.applyMutation(
			{
				mutation_id: "c-2",
				op: "note.upsert",
				source: "cli",
				id: cid,
				body: "B2",
				base_rev: r0.result.rev,
			},
			{ nowMs: day0 + 120_000 },
		);
		// Trigger 400 days later to run retention pruner
		await stub.applyMutation(
			{
				mutation_id: "c-3",
				op: "note.upsert",
				source: "app",
				id: cid,
				title: "T3",
				base_rev: r1.result.rev,
			},
			{ nowMs: day0 + 400 * 86_400_000 },
		);
		const hist = await stub.getHistory(cid);
		const b1Revs = hist?.revisions.filter((r) => r.body === "B1") ?? [];
		expect(b1Revs).toHaveLength(1);
		expect(b1Revs[0]?.source).toBe("conflict");
		// Title-only stale write (c-3) also recorded conflict of T0/B2
		expect(
			hist?.revisions.some((r) => r.source === "conflict" && r.title === "T0" && r.body === "B2"),
		).toBe(true);
	});

	it("migrates a legacy pre-distill DO SQLite schema cleanly", async () => {
		const stub = exports.LichenStore.getByName("legacy-migration-test");
		await runInDurableObject(stub, async (_instance, state) => {
			const sql = state.storage.sql;
			sql.exec(`
				DROP TABLE IF EXISTS note_revisions;
				DROP TABLE IF EXISTS notes_fts;
				DROP TABLE IF EXISTS notes;
				CREATE TABLE notes (
					id TEXT PRIMARY KEY, slug TEXT NOT NULL,
					space TEXT NOT NULL CHECK (space IN ('note', 'journal', 'cut')),
					title TEXT NOT NULL, font TEXT NOT NULL DEFAULT 'kozo',
					body TEXT NOT NULL DEFAULT '', source_url TEXT, author TEXT, published_at TEXT,
					conflict_rev_id TEXT, body_rev INTEGER NOT NULL DEFAULT 0,
					rev INTEGER NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
					deleted_at TEXT, purged_at TEXT
				);
				CREATE TABLE note_rev_bodies (note_id TEXT, rev INTEGER, body TEXT, PRIMARY KEY (note_id, rev));
				CREATE TABLE note_revisions (
					id TEXT PRIMARY KEY, note_id TEXT NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL,
					source TEXT NOT NULL CHECK (source IN ('app', 'cli', 'conflict')),
					base_rev INTEGER, rev INTEGER NOT NULL, created_at TEXT NOT NULL
				);
				CREATE TABLE events (id TEXT PRIMARY KEY, title TEXT NOT NULL);
				CREATE TABLE rss_feeds (url TEXT PRIMARY KEY, title TEXT NOT NULL DEFAULT '');
				CREATE TABLE rss_items (id TEXT PRIMARY KEY, feed_url TEXT NOT NULL);
				CREATE TABLE rss_seen_guids (feed_url TEXT NOT NULL, guid TEXT NOT NULL, PRIMARY KEY (feed_url, guid));
				INSERT INTO notes (id, slug, space, title, font, body, conflict_rev_id, body_rev, rev, created_at, updated_at)
				VALUES ('01LEGACY000000000000000001', 'legacy', 'note', 'Legacy', 'kozo', 'hello', 'old-rev', 1, 1, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z');
				UPDATE sync_state SET head_rev = 1 WHERE id = 1;
			`);
			initSchema(sql);
			const tables = sql
				.exec<{ name: string }>("SELECT name FROM sqlite_master WHERE type = 'table'")
				.toArray()
				.map((r) => r.name);
			expect(tables).not.toContain("events");
			expect(tables).not.toContain("rss_feeds");
			expect(tables).not.toContain("rss_items");
			expect(tables).not.toContain("rss_seen_guids");
			expect(tables).not.toContain("note_rev_bodies");
		});

		const readBack = await stub.getNote("legacy");
		expect(readBack?.title).toBe("Legacy");
		const updated = await stub.applyMutation({
			mutation_id: "leg-1",
			op: "note.upsert",
			id: "01LEGACY000000000000000001",
			body: "updated on migrated schema",
			base_rev: 0,
		});
		expect(updated.result.status).toBe("applied");
		const hist = await stub.getHistory("01LEGACY000000000000000001");
		expect(hist?.revisions.some((r) => r.source === "conflict" && r.body === "hello")).toBe(true);
		expect(readBack?.read_at).toBeNull();
	});

	it("drops the per-note font column from a live schema, keeping search on the same rows", async () => {
		const stub = exports.LichenStore.getByName("font-drop-migration-test");
		await runInDurableObject(stub, async (_instance, state) => {
			const sql = state.storage.sql;
			sql.exec(`
				DELETE FROM notes_fts;
				DROP TABLE notes;
				CREATE TABLE notes (
					id TEXT PRIMARY KEY,
					slug TEXT NOT NULL,
					space TEXT NOT NULL CHECK (space IN ('note', 'journal', 'cut')),
					title TEXT NOT NULL,
					font TEXT NOT NULL DEFAULT 'kozo' CHECK (font IN ('kozo', 'bolex')),
					body TEXT NOT NULL DEFAULT '',
					source_url TEXT,
					author TEXT,
					published_at TEXT,
					read_at TEXT,
					rev INTEGER NOT NULL,
					created_at TEXT NOT NULL,
					updated_at TEXT NOT NULL,
					deleted_at TEXT,
					purged_at TEXT
				);
				CREATE UNIQUE INDEX idx_notes_slug_live ON notes(slug) WHERE deleted_at IS NULL;
				CREATE INDEX idx_notes_rev ON notes(rev);
				CREATE INDEX idx_notes_space_updated ON notes(space, updated_at DESC) WHERE deleted_at IS NULL;
				CREATE INDEX idx_notes_cut_source ON notes(source_url, updated_at DESC) WHERE space = 'cut' AND deleted_at IS NULL;
				CREATE INDEX idx_notes_trash ON notes(deleted_at) WHERE deleted_at IS NOT NULL AND purged_at IS NULL;
				-- Rowids with gaps, as a library with deleted rows has, so a renumbered table would mis-map search.
				INSERT INTO notes (rowid, id, slug, space, title, font, body, rev, created_at, updated_at)
				VALUES
					(5, '01FONTDROP0000000000000001', 'plain', 'note', 'Plain', 'kozo', 'kestrel over the marsh', 1, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z'),
					(9, '01FONTDROP0000000000000002', 'essay', 'cut', 'Essay', 'bolex', 'heron in the reeds', 2, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z');
				INSERT INTO notes_fts (rowid, title, body) SELECT rowid, title, body FROM notes;
				UPDATE sync_state SET head_rev = 2 WHERE id = 1;
			`);
			initSchema(sql);
			const columns = sql
				.exec<{ name: string }>("PRAGMA table_info(notes)")
				.toArray()
				.map((c) => c.name);
			expect(columns).not.toContain("font");
			// Running it again on the migrated table is a no-op.
			initSchema(sql);
		});

		const essay = await stub.getNote("essay");
		expect(essay?.body).toBe("heron in the reeds");
		expect(essay).not.toHaveProperty("font");
		const found = await stub.searchNotes("heron");
		expect(found.map((r) => r.note.slug)).toEqual(["essay"]);
		const edited = await stub.applyMutation({
			mutation_id: "fd-1",
			op: "note.upsert",
			id: "01FONTDROP0000000000000001",
			body: "kestrel and a wren",
			base_rev: 1,
		});
		expect(edited.result.status).toBe("applied");
		expect((await stub.searchNotes("wren")).map((r) => r.note.slug)).toEqual(["plain"]);
	});

	it("syncs read_at without bumping updated_at or history, and auto-purges trash after 1 year", async () => {
		const stub = exports.LichenStore.getByName("read-and-trash-test");
		const day0 = Date.UTC(2025, 0, 1, 12, 0, 0);

		const created = await stub.applyMutation(
			{
				mutation_id: "rt-1",
				op: "note.upsert",
				id: "01CUTREAD00000000000000001",
				space: "cut",
				title: "Long Essay",
				body: "Body text.",
			},
			{ nowMs: day0 },
		);
		const origUpdated = created.note!.updated_at;
		const origRev = created.note!.rev;

		// Marking read updates read_at + rev without bumping updated_at or creating a revision
		const markedRead = await stub.applyMutation(
			{
				mutation_id: "rt-2",
				op: "note.upsert",
				id: "01CUTREAD00000000000000001",
				read_at: "2025-01-02T00:00:00.000Z",
				base_rev: origRev,
			},
			{ nowMs: day0 + 86_400_000 },
		);
		expect(markedRead.note?.read_at).toBe("2025-01-02T00:00:00.000Z");
		expect(markedRead.note?.updated_at).toBe(origUpdated);
		expect(markedRead.note?.rev).toBeGreaterThan(origRev);
		expect((await stub.getHistory("01CUTREAD00000000000000001"))?.revisions).toHaveLength(1);

		// Marking unread clears read_at via explicit null
		const markedUnread = await stub.applyMutation(
			{
				mutation_id: "rt-3",
				op: "note.upsert",
				id: "01CUTREAD00000000000000001",
				read_at: null,
				base_rev: markedRead.note!.rev,
			},
			{ nowMs: day0 + 2 * 86_400_000 },
		);
		expect(markedUnread.note?.read_at).toBeNull();
		expect(markedUnread.note?.updated_at).toBe(origUpdated);

		// A late read_at mutation on a trashed Cut must NOT resurrect it
		await stub.applyMutation(
			{ mutation_id: "rt-del", op: "note.delete", id: "01CUTREAD00000000000000001" },
			{ nowMs: day0 + 3 * 86_400_000 },
		);
		const lateRead = await stub.applyMutation(
			{
				mutation_id: "rt-late-read",
				op: "note.upsert",
				id: "01CUTREAD00000000000000001",
				read_at: "2025-01-03T00:00:00.000Z",
			},
			{ nowMs: day0 + 4 * 86_400_000 },
		);
		expect(lateRead.result.status).toBe("ignored");
		expect(lateRead.note?.deleted_at).not.toBeNull();

		// Soft-delete two notes at day0 and day0 + 200d; sync at day0 + 370d purges only the >365d one
		await stub.applyMutation(
			{
				mutation_id: "tr-1",
				op: "note.upsert",
				id: "01OLDTRASH0000000000000001",
				title: "Old",
				body: "secret",
			},
			{ nowMs: day0 },
		);
		await stub.applyMutation(
			{ mutation_id: "tr-2", op: "note.delete", id: "01OLDTRASH0000000000000001" },
			{ nowMs: day0 },
		);
		await stub.applyMutation(
			{
				mutation_id: "tr-3",
				op: "note.upsert",
				id: "01NEWTRASH0000000000000001",
				title: "Recent",
				body: "keep",
			},
			{ nowMs: day0 + 200 * 86_400_000 },
		);
		await stub.applyMutation(
			{ mutation_id: "tr-4", op: "note.delete", id: "01NEWTRASH0000000000000001" },
			{ nowMs: day0 + 200 * 86_400_000 },
		);

		const syncRes = await stub.sync({ v: 1, since_rev: 0 }, { nowMs: day0 + 370 * 86_400_000 });
		const oldChange = syncRes.changes.find((c) => c.data.id === "01OLDTRASH0000000000000001");
		const newChange = syncRes.changes.find((c) => c.data.id === "01NEWTRASH0000000000000001");
		expect(oldChange?.data.purged_at).not.toBeNull();
		expect(oldChange?.data.body).toBe("");
		expect(newChange?.data.deleted_at).not.toBeNull();
		expect(newChange?.data.purged_at).toBeNull();
		expect(newChange?.data.body).toBe("keep");
	});
});

describe("PUT /notes/:slug preconditions and CLI overwrite snapshots", () => {
	async function put(slug: string, payload: Record<string, unknown>): Promise<Response> {
		return api(`/notes/${slug}`, { method: "PUT", body: JSON.stringify(payload) });
	}

	async function noteRev(slug: string): Promise<number> {
		return ((await (await api(`/notes/${slug}`)).json()) as { note: NoteRecord }).note.rev;
	}

	it("keeps every body that back-to-back CLI writes replace", async () => {
		for (const body of ["one", "two", "three", "four"]) {
			expect((await put("rapid-cli", { body, source: "cli" })).status).toBe(200);
		}
		const hist = (await (await api("/history/rapid-cli")).json()) as {
			note: NoteRecord;
			revisions: NoteRevisionRecord[];
		};
		expect(hist.note.body).toBe("four");
		const kept = new Set(hist.revisions.map((r) => r.body));
		for (const body of ["one", "two", "three"]) expect(kept.has(body)).toBe(true);
		expect(hist.revisions.some((r) => r.source === "conflict")).toBe(false);
	});

	it("writes only when if_rev matches, and reports the current rev when it doesn't", async () => {
		expect((await put("guarded", { body: "base" })).status).toBe(200);
		const rev = await noteRev("guarded");

		const ok = await put("guarded", { body: "agent edit", if_rev: rev });
		expect(ok.status).toBe(200);
		const after = ((await ok.json()) as { note: NoteRecord }).note;
		expect(after.body).toBe("agent edit");

		const stale = await put("guarded", { body: "stale edit", if_rev: rev });
		expect(stale.status).toBe(409);
		const conflict = (await stale.json()) as { error: string; current_rev: number };
		expect(conflict.current_rev).toBe(after.rev);
		expect(conflict.error).toContain(`changed since rev ${rev}`);
		expect(await noteRev("guarded")).toBe(after.rev);

		const missing = await put("never-made", { body: "x", if_rev: 1 });
		expect(missing.status).toBe(409);
		expect(((await missing.json()) as { error: string }).error).toContain("does not exist");
		expect((await api("/notes/never-made")).status).toBe(404);
	});

	it("treats a retried mutation_id as a duplicate instead of a conflict", async () => {
		expect((await put("retried", { body: "base" })).status).toBe(200);
		const rev = await noteRev("retried");
		const payload = { body: "once", if_rev: rev, mutation_id: "put-retry-1" };
		expect((await put("retried", payload)).status).toBe(200);
		const retry = await put("retried", payload);
		expect(retry.status).toBe(200);
		expect(((await retry.json()) as { result: { status: string } }).result.status).toBe(
			"duplicate",
		);
	});

	it("creates with if_absent only when no live or trashed note has the slug", async () => {
		const created = await put("fresh-slug", { body: "new", if_absent: true });
		expect(created.status).toBe(200);
		const note = ((await created.json()) as { note: NoteRecord }).note;

		const again = await put("fresh-slug", { body: "clobber", if_absent: true });
		expect(again.status).toBe(409);
		expect(((await again.json()) as { error: string }).error).toContain("already exists");

		await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [{ mutation_id: "trash-fresh", op: "note.delete", id: note.id }],
			}),
		});
		const trashed = await put("fresh-slug", { body: "clobber", if_absent: true });
		expect(trashed.status).toBe(409);
		expect(((await trashed.json()) as { error: string }).error).toContain("in the trash");
	});

	it("writes a journal day by its id, even when a regular note holds the date slug", async () => {
		const day = "2026-11-30";
		const squatter = await put(day, { space: "note", body: "regular note" });
		expect(((await squatter.json()) as { note: NoteRecord }).note.id).not.toBe(`journal:${day}`);

		const created = await put(day, { space: "journal", body: "first", if_absent: true });
		expect(created.status).toBe(200);
		const journal = ((await created.json()) as { note: NoteRecord }).note;
		expect(journal.id).toBe(`journal:${day}`);
		expect(journal.slug).toBe(`${day}-2`);
		expect(journal.title).toBe(day);

		const guarded = await put(day, { space: "journal", body: "second", if_rev: journal.rev });
		expect(guarded.status).toBe(200);
		expect(((await guarded.json()) as { note: NoteRecord }).note.id).toBe(`journal:${day}`);
		expect((await put(day, { space: "journal", body: "x", if_absent: true })).status).toBe(409);
		expect(((await (await api(`/notes/${day}`)).json()) as { note: NoteRecord }).note.body).toBe(
			"regular note",
		);
	});

	it("re-initializes a purged journal day through PUT", async () => {
		const day = "2026-11-29";
		const id = `journal:${day}`;
		expect((await put(day, { space: "journal", body: "gone soon" })).status).toBe(200);
		await api("/sync", {
			method: "POST",
			body: JSON.stringify({
				v: 1,
				since_rev: 0,
				mutations: [{ mutation_id: "trash-day", op: "note.delete", id }],
			}),
		});
		expect(
			(await api(`/notes/${encodeURIComponent(id)}?permanent=1`, { method: "DELETE" })).status,
		).toBe(200);

		const reborn = await put(day, { space: "journal", body: "fresh", if_absent: true });
		expect(reborn.status).toBe(200);
		const note = ((await reborn.json()) as { note: NoteRecord }).note;
		expect(note).toMatchObject({ id, body: "fresh", deleted_at: null, purged_at: null });
	});

	it("rejects malformed preconditions", async () => {
		expect((await put("bad-pre", { body: "x", if_rev: "3" })).status).toBe(400);
		expect((await put("bad-pre", { body: "x", if_rev: -1 })).status).toBe(400);
		expect((await put("bad-pre", { body: "x", if_absent: "yes" })).status).toBe(400);
		expect((await put("bad-pre", { body: "x", if_rev: 1, if_absent: true })).status).toBe(400);
		expect((await api("/notes/bad-pre")).status).toBe(404);
	});
});
