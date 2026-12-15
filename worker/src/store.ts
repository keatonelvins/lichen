import { DurableObject } from "cloudflare:workers";
import { initSchema } from "./schema.ts";
import type {
	CutInput,
	CutWriteOutcome,
	MutationResult,
	MutationSource,
	NoteAppendMutation,
	NoteDeleteMutation,
	NotePutConflict,
	NotePutInput,
	NoteRecord,
	NoteRevisionRecord,
	NoteSession,
	NoteSpace,
	NoteSummary,
	NoteUpsertMutation,
	NoteWriteOutcome,
	RevisionSource,
	SearchResult,
	SyncChange,
	SyncMutation,
	SyncRequest,
	SyncResponse,
} from "./types.ts";
import { isIsoDate, newUlid, slugBase, slugify } from "./ulid.ts";

type InternalNoteRow = NoteRecord & { rowid: number };

const NOTE_COLS = `id, slug, space, title, body, source_url, author, published_at, read_at, rev, created_at, updated_at, deleted_at, purged_at`;
const SUMMARY_COLS = NOTE_COLS.replace(" body,", "");
const REVISION_COLS = `id, note_id, title, body, source, rev, created_at`;

const SNAPSHOT_INTERVAL_MS = 5 * 60 * 1000;
const DEFAULT_SYNC_LIMIT = 200;
const MAX_SYNC_LIMIT = 500;
const MAX_BODY_BYTES = 1_500_000; // keeps one note's JSON under the Worker's 2 MiB request cap (index.ts)
const DAY_MS = 24 * 60 * 60 * 1000;
const MUTATION_RETENTION_DAYS = 30;
const TRASH_RETENTION_DAYS = 365;

function stripInternalNote({ rowid: _rowid, ...note }: InternalNoteRow): NoteRecord {
	return note;
}

function fail(m: { mutation_id: string }, error: string): MutationResult {
	return { mutation_id: m.mutation_id, status: "error", error };
}

function noteResult(
	m: { mutation_id: string },
	status: "applied" | "ignored",
	note: { id: string; slug: string; rev: number },
): MutationResult {
	return {
		mutation_id: m.mutation_id,
		status,
		entity: "note",
		entity_id: note.id,
		slug: note.slug,
		rev: note.rev,
	};
}

/** A UTF-16 code unit is at most 3 UTF-8 bytes, so most bodies pass without being encoded. */
function exceedsBodyLimit(body: string): boolean {
	return (
		body.length * 3 > MAX_BODY_BYTES && new TextEncoder().encode(body).byteLength > MAX_BODY_BYTES
	);
}

const BODY_TOO_LARGE = `Note body exceeds ${MAX_BODY_BYTES} byte limit`;

function isoWeekKey(date: Date): string {
	const d = new Date(Date.UTC(date.getUTCFullYear(), date.getUTCMonth(), date.getUTCDate()));
	const dayNum = d.getUTCDay() || 7;
	d.setUTCDate(d.getUTCDate() + 4 - dayNum);
	const yearStart = new Date(Date.UTC(d.getUTCFullYear(), 0, 1));
	const weekNo = Math.ceil(((d.getTime() - yearStart.getTime()) / DAY_MS + 1) / 7);
	return `${d.getUTCFullYear()}-W${String(weekNo).padStart(2, "0")}`;
}

function utcDateKey(date: Date): string {
	return date.toISOString().slice(0, 10);
}

function normalizeSlugForLookup(raw: string): string {
	const trimmed = raw.trim();
	if (isIsoDate(trimmed)) return trimmed;
	return slugify(trimmed);
}

/** Why a `PUT /notes/:slug` precondition fails against the note it resolved to, or null if it holds. */
function putPreconditionFailure(
	idOrSlug: string,
	existing: NoteRecord | null,
	input: Pick<NotePutInput, "if_rev" | "if_absent">,
): string | null {
	if (input.if_absent && existing) {
		return existing.deleted_at !== null
			? `"${idOrSlug}" is in the trash (rev ${existing.rev})`
			: `"${idOrSlug}" already exists (rev ${existing.rev})`;
	}
	if (input.if_rev !== undefined && existing?.rev !== input.if_rev) {
		return existing
			? `"${idOrSlug}" changed since rev ${input.if_rev} (now rev ${existing.rev})`
			: `"${idOrSlug}" does not exist`;
	}
	return null;
}

/**
 * Compute bottom-appended body:
 * - No timestamp
 * - If last non-empty line starts with `- `, append `\n- <text>`
 * - Else append `\n\n<text>` (or `<text>` if empty)
 */
export function computeAppendedBody(existingBody: string, rawText: string): string {
	const text = rawText.replace(/\r\n/g, "\n").trim();
	if (text.length === 0) return existingBody;
	const trimmedEnd = existingBody.replace(/\r\n/g, "\n").replace(/\n+$/, "");
	if (trimmedEnd.trim().length === 0) return text;
	const lines = trimmedEnd.split("\n");
	let lastNonEmpty = "";
	for (let i = lines.length - 1; i >= 0; i--) {
		const candidate = lines[i] ?? "";
		if (candidate.trim().length > 0) {
			lastNonEmpty = candidate;
			break;
		}
	}
	if (/^\s*-\s+/.test(lastNonEmpty)) {
		const item = text.startsWith("- ") ? text : `- ${text}`;
		return `${trimmedEnd}\n${item}`;
	}
	return `${trimmedEnd}\n\n${text}`;
}

/**
 * Convert user query text into a safe SQLite FTS5 MATCH expression (prefix search on tokens).
 */
