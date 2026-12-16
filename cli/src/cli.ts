import { LichenApiError, LichenClient, type NoteRecord, type NoteSpace } from "./client.ts";
import { loadConfig, saveConfig } from "./config.ts";
import { writeExportDirectory } from "./export.ts";

export interface RunIO {
	stdin?: () => Promise<string>;
	/** Whether stdin is a terminal, so `append` without text errors instead of waiting for input. */
	stdinIsTTY?: boolean;
	stdout?: (text: string) => void;
	stderr?: (text: string) => void;
	env?: NodeJS.ProcessEnv;
	fetchFn?: typeof fetch;
	now?: () => Date;
}

const HELP = `lichen — personal notes, writing, and cuts

usage:
  lichen ls [--space note|journal|cut] [--json]
  lichen search <query> [--space note|journal|cut] [--limit N] [--json]   limit defaults to 30, max 100
  lichen read <note> [--json]                     --json includes the rev
  lichen write <note> [--if-rev N | --new] [--title <title>]
               [--space note|journal|cut] [--allow-empty] [--json] < body
  lichen append [--json] <note> [text...]         reads text from stdin when none is given
  lichen replace [--json] <note> <old> <new>      old must appear exactly once
  lichen cut <url> [--title <title>] [--json]     fetches and extracts on this machine
  lichen history <note> [--rev N] [--json]
  lichen sessions                                 recent note sessions on the phone, as jsonl
  lichen export <dir> [--force-empty-prune] [--json]
  lichen auth [--url <url>] [--token <token> | --token-stdin] [--json]

<note> is a slug or a journal day: journal (today), journal:yesterday, YYYY-MM-DD
write takes the body on stdin and creates or replaces the note
  --if-rev N   only if the note is still at rev N (from read --json)
  --new        only if nothing, live or in the trash, is at <note> yet
replace with "" as <new> deletes the text, and its line break if it filled whole lines
cut replaces the cut already saved from that url, and prints its opening lines to check
append and replace take flags before <note>; after it, all but a leading -- is text

exit codes: 1 error, 3 not found, 4 auth, 5 conflict (--if-rev, --new, or a busy replace)

env:
  LICHEN_URL     API origin (default https://lichen.keatonelvins.com)
  LICHEN_TOKEN   Bearer token (overrides ~/.config/lichen/config.json)
`;

const KNOWN_COMMANDS = new Set([
	"ls",
	"search",
	"read",
	"write",
	"append",
	"replace",
	"cut",
	"history",
	"sessions",
	"export",
	"auth",
	"help",
]);

interface FlagSpec {
	booleans: ReadonlySet<string>;
	values: ReadonlySet<string>;
	stopAtFirstPositional?: boolean;
}

function localDateIso(date: Date): string {
	const y = date.getFullYear();
	const m = String(date.getMonth() + 1).padStart(2, "0");
	const d = String(date.getDate()).padStart(2, "0");
	return `${y}-${m}-${d}`;
}

function isIsoDate(value: string): boolean {
	const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
	if (!match) return false;
	const date = new Date(Date.UTC(Number(match[1]), Number(match[2]) - 1, Number(match[3])));
	return date.toISOString().slice(0, 10) === value;
}

/** A `<note>` argument: a slug, or a journal day by its device-local date. */
type NoteTarget =
	| { slug: string; journalDate?: undefined }
	| { journalDate: string; slug?: undefined };

/** `journal`, `journal:today`, `journal:yesterday`, `journal:YYYY-MM-DD`, and bare `YYYY-MM-DD` are journal days. */
function resolveNoteArg(arg: string, now: Date): NoteTarget {
	if (isIsoDate(arg)) return { journalDate: arg };
	if (/^\d{4}-\d{2}-\d{2}$/.test(arg)) throw new Error(`Invalid date "${arg}"`);
	if (arg !== "journal" && !arg.startsWith("journal:")) return { slug: arg };
	const day = arg === "journal" ? "today" : arg.slice("journal:".length);
	if (day === "today") return { journalDate: localDateIso(now) };
	if (day === "yesterday") {
		return {
			journalDate: localDateIso(new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1)),
		};
	}
	if (isIsoDate(day)) return { journalDate: day };
	throw new Error(`Unknown journal day "${day}" (use today, yesterday, or YYYY-MM-DD)`);
}

