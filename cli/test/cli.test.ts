import { existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vite-plus/test";
import { cutSummary, replaceUnique, runCli } from "../src/cli.ts";
import { writeExportDirectory } from "../src/export.ts";
import { clipUrl, googleDocTextUrl } from "../src/extract.ts";
import { safeFetchText, validateExternalUrl } from "../src/fetch-safe.ts";

const tempDirs: string[] = [];

function makeTempDir(): string {
	const dir = mkdtempSync(join(tmpdir(), "lichen-cli-test-"));
	tempDirs.push(dir);
	return dir;
}

afterEach(() => {
	while (tempDirs.length > 0) {
		const dir = tempDirs.pop();
		if (dir && existsSync(dir)) {
			rmSync(dir, { recursive: true, force: true });
		}
	}
});

describe("fetch-safe and extraction", () => {
	it("enforces scheme, credential, redirect-hop, content-type, empty-body, and byte limits", async () => {
		expect(validateExternalUrl("example.com/post").toString()).toBe("https://example.com/post");
		expect(validateExternalUrl("localhost:8080/post").toString()).toBe(
			"https://localhost:8080/post",
		);
		expect(() => validateExternalUrl("file:///etc/passwd")).toThrow();
		expect(() => validateExternalUrl("javascript:alert(1)")).toThrow();
		expect(() => validateExternalUrl("https://user:pass@example.com/post")).toThrow();

		await expect(
			safeFetchText("https://example.com/doc.pdf", {
				fetchFn: async () =>
					new Response("%PDF-1.7", { status: 200, headers: { "Content-Type": "application/pdf" } }),
			}),
		).rejects.toThrow(/Unsupported content type/);

		await expect(
			clipUrl("https://example.com/empty", {
				fetchFn: async () =>
					new Response("<html><head><title>Blank</title></head><body></body></html>", {
						status: 200,
						headers: { "Content-Type": "text/html" },
					}),
			}),
		).rejects.toThrow(/No article content/);

		await expect(
			safeFetchText("https://example.com/big", {
				maxBytes: 16,
				fetchFn: async () => new Response("x".repeat(64), { status: 200 }),
			}),
		).rejects.toThrow(/exceeds 16 bytes/);

		await expect(
			safeFetchText("https://example.com/loop", {
				fetchFn: async () =>
					new Response(null, { status: 302, headers: { Location: "https://example.com/loop" } }),
			}),
		).rejects.toThrow(/Too many redirects/);

		const extracted = await clipUrl("https://example.com/essay", {
			fetchFn: async () =>
				new Response(
					"<html><head><title>Calm Tools</title><meta name='author' content='Ada'></head><body><article><h1>Calm Tools</h1><p>Plain text writing without distractions lasts decades and stays legible on any screen.</p></article></body></html>",
					{ status: 200, headers: { "Content-Type": "text/html" } },
				),
		});
		expect(extracted.title).toBe("Calm Tools");
		expect(extracted.author).toBe("Ada");
		expect(extracted.body_md).toContain("Plain text writing");
	});

	it("reads a Google Doc through its plain-HTML view and unwraps Google's redirect links", async () => {
		const doc = "1DocIdUsedOnlyInTests000000000000000000000";
		const shared = `https://docs.google.com/document/u/0/d/${doc}/edit?tab=t.0#heading=h.abc123`;
		const fetched: string[] = [];
		const docPage = new Response(
			"<html><head><title>Weekend Away</title></head><body><div class='doc-content'>" +
				"<p><a href='https://www.google.com/url?q=https://photos.app.goo.gl/abc&amp;sa=D&amp;source=editors'>Ten best pictures</a></p>" +
				"<h1>Day one</h1><p>Three nights in a canal town on the way south, with a long walk every morning before breakfast.</p>" +
				"</div></body></html>",
			{ status: 200, headers: { "Content-Type": "text/html" } },
		);
		const extracted = await clipUrl(shared, {
			fetchFn: async (input) => {
				fetched.push(input instanceof Request ? input.url : input.toString());
				return docPage;
			},
		});
		expect(fetched).toEqual([`https://docs.google.com/document/d/${doc}/mobilebasic`]);
		expect(
			googleDocTextUrl(
				new URL(`https://docs.google.com/a/example.org/document/d/${doc}/view`),
			)?.toString(),
		).toBe(`https://docs.google.com/document/d/${doc}/mobilebasic`);
		expect(
			googleDocTextUrl(new URL("https://docs.google.com/document/d/e/2PACX-1vQabc/pub")),
		).toBeNull();
		expect(extracted.url).toBe(shared);
		expect(extracted.title).toBe("Weekend Away");
		expect(extracted.body_md).toContain("[Ten best pictures](https://photos.app.goo.gl/abc)");
		expect(extracted.body_md).toContain("Three nights in a canal town");

		// A doc that isn't shared by link sends the visitor to sign in; that's an error, not a Cut.
		await expect(
			clipUrl(shared, {
				fetchFn: async (input) =>
					(input instanceof Request ? input.url : input.toString()).includes("docs.google.com")
						? new Response(null, {
								status: 302,
								headers: { Location: "https://accounts.google.com/v3/signin/identifier" },
							})
						: new Response("<html><body><p>Sign in to continue to Docs</p></body></html>", {
								status: 200,
								headers: { "Content-Type": "text/html" },
							}),
			}),
		).rejects.toThrow(/isn't shared with anyone who has the link/);
	});
});

describe("cut summary", () => {
	it("shows the slug, whether it replaced an earlier cut, the word count, and the opening lines", () => {
		const long = "word ".repeat(40).trim();
		const summary = cutSummary(
			{
				id: "01N9",
				slug: "weekend-away",
				space: "cut",
				title: "Weekend Away",
				body: `[Ten best pictures](https://photos.app.goo.gl/abc)\n\n${long}\n\n## Day one\n\nNot shown.`,
				source_url: "https://docs.google.com/document/d/x/edit",
				author: null,
				published_at: null,
				read_at: null,
				rev: 1,
				created_at: "2026-12-07T00:00:00Z",
				updated_at: "2026-12-07T00:00:00Z",
				deleted_at: null,
				purged_at: null,
			},
			false,
		);
		expect(summary.split("\n")).toEqual([
			"weekend-away  Weekend Away",
			"new cut · 48 words",
			"  [Ten best pictures](https://photos.app.goo.gl/abc)",
			`  ${long.slice(0, 99).trimEnd()}…`,
			"  ## Day one",
			"",
		]);
	});
});

describe("export safety", () => {
	it("protects unmanaged user files, disambiguates case-insensitive collisions, and guards empty snapshots", () => {
		const dir = makeTempDir();
		const noteA = {
			id: "01NOTE000000000000000000AA",
			slug: "Alpha",
			space: "note" as const,
			title: "Alpha",
			body: "first",
			source_url: null,
			author: null,
			published_at: null,
			read_at: null,
			rev: 1,
			created_at: "2026-12-03T00:00:00Z",
			updated_at: "2026-12-03T00:00:00Z",
			deleted_at: null,
			purged_at: null,
		};
		const noteB = {
			...noteA,
			id: "01NOTE000000000000000000BB",
			slug: "alpha",
			body: "second",
		};

		writeExportDirectory(dir, [noteA, noteB]);
		writeFileSync(join(dir, "notes", "user-unmanaged.md"), "keep me");

		expect(existsSync(join(dir, "notes", "Alpha.md"))).toBe(true);
		expect(existsSync(join(dir, "notes", "alpha-0000bb.md"))).toBe(true);

		const emptyStats = writeExportDirectory(dir, []);
		expect(emptyStats.removed).toBe(0);
		expect(existsSync(join(dir, "notes", "Alpha.md"))).toBe(true);

		const stats = writeExportDirectory(dir, [noteA]);
		expect(stats.removed).toBe(1);
		expect(existsSync(join(dir, "notes", "alpha-0000bb.md"))).toBe(false);
		expect(existsSync(join(dir, "notes", "user-unmanaged.md"))).toBe(true);
		expect(readFileSync(join(dir, "notes", "user-unmanaged.md"), "utf8")).toBe("keep me");

		// Path traversal entries in manifest must never delete files outside targetDir
		const outside = join(dir, "..", `lichen-outside-${Date.now()}.txt`);
		writeFileSync(outside, "untouched");
		try {
			writeFileSync(
				join(dir, ".lichen-export.json"),
				JSON.stringify({ v: 1, files: [`../${outside.split("/").pop()}`] }),
			);
			const safeStats = writeExportDirectory(dir, [noteA]);
			expect(safeStats.removed).toBe(0);
			expect(existsSync(outside)).toBe(true);
		} finally {
			rmSync(outside, { force: true });
		}
	});
});

describe("CLI command dispatch, config permissions, and paginated sync export", () => {
	it("saves config with 0600 permissions via --token-stdin and validates unknown commands before auth", async () => {
		const cfgRoot = makeTempDir();
		const env = { XDG_CONFIG_HOME: cfgRoot };
		const out: string[] = [];
		const err: string[] = [];

		const badCmd = await runCli(["bogus"], {
			env,
			stdout: (s) => out.push(s),
			stderr: (s) => err.push(s),
		});
		expect(badCmd).toBe(2);
		expect(err.join("")).toContain('Unknown command "bogus"');

		out.length = 0;
		err.length = 0;
		const authCode = await runCli(["auth", "--url", "https://lichen.test", "--token-stdin"], {
			env,
			stdin: async () => "secret-token\n",
			stdout: (s) => out.push(s),
			stderr: (s) => err.push(s),
		});
		expect(authCode).toBe(0);
		const cfgPath = join(cfgRoot, "lichen", "config.json");
		expect(statSync(cfgPath).mode & 0o777).toBe(0o600);
		expect(statSync(join(cfgRoot, "lichen")).mode & 0o777).toBe(0o700);
	});

	it("prints the phone's note sessions as jsonl, with the titles of notes that still exist", async () => {
		const lines: string[] = [];
		const sessions = [{ note: "01N1" }, { note: "01N2" }];
		const code = await runCli(["sessions"], {
			env: { LICHEN_URL: "https://lichen.test", LICHEN_TOKEN: "t" },
			stdout: (text) => lines.push(text),
			fetchFn: async (input) => {
				const path = new URL(input instanceof Request ? input.url : input).pathname;
				return Response.json(
					path === "/sessions" ? { sessions } : { notes: [{ id: "01N1", title: "now" }] },
				);
			},
		});
		expect(code).toBe(0);
		expect(lines.join("")).toBe('{"title":"now","note":"01N1"}\n{"note":"01N2"}\n');
	});

	it("dispatches ls, search, read, write, append, cut, history, and multi-page sync export", async () => {
		const exportDir = makeTempDir();
		const calls: Array<{ method: string; path: string; body: unknown }> = [];
		const sampleNote = {
			id: "01N1",
			slug: "now",
			space: "note" as const,
			title: "now",
			body: "hello world",
			source_url: null,
			author: null,
			published_at: null,
			read_at: null,
			rev: 5,
			created_at: "2026-12-03T00:00:00Z",
			updated_at: "2026-12-03T00:00:00Z",
			deleted_at: null,
			purged_at: null,
		};
		const sampleCut = {
			...sampleNote,
			id: "01N2",
			slug: "essay",
			space: "cut" as const,
			title: "Essay",
			body: "clipped body",
			rev: 6,
		};
		const trashedNote = {
			...sampleNote,
			id: "01N3",
			slug: "gone",
			rev: 7,
			deleted_at: "2026-12-03T01:00:00Z",
		};

		const mockFetch: typeof fetch = async (input, init) => {
			const rawUrl =
				typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
			const url = new URL(rawUrl);
			const method = init?.method ?? "GET";
			const body = typeof init?.body === "string" ? JSON.parse(init.body) : null;

			if (url.hostname === "example.com" && url.pathname === "/essay") {
				return new Response(
					"<html><head><title>Essay</title></head><body><article><h1>Essay</h1><p>A calm essay body with enough words for the extractor to keep it as the main content.</p></article></body></html>",
					{ status: 200, headers: { "Content-Type": "text/html" } },
				);
			}
			calls.push({ method, path: `${url.pathname}${url.search}`, body });

			if (url.pathname === "/notes" && method === "GET") {
				return Response.json({ notes: [sampleNote] });
			}
			if (url.pathname === "/search" && method === "GET") {
				return Response.json({ results: [{ note: sampleNote, snippet: "hello", rank: -1 }] });
			}
			if (url.pathname === "/notes/now" && method === "GET") {
				return Response.json({ note: sampleNote });
			}
			if (url.pathname === "/notes/draft" && method === "PUT") {
				return Response.json({
					note: { ...sampleNote, slug: "draft", title: "draft", body: "from stdin" },
				});
			}
			if (url.pathname === "/notes/journal/append" && method === "POST") {
				return Response.json({
					note: { ...sampleNote, id: "journal:2026-12-03", slug: "2026-12-03", space: "journal" },
				});
			}
			if (url.pathname === "/cut" && method === "POST") {
				return Response.json({ note: sampleCut, replaced: true });
			}
			if (url.pathname === "/history/now" && method === "GET") {
				return Response.json({
					note: sampleNote,
					revisions: [
						{
							id: "01REV2",
							note_id: "01N1",
							title: "now",
							body: "rev 40 body",
							source: "app",
							rev: 40,
							created_at: "2026-12-03T00:00:00Z",
						},
						{
							id: "01REV1",
							note_id: "01N1",
							title: "now",
							body: "rev 12 body",
							source: "cli",
							rev: 12,
							created_at: "2026-12-02T00:00:00Z",
						},
					],
				});
			}
			if (url.pathname === "/sync" && method === "POST") {
				// head_rev differs from next_since_rev, and only the exact next_since_rev gets page 2.
				const req = body as { since_rev: number };
				if (req.since_rev === 0) {
					return Response.json({
						v: 1,
						head_rev: 7,
						next_since_rev: 5,
						has_more: true,
						changes: [{ entity: "note", rev: 5, data: sampleNote }],
						results: [],
					});
				}
				if (req.since_rev !== 5) {
					return Response.json({ error: `unexpected since_rev ${req.since_rev}` }, { status: 400 });
				}
				return Response.json({
					v: 1,
					head_rev: 7,
					next_since_rev: 7,
					has_more: false,
					changes: [
						{ entity: "note", rev: 6, data: sampleCut },
						{ entity: "note", rev: 7, data: trashedNote },
					],
					results: [],
				});
			}
			return Response.json({ error: "unexpected route" }, { status: 404 });
		};

		const env = { LICHEN_URL: "https://lichen.test", LICHEN_TOKEN: "tok" };
		const out: string[] = [];
		const err: string[] = [];
		const io = {
			env,
			fetchFn: mockFetch,
			stdout: (s: string) => out.push(s),
			stderr: (s: string) => err.push(s),
			now: () => new Date(2026, 11, 3, 22, 0, 0),
		};

		expect(await runCli(["ls", "--sapce", "cut"], io)).toBe(1);
		expect(err.join("")).toContain("Unknown flag --sapce");
		err.length = 0;

		expect(await runCli(["write", "draft"], { ...io, stdin: async () => "" })).toBe(1);
		expect(err.join("")).toContain("empty stdin");
		err.length = 0;

		expect(await runCli(["ls", "--space", "note"], io)).toBe(0);
		expect(await runCli(["search", "hello"], io)).toBe(0);
		expect(await runCli(["read", "now"], io)).toBe(0);

		expect(await runCli(["write", "draft"], { ...io, stdin: async () => "from stdin" })).toBe(0);
		expect((calls.at(-1)?.body as { body?: string })?.body).toBe("from stdin");

		expect(await runCli(["append", "journal", "check", "-h", "flag"], io)).toBe(0);
		const appendBody = calls.at(-1)?.body as { journal_date?: string; text?: string };
		expect(appendBody.journal_date).toBe("2026-12-03");
		expect(appendBody.text).toBe("check -h flag");

		out.length = 0;
		expect(await runCli(["cut", "https://example.com/essay"], io)).toBe(0);
		const cutBody = calls.at(-1)?.body as { url?: string; title?: string; body_md?: string };
		expect(calls.at(-1)?.path).toBe("/cut");
		expect(cutBody.title).toBe("Essay");
		expect(cutBody.body_md).toContain("A calm essay body");
		expect(out.join("")).toBe("essay  Essay\nreplaced the earlier cut · 2 words\n  clipped body\n");
		out.length = 0;
		expect(await runCli(["cut", "https://example.com/essay", "--json"], io)).toBe(0);
		expect(JSON.parse(out.join(""))).toMatchObject({ slug: "essay", replaced: true });

		expect(await runCli(["history", "now", "--rev", "2"], io)).toBe(1);
		err.length = 0;
		out.length = 0;
		expect(await runCli(["history", "now", "--rev", "12"], io)).toBe(0);
		expect(out.join("")).toBe("rev 12 body\n");

		expect(await runCli(["export", exportDir], io)).toBe(0);
		expect(readFileSync(join(exportDir, "notes", "now.md"), "utf8")).toContain("hello world");
		expect(readFileSync(join(exportDir, "cuts", "essay.md"), "utf8")).toContain("clipped body");
		expect(existsSync(join(exportDir, "notes", "gone.md"))).toBe(false);
		expect(existsSync(join(exportDir, ".lichen-export.json"))).toBe(true);
		const syncCursors = calls
			.filter((c) => c.path === "/sync")
			.map((c) => (c.body as { since_rev: number }).since_rev);
		expect(syncCursors).toEqual([0, 5]);
		expect(err.join("")).toBe("");
	});
});

describe("replace, preconditions, exit codes, and journal days", () => {
	it("replaces exactly one occurrence and deletes whole lines cleanly", () => {
		expect(replaceUnique("buy paper\nbuy ink", "paper", "card")).toBe("buy card\nbuy ink");
		expect(() => replaceUnique("a b", "c", "d")).toThrow(/not found/);
		expect(() => replaceUnique("x\nx\nx", "x", "y")).toThrow(/appears 3 times/);
		expect(() => replaceUnique("aaa", "aa", "b")).toThrow(/appears 2 times/);
		expect(replaceUnique("a\n- b\nc", "- b", "")).toBe("a\nc");
		expect(replaceUnique("a\n- b", "- b", "")).toBe("a");
		expect(replaceUnique("- b", "- b", "")).toBe("");
		expect(replaceUnique("a\nb\nc", "b\n", "")).toBe("a\nc");
		expect(replaceUnique("a b c", " b", "")).toBe("a c");
		expect(replaceUnique("a\n- b\nc", "- b\nc", "")).toBe("a");
	});

	it("guards writes by rev, retries a replace the note moved under, and maps statuses to exit codes", async () => {
		const note = {
			id: "01TODO",
			slug: "todo",
			space: "note" as const,
			title: "todo",
			body: "- paper\n- ink\n- brush",
			source_url: null,
			author: null,
			published_at: null,
			read_at: null,
			rev: 10,
			created_at: "2026-12-03T00:00:00Z",
			updated_at: "2026-12-03T00:00:00Z",
			deleted_at: null as string | null,
			purged_at: null,
		};
		const calls: Array<{ method: string; path: string; body: Record<string, unknown> | null }> = [];
		// Each entry is an edit "another device" lands just before the next PUT is answered.
		let concurrentEdits: string[] = [];

		const mockFetch: typeof fetch = async (input, init) => {
			const rawUrl =
				typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
			const url = new URL(rawUrl);
			const path = decodeURIComponent(url.pathname);
			const method = init?.method ?? "GET";
			const body = typeof init?.body === "string" ? JSON.parse(init.body) : null;
			calls.push({ method, path: `${path}${url.search}`, body });

			if (path === "/notes/denied")
				return Response.json({ error: "Unauthorized" }, { status: 401 });
			if (path === "/search") return Response.json({ results: [] });
			if (path.endsWith("/append")) return Response.json({ note });
			if (path === "/history/journal:2026-12-03") return Response.json({ note, revisions: [] });
			const key = path.slice("/notes/".length);
			const matches = key === note.id || key === note.slug;
			if (method === "GET") {
				return matches
					? Response.json({ note })
					: Response.json({ error: "Note not found" }, { status: 404 });
			}
			if (method === "PUT") {
				const edit = concurrentEdits.shift();
				if (edit !== undefined) {
					note.body = edit;
					note.rev += 1;
				}
				if (body?.if_absent === true && matches) {
					return Response.json(
						{ error: `"${key}" already exists (rev ${note.rev})`, current_rev: note.rev },
						{ status: 409 },
					);
				}
				if (body?.if_rev !== undefined && (!matches || body.if_rev !== note.rev)) {
					return Response.json(
						{
							error: `"${key}" changed since rev ${String(body.if_rev)} (now rev ${note.rev})`,
							current_rev: note.rev,
						},
						{ status: 409 },
					);
				}
				if (matches) {
					note.body = String(body?.body);
					note.rev += 1;
					return Response.json({ note });
				}
				return Response.json({ note: { ...note, slug: key, body: body?.body } });
			}
			return Response.json({ error: "unexpected route" }, { status: 404 });
		};

		const out: string[] = [];
		const err: string[] = [];
		const io = {
			env: { LICHEN_URL: "https://lichen.test", LICHEN_TOKEN: "tok" },
			fetchFn: mockFetch,
			stdout: (s: string) => out.push(s),
			stderr: (s: string) => err.push(s),
			now: () => new Date(2026, 11, 3, 22, 0, 0),
		};
		const puts = () => calls.filter((c) => c.method === "PUT");

		// replace writes by id, guarded by the rev it read; "" deletes the whole line.
		expect(await runCli(["replace", "todo", "- ink", ""], io)).toBe(0);
		expect(note.body).toBe("- paper\n- brush");
		expect(puts().at(-1)).toMatchObject({ path: "/notes/01TODO", body: { if_rev: 10 } });
		expect(out.at(-1)).toBe("todo (rev 11)\n");

		// The note moves between read and write: re-read, re-apply, and land on top of the other edit.
		concurrentEdits = ["- paper\n- brush\n- easel"];
		calls.length = 0;
		expect(await runCli(["replace", "todo", "- paper", "- watercolor paper"], io)).toBe(0);
		expect(note.body).toBe("- watercolor paper\n- brush\n- easel");
		expect(calls.filter((c) => c.method === "GET")).toHaveLength(2);

		// A note that keeps moving gives up with the conflict exit code.
		concurrentEdits = ["- brush 1", "- brush 2", "- brush 3"];
		calls.length = 0;
		expect(await runCli(["replace", "todo", "- brush", "- pen"], io)).toBe(5);
		expect(puts()).toHaveLength(3);
		expect(err.join("")).toContain("changed since rev");
		err.length = 0;

		// Missing or ambiguous text never writes.
		note.body = "- brush\n- brush pen";
		calls.length = 0;
		expect(await runCli(["replace", "todo", "- nothing", "x"], io)).toBe(1);
		expect(await runCli(["replace", "todo", "brush", "x"], io)).toBe(1);
		expect(puts()).toHaveLength(0);
		expect(err.join("")).toContain("not found");
		err.length = 0;

		// A trashed note is not silently restored by replace.
		note.deleted_at = "2026-12-03T01:00:00Z";
		expect(await runCli(["replace", "todo", "brush pen", "pen"], io)).toBe(1);
		expect(err.join("")).toContain("in the trash");
		note.deleted_at = null;
		err.length = 0;

		// write --if-rev / --new send the precondition; a failed one exits 5.
		expect(
			await runCli(["write", "todo", "--if-rev", "3"], { ...io, stdin: async () => "x" }),
		).toBe(5);
		expect(puts().at(-1)?.body).toMatchObject({ if_rev: 3 });
		expect(await runCli(["write", "todo", "--new"], { ...io, stdin: async () => "x" })).toBe(5);
		expect(puts().at(-1)?.body).toMatchObject({ if_absent: true });
		expect(err.join("")).toContain("already exists");
		expect(await runCli(["write", "fresh", "--new"], { ...io, stdin: async () => "x" })).toBe(0);
		expect(
			await runCli(["write", "todo", "--new", "--if-rev", "1"], { ...io, stdin: async () => "x" }),
		).toBe(1);
		expect(
			await runCli(["write", "todo", "--if-rev", "abc"], { ...io, stdin: async () => "x" }),
		).toBe(1);
		const plainWrite = await runCli(["write", "fresh"], { ...io, stdin: async () => "x" });
		expect(plainWrite).toBe(0);
		expect(puts().at(-1)?.body).not.toHaveProperty("if_rev");
		expect(puts().at(-1)?.body).not.toHaveProperty("if_absent");

		// Not found and auth failures get their own exit codes.
		expect(await runCli(["read", "missing"], io)).toBe(3);
		expect(await runCli(["read", "denied"], io)).toBe(4);
		expect(await runCli(["read", "todo"], { ...io, env: { XDG_CONFIG_HOME: makeTempDir() } })).toBe(
			4,
		);

		// append reads stdin when no text is given, and never waits on a terminal.
		const multiLine = "first line\nsecond line";
		expect(await runCli(["append", "todo"], { ...io, stdin: async () => `${multiLine}\n` })).toBe(
			0,
		);
		expect(calls.at(-1)?.body).toMatchObject({ text: multiLine });
		expect(
			await runCli(["append", "todo"], { ...io, stdin: async () => "x", stdinIsTTY: true }),
		).toBe(1);
		// Flags go before the note; a "--" right after it is a separator, and any later one is text.
		expect(await runCli(["append", "--json", "todo", "--", "- x"], io)).toBe(0);
		expect(calls.at(-1)?.body).toMatchObject({ text: "- x" });
		expect(await runCli(["append", "todo", "x", "--", "y"], io)).toBe(0);
		expect(calls.at(-1)?.body).toMatchObject({ text: "x -- y" });
		expect(await runCli(["append", "todo", "--", "--", "x"], io)).toBe(0);
		expect(calls.at(-1)?.body).toMatchObject({ text: "-- x" });

		// Journal days resolve the same way in read, write, append, and history.
		calls.length = 0;
		await runCli(["read", "journal:yesterday"], io);
		await runCli(["append", "2026-12-01", "late", "thought"], io);
		await runCli(["write", "journal:2026-11-30"], { ...io, stdin: async () => "x" });
		expect(await runCli(["history", "journal"], io)).toBe(0);
		expect(calls.map((c) => c.path)).toEqual([
			"/notes/journal:2026-12-02",
			"/notes/journal/append",
			"/notes/2026-11-30",
			"/history/journal:2026-12-03",
		]);
		expect(calls[1]?.body).toMatchObject({ journal_date: "2026-12-01", text: "late thought" });
		// A journal write keeps whatever title the day has; the server titles a new day by its date.
		expect(calls[2]?.body).toMatchObject({ space: "journal" });
		expect(calls[2]?.body).not.toHaveProperty("title");
		expect(await runCli(["read", "journal:someday"], io)).toBe(1);
		expect(await runCli(["write", "2026-02-30"], { ...io, stdin: async () => "x" })).toBe(1);
		expect(err.join("")).toContain('Invalid date "2026-02-30"');
		const writesBefore = puts().length;
		expect(
			await runCli(["write", "2026-11-30", "--space", "note"], { ...io, stdin: async () => "x" }),
		).toBe(1);
		expect(puts()).toHaveLength(writesBefore);

		// search passes --limit through and rejects nonsense.
		expect(await runCli(["search", "ink", "--limit", "5"], io)).toBe(0);
		expect(calls.at(-1)?.path).toBe("/search?q=ink&limit=5");
		expect(await runCli(["search", "ink", "--limit", "0"], io)).toBe(1);
	});
});