export function buildFtsMatchQuery(raw: string): string | null {
	const tokens = raw
		.trim()
		.split(/\s+/)
		.map((tok) => tok.replace(/["*^():]/g, "").trim())
		.filter((tok) => tok.length > 0 && /[\p{L}\p{N}]/u.test(tok));

	if (tokens.length === 0) return null;
	return tokens.map((tok) => `"${tok.replace(/"/g, '""')}"*`).join(" ");
}

export class LichenStore extends DurableObject<Env> {
	constructor(ctx: DurableObjectState, env: Env) {
		super(ctx, env);
		initSchema(this.ctx.storage.sql);
	}

	private get sql(): SqlStorage {
		return this.ctx.storage.sql;
	}

	// ---- Internal transaction helpers (MUST only be called inside transactionSync) ----

	private nextRev(): number {
		return this.sql
			.exec<{ head_rev: number }>(
				"UPDATE sync_state SET head_rev = head_rev + 1 WHERE id = 1 RETURNING head_rev",
			)
			.one().head_rev;
	}

	private getHeadRev(): number {
		return this.sql.exec<{ head_rev: number }>("SELECT head_rev FROM sync_state WHERE id = 1").one()
			.head_rev;
	}

	private lookupAppliedMutation(mutationId: string): MutationResult | null {
		const rows = this.sql
			.exec<{ result_json: string }>(
				"SELECT result_json FROM applied_mutations WHERE mutation_id = ?",
				mutationId,
			)
			.toArray();
		const first = rows[0];
		if (!first) return null;
		const stored = JSON.parse(first.result_json) as MutationResult;
		return {
			...stored,
			status: "duplicate",
			original_status: stored.status === "ignored" ? "ignored" : "applied",
		};
	}

	private recordAppliedMutation(mutationId: string, result: MutationResult, nowIso: string): void {
		this.sql.exec(
			"INSERT OR IGNORE INTO applied_mutations (mutation_id, result_json, created_at) VALUES (?, ?, ?)",
			mutationId,
			JSON.stringify(result),
			nowIso,
		);
	}

	private pruneOldMutations(nowMs: number): void {
		const cutoff = new Date(nowMs - MUTATION_RETENTION_DAYS * DAY_MS).toISOString();
		this.sql.exec("DELETE FROM applied_mutations WHERE created_at < ?", cutoff);
	}

	/**
	 * Automatically purge trashed notes older than 1 year (365 days), keeping minimal synced
	 * tombstones (`deleted_at` + `purged_at`) so offline devices drop them cleanly.
	 */
	private purgeExpiredTrash(nowMs: number): void {
		const cutoffIso = new Date(nowMs - TRASH_RETENTION_DAYS * DAY_MS).toISOString();
		const nowIso = new Date(nowMs).toISOString();
		const expired = this.sql
			.exec<{ rowid: number; id: string }>(
				`SELECT rowid, id FROM notes
				 WHERE deleted_at IS NOT NULL AND purged_at IS NULL AND deleted_at < ?
				 LIMIT 100`,
				cutoffIso,
			)
			.toArray();
		for (const row of expired) {
			this.purgeNoteRow(row, nowIso);
		}
	}

	/** Clears a note's content and revisions, leaving the synced tombstone. */
	private purgeNoteRow(row: { rowid: number; id: string }, nowIso: string): void {
		this.syncNoteFts(row.rowid, "", "", false);
		this.sql.exec("DELETE FROM note_revisions WHERE note_id = ?", row.id);
		this.sql.exec(
			`UPDATE notes
			 SET title = '', body = '', source_url = NULL, author = NULL,
			     published_at = NULL, read_at = NULL, purged_at = ?, updated_at = ?, rev = ?
			 WHERE id = ?`,
			nowIso,
			nowIso,
			this.nextRev(),
			row.id,
		);
	}

	private getInternalNoteById(id: string): InternalNoteRow | null {
		return (
			this.sql
				.exec<InternalNoteRow>(`SELECT rowid, ${NOTE_COLS} FROM notes WHERE id = ?`, id)
				.toArray()[0] ?? null
		);
	}

	/** Tries the slug as written, then its normalized form. */
	private getInternalNoteBySlug(slug: string): InternalNoteRow | null {
		for (const candidate of new Set([slug, normalizeSlugForLookup(slug)])) {
			const row = this.sql
				.exec<InternalNoteRow>(
					`SELECT rowid, ${NOTE_COLS} FROM notes WHERE slug = ? AND deleted_at IS NULL`,
					candidate,
				)
				.toArray()[0];
			if (row) return row;
		}
		return null;
	}

	private getInternalNoteByIdOrSlug(
		idOrSlug: string,
		includeDeleted = false,
	): InternalNoteRow | null {
		const byId = this.getInternalNoteById(idOrSlug);
		if (byId) return byId;
		const liveBySlug = this.getInternalNoteBySlug(idOrSlug);
		if (liveBySlug || !includeDeleted) return liveBySlug;
		const normalized = normalizeSlugForLookup(idOrSlug);
		return (
			this.sql
				.exec<InternalNoteRow>(
					`SELECT rowid, ${NOTE_COLS} FROM notes
					 WHERE (slug = ? OR slug = ?) AND deleted_at IS NOT NULL AND purged_at IS NULL
					 ORDER BY updated_at DESC LIMIT 1`,
					idOrSlug,
					normalized,
				)
				.toArray()[0] ?? null
		);
	}

	private ensureUniqueLiveSlug(candidate: string, excludeNoteId?: string): string {
		const base = candidate.trim().length > 0 ? candidate.trim() : slugify("");
		let attempt = base;
		let suffix = 2;
		while (true) {
			const taken = this.sql
				.exec(
					"SELECT 1 FROM notes WHERE slug = ? AND deleted_at IS NULL AND id IS NOT ?",
					attempt,
					excludeNoteId ?? null,
				)
				.toArray();
			if (taken.length === 0) return attempt;
			attempt = `${base}-${suffix}`;
			suffix++;
		}
	}

	private syncNoteFts(noteRowid: number, title: string, body: string, isLive: boolean): void {
		this.sql.exec("DELETE FROM notes_fts WHERE rowid = ?", noteRowid);
		if (isLive) {
			this.sql.exec(
				"INSERT INTO notes_fts (rowid, title, body) VALUES (?, ?, ?)",
				noteRowid,
				title,
				body,
			);
		}
	}

	private insertRevision(
		noteId: string,
		title: string,
		body: string,
		source: RevisionSource,
		rev: number,
		nowMs: number,
	): string {
		const id = newUlid(nowMs);
		const createdAt = new Date(nowMs).toISOString();
		this.sql.exec(
			`INSERT INTO note_revisions (id, note_id, title, body, source, rev, created_at)
			 VALUES (?, ?, ?, ?, ?, ?, ?)`,
			id,
			noteId,
			title,
			body,
			source,
			rev,
			createdAt,
		);
		this.pruneRevisionsForNote(noteId, nowMs);
		return id;
	}

	private latestNonConflictRevision(noteId: string): NoteRevisionRecord | null {
		return (
			this.sql
				.exec<NoteRevisionRecord>(
					`SELECT ${REVISION_COLS} FROM note_revisions
					 WHERE note_id = ? AND source != 'conflict'
					 ORDER BY created_at DESC, rowid DESC
					 LIMIT 1`,
					noteId,
				)
				.toArray()[0] ?? null
		);
	}

	private latestRevision(noteId: string): NoteRevisionRecord | null {
		return (
			this.sql
				.exec<NoteRevisionRecord>(
					`SELECT ${REVISION_COLS} FROM note_revisions
					 WHERE note_id = ?
					 ORDER BY created_at DESC, rowid DESC
					 LIMIT 1`,
					noteId,
				)
				.toArray()[0] ?? null
		);
	}

	private maybeRecordWriteSnapshot(
		noteId: string,
		prevTitle: string | null,
		prevBody: string | null,
		prevRev: number | null,
		newTitle: string,
		newBody: string,
		newRev: number,
		source: MutationSource,
		nowMs: number,
		forceSnapshot = false,
		alreadySnapshottedPrev = false,
	): void {
		const latest = this.latestNonConflictRevision(noteId);

		if (!latest) {
			this.insertRevision(noteId, newTitle, newBody, source, newRev, nowMs);
			return;
		}

		const sourceChanged = latest.source !== source;
		const elapsedMs = nowMs - Date.parse(latest.created_at);
		const intervalElapsed = Number.isNaN(elapsedMs) || elapsedMs >= SNAPSHOT_INTERVAL_MS;

		if (
			!alreadySnapshottedPrev &&
			sourceChanged &&
			prevTitle !== null &&
			prevBody !== null &&
			prevRev !== null
		) {
			if (latest.body !== prevBody || latest.title !== prevTitle) {
				this.insertRevision(noteId, prevTitle, prevBody, latest.source, prevRev, nowMs);
			}
		}

		if (forceSnapshot || sourceChanged || intervalElapsed) {
			if (forceSnapshot || latest.body !== newBody || latest.title !== newTitle || sourceChanged) {
				this.insertRevision(noteId, newTitle, newBody, source, newRev, nowMs);
			}
		}
	}

	/**
	 * Prune routine snapshots older than 30 days to 1/day, and older than 1 year to 1/week.
	 * Conflict snapshots (`source = 'conflict'`) are never pruned so overwritten text is never lost.
	 */
	private pruneRevisionsForNote(noteId: string, nowMs: number): void {
		const cutoff30d = nowMs - 30 * DAY_MS;
		// Only snapshots past 30 days are ever thinned, so newer ones are never read.
		const rows = this.sql
			.exec<{ id: string; created_at: string }>(
				"SELECT id, created_at FROM note_revisions WHERE note_id = ? AND source != 'conflict' AND created_at < ? ORDER BY created_at DESC, rowid DESC",
				noteId,
				new Date(cutoff30d).toISOString(),
			)
			.toArray();

		const cutoff365d = nowMs - 365 * DAY_MS;
		const seenDays = new Set<string>();
		const seenWeeks = new Set<string>();
		const toDelete: string[] = [];

		for (const row of rows) {
			const ts = Date.parse(row.created_at);
			if (Number.isNaN(ts) || ts >= cutoff30d) continue;
			const date = new Date(ts);
			if (ts < cutoff365d) {
				const key = isoWeekKey(date);
				if (seenWeeks.has(key)) toDelete.push(row.id);
				else seenWeeks.add(key);
			} else {
				const key = utcDateKey(date);
				if (seenDays.has(key)) toDelete.push(row.id);
				else seenDays.add(key);
			}
		}

		for (const id of toDelete) {
			this.sql.exec("DELETE FROM note_revisions WHERE id = ?", id);
		}
	}

	private createNoteRow(params: {
		id: string;
		rawSlug: string;
		space: NoteSpace;
		title: string;
		body: string;
		sourceUrl: string | null;
		author: string | null;
		publishedAt: string | null;
		readAt?: string | null;
		source: MutationSource;
		nowMs: number;
	}): { id: string; slug: string; rev: number } {
		const nowIso = new Date(params.nowMs).toISOString();
		const slug = this.ensureUniqueLiveSlug(params.rawSlug);
		const rev = this.nextRev();

		const inserted = this.sql
			.exec<{ rowid: number }>(
				`INSERT INTO notes (
					id, slug, space, title, body,
					source_url, author, published_at, read_at,
					rev, created_at, updated_at, deleted_at, purged_at
				) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL)
				RETURNING rowid`,
				params.id,
				slug,
				params.space,
				params.title,
				params.body,
				params.sourceUrl,
				params.author,
				params.publishedAt,
				params.readAt ?? null,
				rev,
				nowIso,
				nowIso,
			)
			.one();

		this.syncNoteFts(inserted.rowid, params.title, params.body, true);
		this.maybeRecordWriteSnapshot(
			params.id,
			null,
			null,
			null,
			params.title,
			params.body,
			rev,
			params.source,
			params.nowMs,
			true,
		);
		return { id: params.id, slug, rev };
	}

	/** Starts a purged `journal:YYYY-MM-DD` day over as a fresh entry under the same id. */
	private reinitPurgedJournal(
		existing: InternalNoteRow,
		fresh: { title?: string; body: string },
		source: MutationSource,
		nowMs: number,
	): { id: string; slug: string; rev: number } {
		const nowIso = new Date(nowMs).toISOString();
		const datePart = existing.id.slice("journal:".length);
		const slug = this.ensureUniqueLiveSlug(datePart, existing.id);
		const title = fresh.title ?? datePart;
		const rev = this.nextRev();
		this.sql.exec(
			`UPDATE notes
			 SET slug = ?, space = 'journal', title = ?, body = ?,
			     source_url = NULL, author = NULL, published_at = NULL, read_at = NULL,
			     rev = ?, created_at = ?, updated_at = ?, deleted_at = NULL, purged_at = NULL
			 WHERE id = ?`,
			slug,
			title,
			fresh.body,
			rev,
			nowIso,
			nowIso,
			existing.id,
		);
		this.syncNoteFts(existing.rowid, title, fresh.body, true);
		this.maybeRecordWriteSnapshot(
			existing.id,
			null,
			null,
			null,
			title,
			fresh.body,
			rev,
			source,
			nowMs,
			true,
		);
		return { id: existing.id, slug, rev };
	}

	private applyNoteUpsert(m: NoteUpsertMutation, nowMs: number): MutationResult {
		if (m.space !== undefined && m.space !== "note" && m.space !== "journal" && m.space !== "cut") {
			return fail(m, `Invalid space: ${String(m.space)}`);
		}
		if (m.body !== undefined && typeof m.body !== "string") {
			return fail(m, "body must be a string");
		}
		if (m.title !== undefined && typeof m.title !== "string") {
			return fail(m, "title must be a string");
		}
		if (m.read_at !== undefined && m.read_at !== null && typeof m.read_at !== "string") {
			return fail(m, "read_at must be a string or null");
		}
		if (m.body !== undefined && exceedsBodyLimit(m.body)) return fail(m, BODY_TOO_LARGE);
		if (
			m.base_rev !== undefined &&
			m.base_rev !== null &&
			(typeof m.base_rev !== "number" || !Number.isFinite(m.base_rev))
		) {
			return fail(m, "base_rev must be a number");
		}

		const nowIso = new Date(nowMs).toISOString();
		const source: MutationSource = m.source === "cli" ? "cli" : "app";

		// Lookup rule: if an explicit `id` is supplied, ONLY match by `id` (never hijack another note by slug).
		// Deterministic journal ids (`journal:YYYY-MM-DD`) also resolve by id so a purged journal row is found.
		const explicitId = typeof m.id === "string" && m.id.trim().length > 0 ? m.id.trim() : null;
		const inferredSpace: NoteSpace | undefined =
			m.space ?? (explicitId?.startsWith("journal:") ? "journal" : undefined);
		const deterministicJournalId =
			!explicitId && inferredSpace === "journal" && m.slug && isIsoDate(m.slug.trim())
				? `journal:${m.slug.trim()}`
				: null;

		let existing: InternalNoteRow | null = null;
		if (explicitId) {
			existing = this.getInternalNoteById(explicitId);
		} else if (deterministicJournalId) {
			existing = this.getInternalNoteById(deterministicJournalId);
		} else if (typeof m.slug === "string" && m.slug.trim().length > 0) {
			existing = this.getInternalNoteBySlug(m.slug.trim());
		}

		if (!existing) {
			const space: NoteSpace = inferredSpace ?? "note";
			const id = explicitId ?? deterministicJournalId ?? newUlid(nowMs);

			if (space === "journal" && id.startsWith("journal:")) {
				const datePart = id.slice("journal:".length);
				if (!isIsoDate(datePart)) {
					return fail(m, `Invalid journal date id: ${id}`);
				}
			}

			const title = m.title ?? (m.slug ? m.slug : "");
			const rawSlug =
				space === "journal" && id.startsWith("journal:")
					? id.slice("journal:".length)
					: m.slug && m.slug.trim().length > 0
						? normalizeSlugForLookup(m.slug)
						: slugify(title, space);
			const body = (m.body ?? "").replace(/\r\n/g, "\n");

			const created = this.createNoteRow({
				id,
				rawSlug,
				space,
				title,
				body,
				sourceUrl: m.source_url ?? null,
				author: m.author ?? null,
				publishedAt: m.published_at ?? null,
				readAt: m.read_at ?? null,
				source,
				nowMs,
			});

			return noteResult(m, "applied", created);
		}

		// Permanently purged tombstones never resurrect from late edits.
		// Only a fresh creation (`base_rev == null`) on a deterministic `journal:YYYY-MM-DD` id re-initializes the day.
		if (existing.purged_at !== null) {
			const isFreshJournalReinit =
				existing.id.startsWith("journal:") && (m.base_rev === undefined || m.base_rev === null);
			if (!isFreshJournalReinit) {
				return noteResult(m, "ignored", existing);
			}
			return noteResult(
				m,
				"applied",
				this.reinitPurgedJournal(
					existing,
					{ title: m.title, body: (m.body ?? "").replace(/\r\n/g, "\n") },
					source,
					nowMs,
				),
			);
		}

		// Existing note update (delete vs edit -> edit wins and restores note).
		const wasDeleted = existing.deleted_at !== null;
		const nextTitle = m.title !== undefined ? m.title : existing.title;
		// A note's or Cut's slug follows its title, never a slug the client sends. A journal day keeps its
		// date, and a date-shaped title keeps the old slug (it would read as that day's journal).
		const titleSlug =
			existing.space !== "journal" && nextTitle !== existing.title
				? slugBase(nextTitle) || "untitled"
				: null;
		const nextSlug =
			titleSlug !== null && titleSlug !== existing.slug && !isIsoDate(titleSlug)
				? this.ensureUniqueLiveSlug(titleSlug, existing.id)
				: wasDeleted
					? this.ensureUniqueLiveSlug(existing.slug, existing.id)
					: existing.slug;

		const nextSourceUrl = m.source_url !== undefined ? m.source_url : existing.source_url;
		const nextAuthor = m.author !== undefined ? m.author : existing.author;
		const nextPublishedAt = m.published_at !== undefined ? m.published_at : existing.published_at;
		const nextReadAt = m.read_at !== undefined ? m.read_at : existing.read_at;
		const incomingBody = m.body !== undefined ? m.body.replace(/\r\n/g, "\n") : undefined;
		const nextBody = incomingBody ?? existing.body;

		const carriesNoContent =
			m.title === undefined &&
			m.body === undefined &&
			m.source_url === undefined &&
			m.author === undefined &&
			m.published_at === undefined &&
			!m.snapshot_before;

		// A late read-state toggle must never resurrect a trashed note, and neither must a body-face toggle an
		// older build queued (its `font` is ignored, which leaves nothing to restore).
		if (wasDeleted && carriesNoContent) {
			return noteResult(m, "ignored", existing);
		}

		const contentUnchanged =
			nextTitle === existing.title &&
			nextSourceUrl === existing.source_url &&
			nextAuthor === existing.author &&
			nextPublishedAt === existing.published_at &&
			nextBody === existing.body;
		const liveAndUnchanged = !wasDeleted && nextSlug === existing.slug && contentUnchanged;
		if (liveAndUnchanged && nextReadAt === existing.read_at) {
			return noteResult(m, "applied", existing);
		}
		const onlyReadAtChanged = liveAndUnchanged;

		// Later write wins; preserve overwritten text in note_revisions whenever:
		// 1) caller explicitly requested a pre-restore snapshot (`snapshot_before`),
		// 2) an explicit stale base_rev (or unversioned app write, e.g. dual offline journal creation)
		//    overwrites differing title/body text (saved as unprunable `conflict`), or
		// 3) an unversioned CLI overwrite replaces differing content (saved as a routine snapshot).
		const bodyChanged = incomingBody !== undefined && incomingBody !== existing.body;
		const contentChanged = bodyChanged || nextTitle !== existing.title;
		let alreadySnapshottedPrev = false;
		if (m.snapshot_before && contentChanged) {
			const latest = this.latestNonConflictRevision(existing.id);
			if (!latest || latest.body !== existing.body || latest.title !== existing.title) {
				this.insertRevision(
					existing.id,
					existing.title,
					existing.body,
					latest?.source ?? source,
					existing.rev,
					nowMs,
				);
			}
			alreadySnapshottedPrev = true;
		} else if (contentChanged && (existing.body.length > 0 || existing.title.length > 0)) {
			const hasExplicitBaseRev = m.base_rev !== undefined && m.base_rev !== null;
			const isConflictWrite = hasExplicitBaseRev ? m.base_rev! < existing.rev : source === "app";
			if (isConflictWrite) {
				const latestAny = this.latestRevision(existing.id);
				if (
					!latestAny ||
					latestAny.source !== "conflict" ||
					latestAny.body !== existing.body ||
					latestAny.title !== existing.title
				) {
					this.insertRevision(
						existing.id,
						existing.title,
						existing.body,
						"conflict",
						existing.rev,
						nowMs,
					);
				}
				alreadySnapshottedPrev = true;
			} else if (!hasExplicitBaseRev && source === "cli") {
				const latest = this.latestNonConflictRevision(existing.id);
				if (!latest || latest.body !== existing.body || latest.title !== existing.title) {
					this.insertRevision(
						existing.id,
						existing.title,
						existing.body,
						latest?.source ?? "app",
						existing.rev,
						nowMs,
					);
				}
				alreadySnapshottedPrev = true;
			}
		}

		// Trashing and restoring aren't edits: a note restored as it was keeps its place by last edit.
		const restoredUnchanged = wasDeleted && contentUnchanged;
		const rev = this.nextRev();
		const nextUpdatedAt = onlyReadAtChanged || restoredUnchanged ? existing.updated_at : nowIso;
		this.sql.exec(
			`UPDATE notes
			 SET slug = ?, title = ?, body = ?,
			     source_url = ?, author = ?, published_at = ?, read_at = ?,
			     rev = ?, updated_at = ?, deleted_at = NULL
			 WHERE id = ?`,
			nextSlug,
			nextTitle,
			nextBody,
			nextSourceUrl,
			nextAuthor,
			nextPublishedAt,
			nextReadAt,
			rev,
			nextUpdatedAt,
			existing.id,
		);

		if (!onlyReadAtChanged) {
			this.syncNoteFts(existing.rowid, nextTitle, nextBody, true);
			this.maybeRecordWriteSnapshot(
				existing.id,
				existing.title,
				existing.body,
				existing.rev,
				nextTitle,
				nextBody,
				rev,
				source,
				nowMs,
				wasDeleted || m.snapshot_before === true,
				alreadySnapshottedPrev,
			);
		}

		return noteResult(m, "applied", { id: existing.id, slug: nextSlug, rev });
	}

	private applyNoteDelete(m: NoteDeleteMutation, nowMs: number): MutationResult {
		if (typeof m.id !== "string" || m.id.trim().length === 0) {
			return fail(m, "Missing note id");
		}
		const existing = this.getInternalNoteByIdOrSlug(m.id);
		if (!existing) {
			return {
				mutation_id: m.mutation_id,
				status: "ignored",
				entity: "note",
				entity_id: m.id,
			};
		}
		if (existing.deleted_at !== null) {
			return noteResult(m, "ignored", existing);
		}
		if (m.base_rev !== undefined && m.base_rev !== null && existing.rev > m.base_rev) {
			return noteResult(m, "ignored", existing);
		}

		const nowIso = new Date(nowMs).toISOString();
		const rev = this.nextRev();
		// `updated_at` stays: trashing isn't an edit (see `restoredUnchanged` in `applyNoteUpsert`).
		this.sql.exec(
			"UPDATE notes SET deleted_at = ?, rev = ? WHERE id = ?",
			nowIso,
			rev,
			existing.id,
		);
		this.syncNoteFts(existing.rowid, existing.title, existing.body, false);

		return noteResult(m, "applied", { id: existing.id, slug: existing.slug, rev });
	}

	private applyNoteAppend(m: NoteAppendMutation, nowMs: number): MutationResult {
		if (typeof m.text !== "string") {
			return fail(m, "Append text must be a string");
		}
		const appendText = m.text.replace(/\r\n/g, "\n").trim();
		if (appendText.length === 0) {
			return fail(m, "Append text cannot be empty");
		}

		const nowIso = new Date(nowMs).toISOString();
		const source: MutationSource = m.source === "cli" ? "cli" : "app";

		let targetId = typeof m.id === "string" && m.id.trim().length > 0 ? m.id.trim() : undefined;
		let targetSlug =
			typeof m.slug === "string" && m.slug.trim().length > 0 ? m.slug.trim() : undefined;
		let targetSpace: NoteSpace = "note";

		if (targetSlug === "journal" || (targetId && targetId.startsWith("journal:"))) {
			const dateStr = targetId?.startsWith("journal:")
				? targetId.slice("journal:".length)
				: m.journal_date;
			if (!dateStr || !isIsoDate(dateStr)) {
				return fail(m, "Journal append requires a valid device-local journal_date (YYYY-MM-DD)");
			}
			targetId = `journal:${dateStr}`;
			targetSlug = dateStr;
			targetSpace = "journal";
		}

		let existing: InternalNoteRow | null = null;
		if (targetId) {
			existing = this.getInternalNoteById(targetId);
		} else if (targetSlug) {
			existing = this.getInternalNoteBySlug(targetSlug);
		}

		if (!existing) {
			if (exceedsBodyLimit(appendText)) return fail(m, BODY_TOO_LARGE);
			const id = targetId ?? newUlid(nowMs);
			const rawSlug = targetSlug ? normalizeSlugForLookup(targetSlug) : slugify(id, targetSpace);
			const title = targetSpace === "journal" ? rawSlug : (targetSlug ?? rawSlug);

			const created = this.createNoteRow({
				id,
				rawSlug,
				space: targetSpace,
				title,
				body: appendText,
				sourceUrl: null,
				author: null,
				publishedAt: null,
				source,
				nowMs,
			});

			return noteResult(m, "applied", created);
		}

		if (existing.purged_at !== null) {
			if (!existing.id.startsWith("journal:")) {
				return noteResult(m, "ignored", existing);
			}
			if (exceedsBodyLimit(appendText)) return fail(m, BODY_TOO_LARGE);
			return noteResult(
				m,
				"applied",
				this.reinitPurgedJournal(existing, { body: appendText }, source, nowMs),
			);
		}

		const nextBody = computeAppendedBody(existing.body, appendText);
		if (exceedsBodyLimit(nextBody)) return fail(m, BODY_TOO_LARGE);
		const wasDeleted = existing.deleted_at !== null;
		const nextSlug = wasDeleted
			? this.ensureUniqueLiveSlug(existing.slug, existing.id)
			: existing.slug;
		const rev = this.nextRev();

		this.sql.exec(
			`UPDATE notes
			 SET slug = ?, body = ?, rev = ?, updated_at = ?, deleted_at = NULL
			 WHERE id = ?`,
			nextSlug,
			nextBody,
			rev,
			nowIso,
			existing.id,
		);
		this.syncNoteFts(existing.rowid, existing.title, nextBody, true);
		this.maybeRecordWriteSnapshot(
			existing.id,
			existing.title,
			existing.body,
			existing.rev,
			existing.title,
			nextBody,
			rev,
			source,
			nowMs,
			wasDeleted,
		);

		return noteResult(m, "applied", { id: existing.id, slug: nextSlug, rev });
	}

	private applyOneMutation(m: SyncMutation, nowMs: number): MutationResult {
		if (
			!m ||
			typeof m !== "object" ||
			typeof m.mutation_id !== "string" ||
			m.mutation_id.trim().length === 0
		) {
			return { mutation_id: "", status: "error", error: "Missing mutation_id" };
		}
		const duplicate = this.lookupAppliedMutation(m.mutation_id);
		if (duplicate) return duplicate;

		try {
			return this.ctx.storage.transactionSync(() => {
				let result: MutationResult;
				switch (m.op) {
					case "note.upsert":
						result = this.applyNoteUpsert(m, nowMs);
						break;
					case "note.delete":
						result = this.applyNoteDelete(m, nowMs);
						break;
					case "note.append":
						result = this.applyNoteAppend(m, nowMs);
						break;
					default:
						return {
							mutation_id: (m as { mutation_id?: string }).mutation_id ?? "",
							status: "error",
							error: "Unknown mutation op",
						};
				}
				if (result.status !== "error") {
					this.recordAppliedMutation(m.mutation_id, result, new Date(nowMs).toISOString());
				}
				return result;
			});
		} catch (err) {
			return {
				mutation_id: m.mutation_id,
				status: "error",
				error: err instanceof Error ? err.message : "Mutation failed",
			};
		}
	}

	// ---- Public RPC methods ----

	async sync(req: SyncRequest, options?: { nowMs?: number }): Promise<SyncResponse> {
		const sinceRev =
			typeof req.since_rev === "number" && Number.isFinite(req.since_rev) && req.since_rev >= 0
				? Math.floor(req.since_rev)
				: 0;
		const rawLimit =
			typeof req.limit === "number" && Number.isFinite(req.limit) ? req.limit : DEFAULT_SYNC_LIMIT;
		const limit = Math.min(MAX_SYNC_LIMIT, Math.max(1, Math.floor(rawLimit)));
		const mutations = Array.isArray(req.mutations) ? req.mutations : [];
		const nowMs = options?.nowMs ?? Date.now();

		return this.ctx.storage.transactionSync(() => {
			this.purgeExpiredTrash(nowMs);
			const results: MutationResult[] = [];
			for (const mutation of mutations) {
				results.push(this.applyOneMutation(mutation, nowMs));
			}

			if (mutations.length > 0) {
				this.pruneOldMutations(nowMs);
			}

			const headRev = this.getHeadRev();
			const rows = this.sql
				.exec<InternalNoteRow>(
					`SELECT rowid, ${NOTE_COLS} FROM notes WHERE rev > ? ORDER BY rev ASC LIMIT ?`,
					sinceRev,
					limit + 1,
				)
				.toArray();

			const hasMore = rows.length > limit;
			const pageRows = hasMore ? rows.slice(0, limit) : rows;
			const changes: SyncChange[] = pageRows.map((row) => ({
				entity: "note",
				rev: row.rev,
				data: stripInternalNote(row),
			}));
			const lastChange = changes[changes.length - 1];
			const nextSinceRev = hasMore && lastChange ? lastChange.rev : headRev;

			return {
				v: 1,
				head_rev: headRev,
				next_since_rev: nextSinceRev,
				has_more: hasMore,
				changes,
				results,
			};
		});
	}

	async applyMutation(
		mutation: SyncMutation,
		options?: { nowMs?: number },
	): Promise<NoteWriteOutcome> {
		const nowMs = options?.nowMs ?? Date.now();
		return this.ctx.storage.transactionSync(() => this.applyAndRead(mutation, nowMs));
	}

	/**
	 * `PUT /notes/:slug`: resolve the note the way `getNote` does (live, then trashed; a journal day by
	 * its deterministic id, whatever slug it holds), check the caller's precondition, and upsert, in one
	 * transaction so no write lands between check and apply. A retried `mutation_id` skips the check,
	 * so a write that already applied reads as a duplicate.
	 */
	async putNote(
		idOrSlug: string,
		input: NotePutInput,
		options?: { nowMs?: number },
	): Promise<NoteWriteOutcome | NotePutConflict> {
		const nowMs = options?.nowMs ?? Date.now();
		return this.ctx.storage.transactionSync(() => {
			const day = idOrSlug.trim();
			const row =
				input.space === "journal" && isIsoDate(day)
					? this.getInternalNoteById(`journal:${day}`)
					: this.getInternalNoteByIdOrSlug(idOrSlug, true);
			const existing = row && row.purged_at === null ? row : null;
			if (!this.lookupAppliedMutation(input.mutation_id)) {
				const conflict = putPreconditionFailure(idOrSlug, existing, input);
				if (conflict) return { conflict, current_rev: existing?.rev ?? null };
			}
			return this.applyAndRead(
				{
					mutation_id: input.mutation_id,
					op: "note.upsert",
					source: input.source,
					id: existing?.id,
					slug: existing ? undefined : idOrSlug,
					space: input.space,
					title: input.title ?? (existing ? undefined : idOrSlug),
					body: input.body,
					base_rev: input.base_rev,
				},
				nowMs,
			);
		});
	}

	/**
	 * `POST /cut`: one live Cut per source URL. Clipping a URL again overwrites its Cut in place
	 * (same id; the replaced text is snapshotted to history; unread again when the text
	 * changed) instead of adding a duplicate. A link-only clip never replaces a Cut. Lookup and
	 * write share one transaction, so two clips of the same URL can't both create a Cut.
	 */
	async saveCut(input: CutInput, options?: { nowMs?: number }): Promise<CutWriteOutcome> {
		const nowMs = options?.nowMs ?? Date.now();
		const body = input.body.replace(/\r\n/g, "\n");
		return this.ctx.storage.transactionSync(() => {
			const existing = this.sql
				.exec<InternalNoteRow>(
					`SELECT rowid, ${NOTE_COLS} FROM notes
					 WHERE space = 'cut' AND deleted_at IS NULL AND source_url = ?
					 ORDER BY updated_at DESC LIMIT 1`,
					input.source_url,
				)
				.toArray()[0];
			// A retried request still answers `duplicate`, even once its own Cut exists to match.
			if (existing && input.link_only && !this.lookupAppliedMutation(input.mutation_id)) {
				return {
					result: noteResult(input, "ignored", existing),
					note: stripInternalNote(existing),
					replaced: false,
				};
			}
			const textChanged =
				existing !== undefined && (existing.body !== body || existing.title !== input.title);
			const outcome = this.applyAndRead(
				{
					mutation_id: input.mutation_id,
					op: "note.upsert",
					source: input.source,
					id: existing?.id,
					space: "cut",
					title: input.title,
					body,
					source_url: input.source_url,
					author: input.author,
					published_at: input.published_at,
					read_at: existing && existing.body !== body ? null : undefined,
					snapshot_before: textChanged ? true : undefined,
				},
				nowMs,
			);
			return {
				...outcome,
				replaced: existing !== undefined && outcome.result.status === "applied",
			};
		});
	}

	/** MUST only be called inside transactionSync. */
	private applyAndRead(mutation: SyncMutation, nowMs: number): NoteWriteOutcome {
		const result = this.applyOneMutation(mutation, nowMs);
		this.pruneOldMutations(nowMs);
		let note: NoteRecord | null | undefined;
		if (result.entity === "note" && result.entity_id) {
			const row = this.getInternalNoteById(result.entity_id);
			note = row ? stripInternalNote(row) : null;
		}
		return { result, note };
	}

	async listNotes(options?: { space?: NoteSpace }): Promise<NoteSummary[]> {
		const space = options?.space ?? null;
		return this.sql
			.exec<NoteSummary>(
				`SELECT ${SUMMARY_COLS} FROM notes
				 WHERE (? IS NULL OR space = ?)
				   AND purged_at IS NULL
				   AND deleted_at IS NULL
				 ORDER BY updated_at DESC
				 LIMIT 1000`,
				space,
				space,
			)
			.toArray();
	}

	async getNote(idOrSlug: string): Promise<NoteRecord | null> {
		const row = this.getInternalNoteByIdOrSlug(idOrSlug, true);
		return row && row.purged_at === null ? stripInternalNote(row) : null;
	}

	/**
	 * Permanently purge a trashed note's content and revisions while keeping a minimal
	 * synced tombstone (`deleted_at` + `purged_at`) so offline devices never resurrect it.
	 */
	async permanentDeleteNote(
		idOrSlug: string,
	): Promise<{ ok: true } | { ok: false; status: 400 | 404; error: string }> {
		const nowMs = Date.now();
		const nowIso = new Date(nowMs).toISOString();
		return this.ctx.storage.transactionSync(() => {
			const existing = this.getInternalNoteByIdOrSlug(idOrSlug, true);
			if (!existing || existing.purged_at !== null) {
				return { ok: false, status: 404, error: "Note not found" };
			}
			if (existing.deleted_at === null) {
				return {
					ok: false,
					status: 400,
					error: "Note must be in Trash before permanent deletion",
				};
			}
			this.purgeNoteRow(existing, nowIso);
			return { ok: true };
		});
	}

	async searchNotes(
		rawQuery: string,
		options?: { space?: NoteSpace; limit?: number },
	): Promise<SearchResult[]> {
		const limit = Math.min(100, Math.max(1, options?.limit ?? 30));
		const ftsQuery = buildFtsMatchQuery(rawQuery);
		const space = options?.space ?? null;

		if (ftsQuery) {
			const rows = this.sql
				.exec<NoteSummary & { snippet: string; rank: number }>(
					`SELECT ${SUMMARY_COLS.replace(/(\w+)/g, "n.$1")},
					        snippet(notes_fts, 1, '', '', '…', 18) AS snippet,
					        bm25(notes_fts, 2.0, 1.0) AS rank
					 FROM notes_fts
					 JOIN notes n ON n.rowid = notes_fts.rowid
					 WHERE notes_fts MATCH ?
					   AND n.deleted_at IS NULL
					   AND (? IS NULL OR n.space = ?)
					 ORDER BY rank ASC, n.updated_at DESC
					 LIMIT ?`,
					ftsQuery,
					space,
					space,
					limit,
				)
				.toArray();

			return rows.map(({ snippet, rank, ...note }) => ({ note, snippet: snippet ?? "", rank }));
		}

		const needle = rawQuery.trim();
		if (needle.length === 0) return [];
		const likePattern = `%${needle.replace(/[\\%_]/g, "\\$&")}%`;
		const rows = this.sql
			.exec<NoteSummary & { snippet: string }>(
				`SELECT ${SUMMARY_COLS}, substr(body, 1, 120) AS snippet FROM notes
				 WHERE deleted_at IS NULL
				   AND (? IS NULL OR space = ?)
				   AND (title LIKE ? ESCAPE '\\' OR body LIKE ? ESCAPE '\\')
				 ORDER BY updated_at DESC
				 LIMIT ?`,
				space,
				space,
				likePattern,
				likePattern,
				limit,
			)
			.toArray();

		return rows.map(({ snippet, ...note }) => ({ note, snippet, rank: 0 }));
	}

	async getHistory(idOrSlug: string): Promise<{
		note: NoteRecord;
		revisions: NoteRevisionRecord[];
	} | null> {
		const row = this.getInternalNoteByIdOrSlug(idOrSlug, true);
		if (!row || row.purged_at !== null) return null;
		const revisions = this.sql
			.exec<NoteRevisionRecord>(
				`SELECT ${REVISION_COLS} FROM note_revisions WHERE note_id = ? ORDER BY created_at DESC, rowid DESC`,
				row.id,
			)
			.toArray();
		return { note: stripInternalNote(row), revisions };
	}

	async putSessions(sessions: NoteSession[]): Promise<void> {
		this.ctx.storage.kv.put("sessions", sessions);
	}

	async getSessions(): Promise<NoteSession[]> {
		return this.ctx.storage.kv.get<NoteSession[]>("sessions") ?? [];
	}
}