/** What `GET /notes/:key` and `/history/:key` resolve: a journal day by its deterministic id. */
function readKey(target: NoteTarget): string {
	return target.journalDate !== undefined ? `journal:${target.journalDate}` : target.slug;
}

function parseRev(value: string | undefined, flag: string): number | undefined {
	if (value === undefined) return undefined;
	if (!/^\d+$/.test(value)) {
		throw new Error(`Invalid ${flag} value "${value}" (expected an integer rev)`);
	}
	return Number(value);
}

/**
 * Replace the one occurrence of `oldText` in `body`, failing when it is missing or appears more than
 * once. Deleting text that fills whole lines (`newText` empty) takes one adjacent line break with it.
 */
export function replaceUnique(body: string, oldText: string, newText: string): string {
	const start = body.indexOf(oldText);
	if (start === -1) throw new Error("Text to replace was not found");
	if (body.indexOf(oldText, start + 1) !== -1) {
		const count = Math.max(2, body.split(oldText).length - 1);
		throw new Error(`Text to replace appears ${count} times; include more of the surrounding text`);
	}
	let from = start;
	let to = start + oldText.length;
	const fillsLines =
		newText === "" &&
		!oldText.endsWith("\n") &&
		(from === 0 || body[from - 1] === "\n") &&
		(to === body.length || body[to] === "\n");
	if (fillsLines) {
		if (to < body.length) to++;
		else if (from > 0) from--;
	}
	return body.slice(0, from) + newText + body.slice(to);
}

const REPLACE_ATTEMPTS = 3;

/** Read, replace, and write back only if the note is still at the rev that was read; retry if it moved. */
async function replaceInNote(
	client: LichenClient,
	key: string,
	oldText: string,
	newText: string,
): Promise<NoteRecord> {
	for (let attempt = 1; ; attempt++) {
		const note = await client.getNote(key);
		if (note.deleted_at !== null) throw new Error(`"${key}" is in the trash`);
		const body = replaceUnique(note.body, oldText, newText);
		try {
			return await client.writeNote(note.id, { body, if_rev: note.rev });
		} catch (error) {
			const moved = error instanceof LichenApiError && error.status === 409;
			if (!moved || attempt >= REPLACE_ATTEMPTS) throw error;
		}
	}
}

const CUT_PREVIEW_LINES = 3;
const CUT_PREVIEW_WIDTH = 100;

/** What `lichen cut` prints: the slug and title, then enough of the body to see the extraction worked. */
export function cutSummary(note: NoteRecord, replaced: boolean): string {
	const words = note.body.split(/\s+/).filter(Boolean).length;
	const opening = note.body
		.split("\n")
		.map((line) => line.trim())
		.filter((line) => line.length > 0)
		.slice(0, CUT_PREVIEW_LINES)
		.map((line) =>
			line.length > CUT_PREVIEW_WIDTH ? `${line.slice(0, CUT_PREVIEW_WIDTH - 1).trimEnd()}…` : line,
		);
	return [
		`${note.slug}  ${note.title}`,
		`${replaced ? "replaced the earlier cut" : "new cut"} · ${words.toLocaleString("en-US")} ${words === 1 ? "word" : "words"}`,
		...opening.map((line) => `  ${line}`),
		"",
	].join("\n");
}

/** Exit codes past 1 that scripts can branch on without parsing the message. */
function exitCodeFor(error: unknown): number {
	if (!(error instanceof LichenApiError)) return 1;
	if (error.status === 404) return 3;
	if (error.status === 401) return 4;
	if (error.status === 409) return 5;
	return 1;
}

