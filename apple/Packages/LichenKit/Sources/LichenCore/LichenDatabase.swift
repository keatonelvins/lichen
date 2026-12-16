import Foundation
import GRDB
import LichenShared
import OSLog

/// iOS kills the Share Extension if it opens this, so only the app does.
public final class LichenDatabase: Sendable {
	private static let logger = Logger(subsystem: LichenIdentifiers.bundleID, category: "database")
	private static let summaryColumns = """
		id, slug, space, title, author, read_at, rev, updated_at, deleted_at,
		CASE WHEN space = 'journal' THEN substr(body, 1, 240) ELSE '' END AS preview_snippet
	"""

	private let writer: any DatabaseWriter

	public init(writer: any DatabaseWriter) throws {
		self.writer = writer
		try Self.migrator.migrate(writer)
	}

	public static func openOnDisk() throws -> LichenDatabase {
		let support = try FileManager.default.url(
			for: .applicationSupportDirectory,
			in: .userDomainMask,
			appropriateFor: nil,
			create: true
		)
		let dir = support.appendingPathComponent(LichenIdentifiers.databaseDirectoryName, isDirectory: true)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		let fileURL = dir.appendingPathComponent("lichen.sqlite")
		var config = Configuration()
		config.busyMode = .timeout(5)
		let pool = try DatabasePool(path: fileURL.path, configuration: config)
		return try LichenDatabase(writer: pool)
	}

	public static func inMemory() throws -> LichenDatabase {
		try LichenDatabase(writer: DatabaseQueue())
	}

	/// Keeps its first name, so databases from before the later migrations were folded in skip it.
	private static var migrator: DatabaseMigrator {
		var migrator = DatabaseMigrator()
		migrator.registerMigration("v1_initial_schema") { db in
			try db.execute(sql: """
				CREATE TABLE sync_meta (
					id INTEGER PRIMARY KEY CHECK (id = 1),
					head_rev INTEGER NOT NULL DEFAULT 0
				);
				INSERT INTO sync_meta (id, head_rev) VALUES (1, 0);

				CREATE TABLE notes (
					id TEXT PRIMARY KEY,
					slug TEXT NOT NULL,
					space TEXT NOT NULL CHECK (space IN ('note', 'journal', 'cut')),
					title TEXT NOT NULL,
					body TEXT NOT NULL DEFAULT '',
					source_url TEXT,
					author TEXT,
					published_at TEXT,
					read_at TEXT,
					rev INTEGER NOT NULL DEFAULT 0,
					created_at TEXT NOT NULL,
					updated_at TEXT NOT NULL,
					deleted_at TEXT,
					purged_at TEXT
				);
				CREATE INDEX idx_notes_space_updated ON notes(space, updated_at DESC) WHERE deleted_at IS NULL;
				CREATE INDEX idx_notes_slug ON notes(slug) WHERE deleted_at IS NULL;

				CREATE VIRTUAL TABLE notes_fts USING fts5(
					note_id UNINDEXED,
					title,
					body,
					tokenize = 'unicode61'
				);

				CREATE TABLE pending_mutations (
					mutation_id TEXT PRIMARY KEY,
					entity_type TEXT NOT NULL,
					entity_id TEXT NOT NULL,
					op TEXT NOT NULL,
					payload_json TEXT NOT NULL,
					base_rev INTEGER,
					in_flight INTEGER NOT NULL DEFAULT 0,
					created_at TEXT NOT NULL
				);
				CREATE INDEX idx_pending_mutations_entity ON pending_mutations(entity_type, entity_id, in_flight);

				CREATE TABLE note_revisions_cache (
					id TEXT PRIMARY KEY,
					note_id TEXT NOT NULL,
					title TEXT NOT NULL,
					body TEXT NOT NULL,
					source TEXT NOT NULL,
					rev INTEGER NOT NULL,
					created_at TEXT NOT NULL
				);
				CREATE INDEX idx_revisions_cache_note ON note_revisions_cache(note_id, created_at DESC);
			""")
		}
		return migrator
	}

