import { SELF } from "cloudflare:test";
import { describe, expect, it } from "vite-plus/test";
import type { NoteRecord, NoteRevisionRecord, SyncResponse } from "../src/types.ts";
import cutRequest from "./fixtures/cut-request.json";
import cutResponse from "./fixtures/cut-response.json";
import syncRequest from "./fixtures/sync-request.json";
import syncResponse from "./fixtures/sync-response.json";

// The worker's half of the JSON contract with the Apple app. The request samples are what the app
// really sends, and `LichenKitTests/ContractTests.swift` decodes the response samples with the app's
// real types, so a renamed field fails one side or the other. Update both together.

async function post(path: string, body: unknown): Promise<Response> {
	return SELF.fetch(`https://lichen.test${path}`, {
		method: "POST",
		headers: {
			Authorization: "Bearer test-lichen-bearer-token-2026",
			"Content-Type": "application/json",
		},
		body: JSON.stringify(body),
	});
}

async function get<T>(path: string): Promise<T> {
	const res = await SELF.fetch(`https://lichen.test${path}`, {
		headers: { Authorization: "Bearer test-lichen-bearer-token-2026" },
	});
	return (await res.json()) as T;
}

/** Every key path in a JSON value, merging array elements: `mutations[].base_rev`. */
function keyPaths(value: unknown, prefix = ""): string[] {
	const paths = new Set<string>();
	const visit = (v: unknown, at: string) => {
		if (Array.isArray(v)) {
			for (const item of v) visit(item, `${at}[]`);
		} else if (v !== null && typeof v === "object") {
			for (const [key, child] of Object.entries(v)) {
				const path = at ? `${at}.${key}` : key;
				paths.add(path);
				visit(child, path);
			}
		}
	};
	visit(value, prefix);
	return [...paths].sort();
}

describe("JSON contract with the Apple app", () => {
	it("applies the app's /sync request and answers in the shape the app decodes", async () => {
		// The notes the app's request edits, reads, and deletes.
		const seeded = await post("/sync", {
			v: 1,
			since_rev: 0,
			mutations: [
				{
					mutation_id: "seed-edit",
					op: "note.upsert",
					id: "01CONTRACTEDIT",
					title: "Edit",
					body: "before",
				},
				{
					mutation_id: "seed-cut",
					op: "note.upsert",
					id: "01CONTRACTCUT",
					space: "cut",
					title: "Cut",
					body: "words",
					source_url: "https://example.com/cut",
					author: "Ada Lovelace",
					published_at: "2026-12-01T00:00:00.000Z",
				},
				{
					mutation_id: "seed-gone",
					op: "note.upsert",
					id: "01CONTRACTGONE",
					title: "Gone",
					body: "",
				},
			],
		});
		expect(seeded.status).toBe(200);

		const first = (await (await post("/sync", syncRequest)).json()) as SyncResponse;
		expect(first.results.map((r) => r.status)).toEqual([
			"applied",
			"applied",
			"applied",
			"applied",
		]);

		// Each field the app sends has to land, not just be accepted.
		const notes = new Map(first.changes.map((c) => [c.data.id, c.data] as [string, NoteRecord]));
		expect(notes.get("01CONTRACTNEW")).toMatchObject({
			slug: "contract-new",
			space: "note",
			title: "Contract New",
			body: "fresh",
		});
		expect(notes.get("01CONTRACTEDIT")).toMatchObject({ title: "Restored", body: "after" });
		expect(notes.get("01CONTRACTCUT")?.read_at).toBe("2026-12-05T12:00:00.000Z");
		expect(notes.get("01CONTRACTGONE")?.deleted_at).not.toBeNull();
		const history = await get<{ revisions: NoteRevisionRecord[] }>("/history/01CONTRACTEDIT");
		expect(history.revisions.some((r) => r.body === "before")).toBe(true);

		// A retry answers with duplicates (and `original_status`), the response the sample captures.
		const retry = (await (await post("/sync", syncRequest)).json()) as SyncResponse;
		expect(retry.results.map((r) => r.original_status)).toEqual([
			"applied",
			"applied",
			"applied",
			"applied",
		]);
		expect(keyPaths(retry)).toEqual(keyPaths(syncResponse));
	});

	it("saves the app's /cut request and answers in the shape the app decodes", async () => {
		const res = await post("/cut", cutRequest);
		expect(res.status).toBe(201);
		const body = (await res.json()) as { note: NoteRecord };
		expect(body.note).toMatchObject({
			space: "cut",
			title: "Essay",
			body: "# Essay\n\nwords",
			source_url: "https://example.com/essay",
			author: "Ada Lovelace",
		});
		expect(body.note.published_at).toMatch(/^2026-12-01/);
		expect(keyPaths(body)).toEqual(keyPaths(cutResponse));
	});
});
