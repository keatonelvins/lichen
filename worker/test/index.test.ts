import { SELF } from "cloudflare:test";
import { expect, it } from "vite-plus/test";
import type { NoteRecord, SyncMutation } from "../src/types.ts";

async function api<T>(method: string, path: string, body: unknown): Promise<T> {
	const res = await SELF.fetch(`https://lichen.test${path}`, {
		method,
		headers: { Authorization: "Bearer test-lichen-bearer-token-2026" },
		body: JSON.stringify(body),
	});
	return res.json<T>();
}

it("strips terminal escapes from a cut's title", async () => {
	const { note } = await api<{ note: NoteRecord }>("POST", "/cut", {
		url: "https://example.com/hostile",
		title: "Calm\u001b]52;c;ZXZpbA==\u0007Tools",
		body_md: "words",
	});
	expect(note.title).toBe("Calm ]52;c;ZXZpbA== Tools");
});

it("restores a trashed note when text is appended to it, instead of making a second one", async () => {
	const { note } = await api<{ note: NoteRecord }>("PUT", "/notes/groceries", { body: "- milk" });
	const trash: SyncMutation = { mutation_id: "trash-groceries", op: "note.delete", id: note.id };
	await api("POST", "/sync", { v: 1, since_rev: 0, mutations: [trash] });
	const appended = await api<{ note: NoteRecord }>("POST", "/notes/groceries/append", {
		text: "eggs",
	});
	expect(appended.note).toMatchObject({ id: note.id, body: "- milk\n- eggs", deleted_at: null });
});