	// MARK: - Sync Meta & Outbox (Async GRDB APIs for SyncEngine)

	public func headRev() async throws -> Int {
		try await writer.read { db in
			try Int.fetchOne(db, sql: "SELECT head_rev FROM sync_meta WHERE id = 1") ?? 0
		}
	}

	public func pendingMutationCount() async throws -> Int {
		try await writer.read { db in
			try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations") ?? 0
		}
	}

	public func oldestPendingMutationDate() async throws -> Date? {
		let raw: String? = try await writer.read { db in
			try String.fetchOne(db, sql: "SELECT MIN(created_at) FROM pending_mutations")
		}
		return raw.flatMap { LichenDate.parseISO8601($0) }
	}

	private static func hasPending(_ noteID: String, inFlightOnly: Bool = false, in db: Database) throws -> Bool {
		try Bool.fetchOne(
			db,
			sql: "SELECT EXISTS(SELECT 1 FROM pending_mutations WHERE entity_id = ? AND in_flight >= ?)",
			arguments: [noteID, inFlightOnly ? 1 : 0]
		) ?? false
	}

	/// Each note's oldest mutation, so its writes reach the server in order. A claimed row never changes
	/// again: a retry has to repeat it exactly.
	public func claimPendingMutations(limit: Int = 10) async throws -> [PendingMutation] {
		try await writer.write { db in
			var claimed = try PendingMutation.fetchAll(
				db,
				sql: """
					SELECT * FROM pending_mutations
					WHERE rowid IN (SELECT MIN(rowid) FROM pending_mutations GROUP BY entity_id)
					ORDER BY rowid ASC LIMIT ?
				""",
				arguments: [max(0, limit)]
			)
			for index in claimed.indices where !claimed[index].inFlight {
				try db.execute(
					sql: "UPDATE pending_mutations SET in_flight = 1 WHERE mutation_id = ?",
					arguments: [claimed[index].mutationID]
				)
				claimed[index].inFlight = true
			}
			return claimed
		}
	}

	// MARK: - Notes Queries

	/// Lightweight metadata summaries for list views and palette (never reads full Cut bodies).
	public func fetchNoteSummaries() throws -> [NoteSummary] {
		try writer.read { db in
			try NoteSummary.fetchAll(
				db,
				sql: "SELECT \(Self.summaryColumns) FROM notes WHERE deleted_at IS NULL AND purged_at IS NULL ORDER BY updated_at DESC"
			)
		}
	}

	public func fetchTrashedNoteSummaries() throws -> [NoteSummary] {
		try writer.read { db in
			try NoteSummary.fetchAll(
				db,
				sql: "SELECT \(Self.summaryColumns) FROM notes WHERE deleted_at IS NOT NULL AND purged_at IS NULL ORDER BY deleted_at DESC"
			)
		}
	}

	public func fetchNote(id: String) throws -> Note? {
		try writer.read { db in
			try Note.fetchOne(db, sql: "SELECT * FROM notes WHERE id = ? AND purged_at IS NULL", arguments: [id])
		}
	}

	public func fetchNote(slug: String) throws -> Note? {
		try writer.read { db in
			try Note.fetchOne(
				db,
				sql: "SELECT * FROM notes WHERE slug = ? AND deleted_at IS NULL AND purged_at IS NULL",
				arguments: [slug]
			)
		}
	}

	// MARK: - Notes Mutations