function parseCommandArgs(
	args: string[],
	spec: FlagSpec,
): { positionals: string[]; flags: Map<string, string | true> } {
	const positionals: string[] = [];
	const flags = new Map<string, string | true>();

	for (let i = 0; i < args.length; i++) {
		const arg = args[i]!;
		if (spec.stopAtFirstPositional && positionals.length > 0) {
			// A `--` right after <note> is the usual separator; any later one is text.
			const separatorAfterNote =
				arg === "--" && positionals.length === 1 && args[i - 1] === positionals[0];
			if (!separatorAfterNote) positionals.push(arg);
			continue;
		}
		if (arg === "--") {
			positionals.push(...args.slice(i + 1));
			break;
		}
		if (arg === "-h" || arg === "--help") {
			flags.set("help", true);
			continue;
		}
		if (arg.startsWith("--")) {
			const eq = arg.indexOf("=");
			const key = eq === -1 ? arg.slice(2) : arg.slice(2, eq);
			if (spec.booleans.has(key)) {
				if (eq !== -1) throw new Error(`Flag --${key} does not take a value`);
				flags.set(key, true);
				continue;
			}
			if (spec.values.has(key)) {
				if (eq !== -1) {
					flags.set(key, arg.slice(eq + 1));
				} else {
					const next = args[i + 1];
					if (next === undefined) throw new Error(`Flag --${key} requires a value`);
					flags.set(key, next);
					i++;
				}
				continue;
			}
			throw new Error(`Unknown flag --${key}`);
		}
		if (arg.startsWith("-") && arg.length > 1) {
			throw new Error(`Unknown flag ${arg}`);
		}
		positionals.push(arg);
	}

	return { positionals, flags };
}

function flagString(flags: Map<string, string | true>, key: string): string | undefined {
	const val = flags.get(key);
	return typeof val === "string" ? val : undefined;
}

async function readProcessStdin(): Promise<string> {
	const chunks: Buffer[] = [];
	for await (const chunk of process.stdin) {
		chunks.push(typeof chunk === "string" ? Buffer.from(chunk) : (chunk as Buffer));
	}
	return Buffer.concat(chunks).toString("utf8");
}

function parseSpace(value: string | undefined): NoteSpace | undefined {
	if (value === undefined) return undefined;
	if (value === "note" || value === "journal" || value === "cut") return value;
	throw new Error(`Invalid --space "${value}". Expected note, journal, or cut.`);
}

