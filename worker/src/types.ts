export type NoteSpace = "note" | "journal" | "cut";
export type MutationSource = "app" | "cli";
export type RevisionSource = "app" | "cli" | "conflict";

export type NoteRecord = {
	id: string;
	slug: string;
	space: NoteSpace;
	title: string;
	body: string;
	source_url: string | null;
	author: string | null;
	published_at: string | null;
	read_at: string | null;
	rev: number;
	created_at: string;
	updated_at: string;
	deleted_at: string | null;
	purged_at: string | null;
};

export type NoteRevisionRecord = {
	id: string;
	note_id: string;
	title: string;
	body: string;
	source: RevisionSource;
	rev: number;
	created_at: string;
};

export interface NoteUpsertMutation {
	mutation_id: string;
	op: "note.upsert";
	source?: MutationSource;
	id?: string;
	slug?: string;
	space?: NoteSpace;
	title?: string;
	body?: string;
	source_url?: string | null;
	author?: string | null;
	published_at?: string | null;
	read_at?: string | null;
	base_rev?: number | null;
	snapshot_before?: boolean;
}

export interface NoteDeleteMutation {
	mutation_id: string;
	op: "note.delete";
	id: string;
	base_rev?: number | null;
}

export interface NoteAppendMutation {
	mutation_id: string;
	op: "note.append";
	source?: MutationSource;
	id?: string;
	slug?: string;
	journal_date?: string;
	text: string;
}

export type SyncMutation = NoteUpsertMutation | NoteDeleteMutation | NoteAppendMutation;

/**
 * `PUT /notes/:slug`. `if_rev` (the note must be at exactly this rev) and `if_absent` (no live or
 * trashed note at this slug, or journal day when `space` is `journal`) are optional preconditions,
 * checked in the write's transaction.
 */
export interface NotePutInput {
	mutation_id: string;
	source: MutationSource;
	title?: string;
	body?: string;
	space?: NoteSpace;
	base_rev?: number | null;
	if_rev?: number;
	if_absent?: boolean;
}

/** `POST /cut`: an article a client already extracted, under its canonical source URL. */
export interface CutInput {
	mutation_id: string;
	source: MutationSource;
	source_url: string;
	title: string;
	body: string;
	author: string | null;
	published_at: string | null;
	/** The client could not extract the page and saved just its link. */
	link_only: boolean;
}

export type NoteWriteOutcome = { result: MutationResult; note?: NoteRecord | null };

/**
 * `replaced`: this request matched a live Cut of the same URL and wrote over it. True even for an
 * identical re-clip, which writes nothing; false for a retried request.
 */
export type CutWriteOutcome = NoteWriteOutcome & { replaced: boolean };

/** A `PUT /notes/:slug` whose precondition failed; nothing was written. */
export interface NotePutConflict {
	conflict: string;
	current_rev: number | null;
}

export interface MutationResult {
	mutation_id: string;
	status: "applied" | "duplicate" | "ignored" | "error";
	original_status?: "applied" | "ignored";
	entity?: "note";
	entity_id?: string;
	slug?: string;
	rev?: number;
	error?: string;
}

/** Which note was in front on the phone, and how much was typed. */
export interface NoteSession {
	note: string;
	space: NoteSpace;
	start: string;
	end: string;
	inserted: number;
	deleted: number;
}

export interface SyncChange {
	entity: "note";
	rev: number;
	data: NoteRecord;
}

export interface SyncRequest {
	v: 1;
	since_rev: number;
	limit?: number;
	mutations?: SyncMutation[];
}

export interface SyncResponse {
	v: 1;
	head_rev: number;
	next_since_rev: number;
	has_more: boolean;
	changes: SyncChange[];
	results: MutationResult[];
}

/** A note as lists and search return it: everything but the body (`GET /notes/:slug` has that). */
export type NoteSummary = Omit<NoteRecord, "body">;

export interface SearchResult {
	note: NoteSummary;
	snippet: string;
	rank: number;
}