	/// Adds to the note's unsent edit if it has one. A history restore (`snapshotBefore`) queues behind it
	/// instead, so the server has that edit before the restore replaces it.
	@discardableResult
	public func saveLocalNote(
		_ fallbackNote: Note,
		patch: NotePatch
	) throws -> Note {
		var normalizedPatch = patch
		if let body = normalizedPatch.body {
			normalizedPatch.body = body.replacingOccurrences(of: "\r\n", with: "\n")
		}
		var normalizedFallback = fallbackNote
		normalizedFallback.body = normalizedFallback.body.replacingOccurrences(of: "\r\n", with: "\n")

		return try writer.write { db in
			let existing = try Note.fetchOne(db, sql: "SELECT * FROM notes WHERE id = ?", arguments: [normalizedPatch.id])
			let isReinitializingPurgedJournal = existing?.purgedAt != nil && normalizedPatch.id.hasPrefix("journal:")
			var target: Note
			if var current = existing, !isReinitializingPurgedJournal {
				if current.purgedAt != nil {
					return current
				}
				if let space = normalizedPatch.space { current.space = space }
				if let slug = normalizedPatch.slug { current.slug = slug }
				if let title = normalizedPatch.title { current.title = title }
				if let body = normalizedPatch.body { current.body = body }
				if let readAt = normalizedPatch.readAt { current.readAt = readAt }
				if !normalizedPatch.isReadStateOnly {
					current.updatedAt = LichenDate.iso8601Now()
				}
				current.deletedAt = nil
				target = current
			} else {
				target = normalizedFallback
				target.deletedAt = nil
				target.purgedAt = nil
				target.rev = 0
			}

			try Self.upsertNoteRow(target, in: db)

			if normalizedPatch.snapshotBefore != true,
			   let queued = try PendingMutation.fetchOne(
				db,
				sql: """
					SELECT * FROM pending_mutations
					WHERE entity_id = ? AND op = 'note.upsert' AND in_flight = 0
					ORDER BY rowid DESC LIMIT 1
				""",
				arguments: [target.id]
			) {
				var wire = try queued.wire()
				wire.patch = wire.patch.merged(with: normalizedPatch)
				try db.execute(
					sql: "UPDATE pending_mutations SET payload_json = ? WHERE mutation_id = ?",
					arguments: [try PendingMutation.payload(wire), queued.mutationID]
				)
			} else {
				let baseRev: Int? = if !isReinitializingPurgedJournal, let existing, existing.rev > 0 {
					existing.rev
				} else {
					nil
				}
				try PendingMutation(.upsert(mutationID: ULID.generate(), baseRev: baseRev, patch: normalizedPatch)).insert(db)
			}
			return target
		}
	}

	public func deleteLocalNote(id: String) throws {
		try writer.write { db in
			guard var note = try Note.fetchOne(db, sql: "SELECT * FROM notes WHERE id = ?", arguments: [id]) else {
				return
			}
			let hasInFlight = try Self.hasPending(id, inFlightOnly: true, in: db)

			// `updatedAt` stays: trashing isn't an edit, so a restored note keeps its place.
			note.deletedAt = LichenDate.iso8601Now()
			try Self.upsertNoteRow(note, in: db)

			guard note.rev > 0 || hasInFlight else {
				try db.execute(sql: "DELETE FROM pending_mutations WHERE entity_id = ?", arguments: [id])
				return
			}

			// Unsent edits go first, so Trash gets the latest text.
			try PendingMutation(.delete(mutationID: ULID.generate(), baseRev: note.rev > 0 ? note.rev : nil, id: id)).insert(db)
		}
	}

	public func restoreLocalNote(id: String) throws -> Note? {
		try writer.write { db in
			guard var note = try Note.fetchOne(
				db,
				sql: "SELECT * FROM notes WHERE id = ? AND purged_at IS NULL",
				arguments: [id]
			) else {
				return nil
			}
			note.deletedAt = nil
			try Self.upsertNoteRow(note, in: db)

			let patch = NotePatch(
				id: note.id,
				space: note.space,
				slug: note.slug,
				title: note.title,
				body: note.body
			)
			try PendingMutation(.upsert(mutationID: ULID.generate(), baseRev: note.rev > 0 ? note.rev : nil, patch: patch)).insert(db)
			return note
		}
	}

	public func applyAuthoritativeNote(_ note: Note, force: Bool = false) async throws {
		try await writer.write { db in
			if !force, try Self.hasPending(note.id, in: db) { return }
			try Self.upsertNoteRow(note, in: db)
		}
	}