export async function runCli(argv: string[], io: RunIO = {}): Promise<number> {
	const out = io.stdout ?? ((s: string) => process.stdout.write(s));
	const err = io.stderr ?? ((s: string) => process.stderr.write(s));
	const env = io.env ?? process.env;
	const now = io.now ?? (() => new Date());
	const readIn = io.stdin ?? readProcessStdin;
	const stdinIsTTY = io.stdinIsTTY ?? (io.stdin ? false : process.stdin.isTTY === true);

	const cmd = argv[0];
	if (!cmd || cmd === "-h" || cmd === "--help" || cmd === "help") {
		out(HELP);
		return 0;
	}

	if (!KNOWN_COMMANDS.has(cmd)) {
		err(`error: Unknown command "${cmd}". Run \`lichen --help\` for usage.\n`);
		return 2;
	}

	const rest = argv.slice(1);

	try {
		if (cmd === "auth") {
			const { flags, positionals } = parseCommandArgs(rest, {
				booleans: new Set(["json", "token-stdin"]),
				values: new Set(["url", "token"]),
			});
			if (flags.get("help") === true) {
				out(HELP);
				return 0;
			}
			if (positionals.length > 0) {
				throw new Error("Usage: lichen auth [--url <url>] [--token <token> | --token-stdin]");
			}
			const asJson = flags.get("json") === true;
			const url = flagString(flags, "url");
			let token = flagString(flags, "token");
			if (flags.get("token-stdin") === true) {
				token = (await readIn()).trim();
				if (token.length === 0) throw new Error("No token provided on stdin");
			}
			if (url === undefined && token === undefined) {
				const current = loadConfig(env);
				out(
					asJson
						? `${JSON.stringify({ url: current.url, configured: current.token.length > 0 })}\n`
						: `url: ${current.url}\ntoken: ${current.token ? "(configured)" : "(missing)"}\n`,
				);
				return 0;
			}
			const saved = saveConfig({ url, token }, env);
			out(
				asJson
					? `${JSON.stringify({ path: saved.path, url: saved.config.url })}\n`
					: `saved ${saved.path}\n`,
			);
			return 0;
		}

		switch (cmd) {
			case "ls": {
				const { flags, positionals } = parseCommandArgs(rest, {
					booleans: new Set(["json"]),
					values: new Set(["space"]),
				});
				if (flags.get("help") === true) {
					out(HELP);
					return 0;
				}
				if (positionals.length > 0) throw new Error("Usage: lichen ls [--space note|journal|cut]");
				const space = parseSpace(flagString(flags, "space"));
				const asJson = flags.get("json") === true;
				const client = makeClient(env, io.fetchFn);
				const notes = await client.listNotes(space);
				if (asJson) {
					out(`${JSON.stringify(notes, null, 2)}\n`);
					return 0;
				}
				for (const n of notes) {
					out(
						`${n.updated_at.slice(0, 10)}  ${n.space.padEnd(7)}  ${n.slug}  ${n.title || "untitled"}\n`,
					);
				}
				return 0;
			}

			case "search": {
				const { flags, positionals } = parseCommandArgs(rest, {
					booleans: new Set(["json"]),
					values: new Set(["space", "limit"]),
				});
				if (flags.get("help") === true) {
					out(HELP);
					return 0;
				}
				const query = positionals.join(" ").trim();
				if (!query) {
					throw new Error("Usage: lichen search <query> [--space note|journal|cut] [--limit N]");
				}
				const space = parseSpace(flagString(flags, "space"));
				const limitParam = flagString(flags, "limit");
				if (limitParam !== undefined && !/^[1-9]\d*$/.test(limitParam)) {
					throw new Error(`Invalid --limit "${limitParam}" (expected a positive integer)`);
				}
				const asJson = flags.get("json") === true;
				const client = makeClient(env, io.fetchFn);
				const results = await client.search(
					query,
					space,
					limitParam === undefined ? undefined : Number(limitParam),
				);
				if (asJson) {
					out(`${JSON.stringify(results, null, 2)}\n`);
					return 0;
				}
				for (const r of results) {
					const snippet = r.snippet.replace(/\s+/g, " ").trim();
					out(`${r.note.slug}  ${r.note.title || "untitled"}${snippet ? `  — ${snippet}` : ""}\n`);
				}
				return 0;
			}

			case "read": {
				const { flags, positionals } = parseCommandArgs(rest, {
					booleans: new Set(["json"]),
					values: new Set(),
				});
				if (flags.get("help") === true) {
					out(HELP);
					return 0;
				}
				const arg = positionals[0];
				if (!arg || positionals.length > 1) throw new Error("Usage: lichen read <note>");
				const key = readKey(resolveNoteArg(arg, now()));
				const asJson = flags.get("json") === true;
				const client = makeClient(env, io.fetchFn);
				const note = await client.getNote(key);
				if (asJson) {
					out(`${JSON.stringify(note, null, 2)}\n`);
					return 0;
				}
				out(note.body.endsWith("\n") || note.body.length === 0 ? note.body : `${note.body}\n`);
				return 0;
			}

			case "write": {
				const { flags, positionals } = parseCommandArgs(rest, {
					booleans: new Set(["json", "allow-empty", "new"]),
					values: new Set(["title", "space", "if-rev"]),
				});
				if (flags.get("help") === true) {
					out(HELP);
					return 0;
				}
				const arg = positionals[0];
				if (!arg || positionals.length > 1) {
					throw new Error(
						"Usage: lichen write <note> [--if-rev N | --new] [--title <title>] < body",
					);
				}
				const target = resolveNoteArg(arg, now());
				const ifRev = parseRev(flagString(flags, "if-rev"), "--if-rev");
				const isNew = flags.get("new") === true;
				if (ifRev !== undefined && isNew) throw new Error("Pass --if-rev or --new, not both");
				const title = flagString(flags, "title");
				const space = parseSpace(flagString(flags, "space"));
				if (target.journalDate !== undefined && space !== undefined && space !== "journal") {
					throw new Error(`"${arg}" is a journal day, so it can't take --space ${space}`);
				}
				const allowEmpty = flags.get("allow-empty") === true;
				const asJson = flags.get("json") === true;

				const body = await readIn();
				if (body.length === 0 && !allowEmpty) {
					throw new Error("Refusing to write empty stdin (pass --allow-empty to clear a note)");
				}

				const client = makeClient(env, io.fetchFn);
				const { journalDate } = target;
				const note = await client.writeNote(journalDate ?? target.slug, {
					body,
					title,
					space: journalDate !== undefined ? "journal" : space,
					if_rev: ifRev,
					if_absent: isNew || undefined,
				});
				out(asJson ? `${JSON.stringify(note, null, 2)}\n` : `${note.slug} (rev ${note.rev})\n`);
				return 0;
			}

			case "append": {
				const { flags, positionals } = parseCommandArgs(rest, {
					booleans: new Set(["json"]),
					values: new Set(),
					stopAtFirstPositional: true,
				});
				if (flags.get("help") === true) {
					out(HELP);
					return 0;
				}
				const arg = positionals[0];
				const fromStdin = positionals.length === 1 && !stdinIsTTY;
				const text = (fromStdin ? await readIn() : positionals.slice(1).join(" ")).trim();
				if (!arg || !text) {
					throw new Error("Usage: lichen append [--json] <note> <text...> (or the text on stdin)");
				}
				const target = resolveNoteArg(arg, now());
				const asJson = flags.get("json") === true;
				const client = makeClient(env, io.fetchFn);
				const note =
					target.journalDate !== undefined
						? await client.appendNote("journal", text, { journalDate: target.journalDate })
						: await client.appendNote(target.slug, text);
				out(asJson ? `${JSON.stringify(note, null, 2)}\n` : `${note.slug} (rev ${note.rev})\n`);
				return 0;
			}

			case "replace": {
				const { flags, positionals } = parseCommandArgs(rest, {
					booleans: new Set(["json"]),
					values: new Set(),
					stopAtFirstPositional: true,
				});
				if (flags.get("help") === true) {
					out(HELP);
					return 0;
				}
				const [arg, oldText, newText] = positionals;
				if (
					arg === undefined ||
					oldText === undefined ||
					newText === undefined ||
					positionals.length > 3
				) {
					throw new Error("Usage: lichen replace [--json] <note> <old> <new>");
				}
				if (oldText.length === 0) throw new Error("<old> must not be empty");
				const key = readKey(resolveNoteArg(arg, now()));
				const asJson = flags.get("json") === true;
				const client = makeClient(env, io.fetchFn);
				const note = await replaceInNote(client, key, oldText, newText);
				out(asJson ? `${JSON.stringify(note, null, 2)}\n` : `${note.slug} (rev ${note.rev})\n`);
				return 0;
			}

			case "cut": {
				const { flags, positionals } = parseCommandArgs(rest, {
					booleans: new Set(["json"]),
					values: new Set(["title"]),
				});
				if (flags.get("help") === true) {
					out(HELP);
					return 0;
				}
				const url = positionals[0];
				if (!url || positionals.length > 1) {
					throw new Error("Usage: lichen cut <url> [--title <title>]");
				}
				const asJson = flags.get("json") === true;
				const client = makeClient(env, io.fetchFn);
				const { clipUrl } = await import("./extract.ts");
				const article = await clipUrl(url, { fetchFn: io.fetchFn });
				const { note, replaced } = await client.cut({
					url: article.url,
					title: flagString(flags, "title") ?? article.title,
					body_md: article.body_md,
					author: article.author,
					published_at: article.published_at,
				});
				out(
					asJson
						? `${JSON.stringify({ ...note, replaced }, null, 2)}\n`
						: cutSummary(note, replaced),
				);
				return 0;
			}

			case "history": {
				const { flags, positionals } = parseCommandArgs(rest, {
					booleans: new Set(["json"]),
					values: new Set(["rev"]),
				});
				if (flags.get("help") === true) {
					out(HELP);
					return 0;
				}
				const arg = positionals[0];
				if (!arg || positionals.length > 1) {
					throw new Error("Usage: lichen history <note> [--rev N] [--json]");
				}
				const key = readKey(resolveNoteArg(arg, now()));
				const targetRevNum = parseRev(flagString(flags, "rev"), "--rev");
				const asJson = flags.get("json") === true;
				const client = makeClient(env, io.fetchFn);
				const history = await client.getHistory(key);
				if (targetRevNum !== undefined) {
					const matched = history.revisions.find((r) => r.rev === targetRevNum);
					if (!matched) throw new Error(`Revision ${targetRevNum} not found for "${arg}"`);
					if (asJson) {
						out(`${JSON.stringify(matched, null, 2)}\n`);
					} else {
						out(
							matched.body.endsWith("\n") || matched.body.length === 0
								? matched.body
								: `${matched.body}\n`,
						);
					}
					return 0;
				}
				if (asJson) {
					out(`${JSON.stringify(history, null, 2)}\n`);
					return 0;
				}
				for (const r of history.revisions) {
					out(`rev ${String(r.rev).padEnd(4)}  ${r.source.padEnd(8)}  ${r.created_at}  ${r.id}\n`);
				}
				return 0;
			}

			case "sessions": {
				const { flags } = parseCommandArgs(rest, { booleans: new Set(), values: new Set() });
				if (flags.get("help") === true) {
					out(HELP);
					return 0;
				}
				const client = makeClient(env, io.fetchFn);
				const [sessions, notes] = await Promise.all([client.getSessions(), client.listNotes()]);
				const titles = new Map(notes.map((n) => [n.id, n.title]));
				for (const s of sessions) out(`${JSON.stringify({ title: titles.get(s.note), ...s })}\n`);
				return 0;
			}

			case "export": {
				const { flags, positionals } = parseCommandArgs(rest, {
					booleans: new Set(["json", "force-empty-prune"]),
					values: new Set(),
				});
				if (flags.get("help") === true) {
					out(HELP);
					return 0;
				}
				const dir = positionals[0];
				if (!dir || positionals.length > 1) {
					throw new Error("Usage: lichen export <dir> [--force-empty-prune] [--json]");
				}
				const asJson = flags.get("json") === true;
				const client = makeClient(env, io.fetchFn);
				const notes = await client.exportNotes();
				const stats = writeExportDirectory(dir, notes, {
					forcePruneEmpty: flags.get("force-empty-prune") === true,
				});
				if (asJson) {
					out(`${JSON.stringify(stats, null, 2)}\n`);
				} else {
					out(
						`exported ${stats.notes} notes, ${stats.journal} journal, ${stats.cuts} cuts` +
							(stats.removed > 0 ? ` (removed ${stats.removed} stale)` : "") +
							"\n",
					);
				}
				return 0;
			}

			default:
				throw new Error(`Unknown command "${cmd}".`);
		}
	} catch (error) {
		err(`error: ${error instanceof Error ? error.message : String(error)}\n`);
		return exitCodeFor(error);
	}
}

function makeClient(env: NodeJS.ProcessEnv, fetchFn?: typeof fetch): LichenClient {
	const config = loadConfig(env);
	return new LichenClient({ url: config.url, token: config.token, fetchFn });
}
