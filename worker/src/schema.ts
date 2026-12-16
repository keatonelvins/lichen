export function initSchema(sql: SqlStorage): void {
	sql.exec(`
		CREATE TABLE IF NOT EXISTS sync_state (
			id INTEGER PRIMARY KEY CHECK (id = 1),
			head_rev INTEGER NOT NULL DEFAULT 0
		);
		INSERT OR IGNORE INTO sync_state (id, head_rev) VALUES (1, 0);

		CREATE TABLE IF NOT EXISTS applied_mutations (
			mutation_id TEXT PRIMARY KEY,
			result_json TEXT NOT NULL,
			created_at TEXT NOT NULL
		);
		CREATE INDEX IF NOT EXISTS idx_applied_mutations_created
			ON applied_mutations(created_at);

		CREATE TABLE IF NOT EXISTS notes (
			id TEXT PRIMARY KEY,
			slug TEXT NOT NULL,
			space TEXT NOT NULL CHECK (space IN ('note', 'journal', 'cut')),
			title TEXT NOT NULL,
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
		CREATE UNIQUE INDEX IF NOT EXISTS idx_notes_slug_live
			ON notes(slug) WHERE deleted_at IS NULL;
		CREATE INDEX IF NOT EXISTS idx_notes_rev ON notes(rev);
		CREATE INDEX IF NOT EXISTS idx_notes_space_updated
			ON notes(space, updated_at DESC) WHERE deleted_at IS NULL;
		CREATE INDEX IF NOT EXISTS idx_notes_cut_source
			ON notes(source_url, updated_at DESC) WHERE space = 'cut' AND deleted_at IS NULL;
		CREATE INDEX IF NOT EXISTS idx_notes_trash
			ON notes(deleted_at) WHERE deleted_at IS NOT NULL AND purged_at IS NULL;

		CREATE VIRTUAL TABLE IF NOT EXISTS notes_fts USING fts5(
			title,
			body,
			tokenize = 'unicode61'
		);

		CREATE TABLE IF NOT EXISTS note_revisions (
			id TEXT PRIMARY KEY,
			note_id TEXT NOT NULL,
			title TEXT NOT NULL,
			body TEXT NOT NULL,
			source TEXT NOT NULL CHECK (source IN ('app', 'cli', 'conflict')),
			rev INTEGER NOT NULL,
			created_at TEXT NOT NULL
		);
		CREATE INDEX IF NOT EXISTS idx_note_revisions_note_created
			ON note_revisions(note_id, created_at DESC);
	`);
}