	// MARK: - FTS5 Search

	public static func buildFTSQuery(_ raw: String) -> String? {
		let forbidden = CharacterSet(charactersIn: "\"*^():")
		let tokens = raw
			.trimmingCharacters(in: .whitespacesAndNewlines)
			.components(separatedBy: .whitespacesAndNewlines)
			.map { $0.components(separatedBy: forbidden).joined() }
			.filter { !$0.isEmpty && $0.rangeOfCharacter(from: .alphanumerics) != nil }

		guard !tokens.isEmpty else { return nil }
		return tokens
			.map { "\"\($0)\"*" }
			.joined(separator: " ")
	}

	public func searchNotesFTS(
		query: String,
		limit: Int = 30
	) throws -> [NoteSearchMatch] {
		let clampedLimit = min(100, max(1, limit))
		return try writer.read { db in
			if let fts = Self.buildFTSQuery(query) {
				let rows = try Row.fetchAll(
					db,
					sql: """
						SELECT n.id AS note_id,
						       snippet(notes_fts, 2, '', '', '…', 18) AS snippet,
						       bm25(notes_fts, 0.0, 2.0, 1.0) AS rank
						FROM notes_fts
						JOIN notes n ON n.id = notes_fts.note_id
						WHERE notes_fts MATCH ?
						  AND n.deleted_at IS NULL
						  AND n.purged_at IS NULL
						ORDER BY rank ASC, n.updated_at DESC
						LIMIT ?
					""",
					arguments: [fts, clampedLimit]
				)
				return rows.map { row in
					NoteSearchMatch(
						noteID: row["note_id"] ?? "",
						snippet: row["snippet"] ?? "",
						rank: row["rank"] ?? 0
					)
				}
			}

			let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
			guard !trimmed.isEmpty else { return [] }
			let escaped = trimmed
				.replacingOccurrences(of: "\\", with: "\\\\")
				.replacingOccurrences(of: "%", with: "\\%")
				.replacingOccurrences(of: "_", with: "\\_")
			let pattern = "%\(escaped)%"
			let rows = try Row.fetchAll(
				db,
				sql: """
					SELECT id, substr(body, 1, 120) AS snippet FROM notes
					WHERE deleted_at IS NULL AND purged_at IS NULL
					  AND (title LIKE ? ESCAPE '\\' OR body LIKE ? ESCAPE '\\')
					ORDER BY updated_at DESC
					LIMIT ?
				""",
				arguments: [pattern, pattern, clampedLimit]
			)
			return rows.map { row in
				NoteSearchMatch(noteID: row["id"] ?? "", snippet: row["snippet"] ?? "", rank: 0)
			}
		}
	}

	// MARK: - Apply Server Sync Response

	public func applySyncPage(
		results: [SyncMutationResultDTO],
		changes: [SyncChangeDTO],
		nextSinceRev: Int,
		openDirtyNoteID: String?
	) async throws {
		try await writer.write { db in
			let remoteNotesByID = Dictionary(uniqueKeysWithValues: changes.map { ($0.data.id, $0.data) })
			var needsFullReconcile = false

			for result in results {
				if result.status == "error" {
					Self.logger.error(
						"Server rejected mutation \(result.mutationID, privacy: .public): \(result.error ?? "unknown", privacy: .private)"
					)
					try db.execute(
						sql: "DELETE FROM pending_mutations WHERE mutation_id = ?",
						arguments: [result.mutationID]
					)
					needsFullReconcile = true
					continue
				}

				let wasIgnored = result.status == "ignored"
					|| (result.status == "duplicate" && result.originalStatus == "ignored")
				if wasIgnored,
				   let entityID = result.entityID,
				   remoteNotesByID[entityID] == nil
				{
					// The server kept its own version and this page doesn't have it, so fetch everything again.
					needsFullReconcile = true
				}

				let wasApplied = result.status == "applied"
					|| (result.status == "duplicate" && result.originalStatus != "ignored")
				if wasApplied, let entityID = result.entityID, let newRev = result.rev {
					let followUps = try PendingMutation.fetchAll(
						db,
						sql: "SELECT * FROM pending_mutations WHERE entity_id = ? AND in_flight = 0 AND mutation_id != ?",
						arguments: [entityID, result.mutationID]
					)
					for row in followUps {
						var wire = try row.wire()
						wire.baseRev = newRev
						try db.execute(
							sql: "UPDATE pending_mutations SET base_rev = ?, payload_json = ? WHERE mutation_id = ?",
							arguments: [newRev, try PendingMutation.payload(wire), row.mutationID]
						)
					}
				}

				try db.execute(
					sql: "DELETE FROM pending_mutations WHERE mutation_id = ?",
					arguments: [result.mutationID]
				)
			}

			// Nothing below touches the outbox, so one read covers every change in the page.
			let stillPending = try Set(String.fetchAll(db, sql: "SELECT DISTINCT entity_id FROM pending_mutations"))
			for change in changes {
				let remote = change.data
				if stillPending.contains(remote.id) { continue }

				if remote.id == openDirtyNoteID {
					// Don't take the new rev, so the server sees a conflict and keeps the text it replaces.
					let local = try Note.fetchOne(db, sql: "SELECT * FROM notes WHERE id = ?", arguments: [remote.id])
					if local?.body != remote.body || local?.title != remote.title { continue }
				}

				try Self.upsertNoteRow(remote, in: db)
			}

			if needsFullReconcile {
				try db.execute(sql: "UPDATE sync_meta SET head_rev = 0 WHERE id = 1")
			} else {
				try db.execute(
					sql: "UPDATE sync_meta SET head_rev = MAX(head_rev, ?) WHERE id = 1",
					arguments: [nextSinceRev]
				)
			}
		}
	}

	// MARK: - History Read Cache

	public func cacheRevisions(_ revisions: [NoteRevision], for noteID: String) throws {
		try writer.write { db in
			try db.execute(sql: "DELETE FROM note_revisions_cache WHERE note_id = ?", arguments: [noteID])
			for rev in revisions {
				try rev.insert(db)
			}
		}
	}

	public func fetchCachedRevisions(for noteID: String) throws -> [NoteRevision] {
		try writer.read { db in
			try NoteRevision.fetchAll(
				db,
				sql: "SELECT * FROM note_revisions_cache WHERE note_id = ? ORDER BY created_at DESC, rowid DESC",
				arguments: [noteID]
			)
		}
	}

	// MARK: - Internal SQLite / FTS5 Helper

	/// `==` treats differently normalized Unicode as equal, but the tokenizer does not.
	private static func sameBytes(_ lhs: String, _ rhs: String) -> Bool {
		lhs.utf8.elementsEqual(rhs.utf8)
	}

	/// Every write to `notes` comes through here, so `notes_fts` holds exactly the live rows' current text.
	/// Rebuilding a long note's index is slow, so a write that leaves its text alone skips it.
	private static func upsertNoteRow(_ note: Note, in db: Database) throws {
		let previous = try Row.fetchOne(
			db,
			sql: "SELECT title, body, deleted_at IS NULL AND purged_at IS NULL AS live FROM notes WHERE id = ?",
			arguments: [note.id]
		)
		if previous != nil {
			try note.update(db)
		} else {
			try note.insert(db)
		}

		let isLive = note.deletedAt == nil && note.purgedAt == nil
		if let previous, previous["live"] == isLive,
		   !isLive || (Self.sameBytes(previous["title"], note.title) && Self.sameBytes(previous["body"], note.body))
		{
			return
		}
		try db.execute(sql: "DELETE FROM notes_fts WHERE note_id = ?", arguments: [note.id])
		if isLive {
			try db.execute(
				sql: "INSERT INTO notes_fts (note_id, title, body) VALUES (?, ?, ?)",
				arguments: [note.id, note.title, note.body]
			)
		}
	}
}
