import Foundation
import GRDB
import LichenShared
import OSLog

/// Outbox patch for `note.upsert` — optional fields preserve metadata-vs-body independence.
public struct NotePatch: Codable, Sendable, Equatable {
	public var id: String
	public var space: NoteSpace?
	public var slug: String?
	public var title: String?
	public var body: String?
	public var sourceURL: String?
	public var author: String?
	public var publishedAt: String?
	/// `.none` leaves `read_at` untouched; `.some(nil)` marks unread (`read_at = null`); `.some(iso)` marks read.
	public var readAt: String??
	public var snapshotBefore: Bool?

	public enum CodingKeys: String, CodingKey {
		case id
		case space
		case slug
		case title
		case body
		case sourceURL = "source_url"
		case author
		case publishedAt = "published_at"
		case readAt = "read_at"
		case snapshotBefore = "snapshot_before"
	}

	public init(
		id: String,
		space: NoteSpace? = nil,
		slug: String? = nil,
		title: String? = nil,
		body: String? = nil,
		sourceURL: String? = nil,
		author: String? = nil,
		publishedAt: String? = nil,
		readAt: String?? = nil,
		snapshotBefore: Bool? = nil
	) {
		self.id = id
		self.space = space
		self.slug = slug
		self.title = title
		self.body = body
		self.sourceURL = sourceURL
		self.author = author
		self.publishedAt = publishedAt
		self.readAt = readAt
		self.snapshotBefore = snapshotBefore
	}

	/// Hand-written only for `read_at`: the synthesized decoder reads an explicit `null` as "absent".
	/// (The synthesized encoder already writes `.some(nil)` as `null` and skips `.none`.)
	public init(from decoder: Decoder) throws {
		let c = try decoder.container(keyedBy: CodingKeys.self)
		self.id = try c.decode(String.self, forKey: .id)
		self.space = try c.decodeIfPresent(NoteSpace.self, forKey: .space)
		self.slug = try c.decodeIfPresent(String.self, forKey: .slug)
		self.title = try c.decodeIfPresent(String.self, forKey: .title)
		self.body = try c.decodeIfPresent(String.self, forKey: .body)
		self.sourceURL = try c.decodeIfPresent(String.self, forKey: .sourceURL)
		self.author = try c.decodeIfPresent(String.self, forKey: .author)
		self.publishedAt = try c.decodeIfPresent(String.self, forKey: .publishedAt)
		self.readAt = c.contains(.readAt) ? .some(try c.decodeIfPresent(String.self, forKey: .readAt)) : nil
		self.snapshotBefore = try c.decodeIfPresent(Bool.self, forKey: .snapshotBefore)
	}

	public var isReadStateOnly: Bool {
		readAt != nil
			&& space == nil && slug == nil && title == nil && body == nil
			&& sourceURL == nil && author == nil && publishedAt == nil && snapshotBefore == nil
	}

	/// This patch with every field `newer` sets laid over it.
	public func merged(with newer: NotePatch) -> NotePatch {
		var copy = self
		copy.space = newer.space ?? copy.space
		copy.slug = newer.slug ?? copy.slug
		copy.title = newer.title ?? copy.title
		copy.body = newer.body ?? copy.body
		copy.sourceURL = newer.sourceURL ?? copy.sourceURL
		copy.author = newer.author ?? copy.author
		copy.publishedAt = newer.publishedAt ?? copy.publishedAt
		if let readAt = newer.readAt { copy.readAt = readAt }
		if newer.snapshotBefore == true { copy.snapshotBefore = true }
		return copy
	}
}

/// Wire mutation stored verbatim as JSON in `pending_mutations.payload_json` and sent directly to `POST /sync`:
/// the patch's fields, flat, beside the mutation's own.
@dynamicMemberLookup
public struct NoteMutationWire: Codable, Sendable, Equatable {
	public var mutationID: String
	public var op: String
	public var source: String?
	public var baseRev: Int?
	public var patch: NotePatch

	private enum CodingKeys: String, CodingKey {
		case mutationID = "mutation_id"
		case op
		case source
		case baseRev = "base_rev"
	}

	public init(mutationID: String, op: String, source: String?, baseRev: Int?, patch: NotePatch) {
		self.mutationID = mutationID
		self.op = op
		self.source = source
		self.baseRev = baseRev
		self.patch = patch
	}

	public init(from decoder: Decoder) throws {
		let c = try decoder.container(keyedBy: CodingKeys.self)
		self.mutationID = try c.decode(String.self, forKey: .mutationID)
		self.op = try c.decode(String.self, forKey: .op)
		self.source = try c.decodeIfPresent(String.self, forKey: .source)
		self.baseRev = try c.decodeIfPresent(Int.self, forKey: .baseRev)
		self.patch = try NotePatch(from: decoder)
	}

	public func encode(to encoder: Encoder) throws {
		var c = encoder.container(keyedBy: CodingKeys.self)
		try c.encode(mutationID, forKey: .mutationID)
		try c.encode(op, forKey: .op)
		try c.encodeIfPresent(source, forKey: .source)
		try c.encodeIfPresent(baseRev, forKey: .baseRev)
		try patch.encode(to: encoder)
	}

	public subscript<Value>(dynamicMember keyPath: KeyPath<NotePatch, Value>) -> Value {
		patch[keyPath: keyPath]
	}

	public static func upsert(mutationID: String, baseRev: Int?, patch: NotePatch) -> NoteMutationWire {
		NoteMutationWire(mutationID: mutationID, op: "note.upsert", source: "app", baseRev: baseRev, patch: patch)
	}

	public static func delete(mutationID: String, baseRev: Int?, id: String) -> NoteMutationWire {
		NoteMutationWire(mutationID: mutationID, op: "note.delete", source: nil, baseRev: baseRev, patch: NotePatch(id: id))
	}
}

public struct PendingMutation: Codable, Sendable, Equatable, Identifiable, FetchableRecord, PersistableRecord {
	public static let databaseTableName = "pending_mutations"

	public var mutationID: String
	public var entityType: String
	public var entityID: String
	public var op: String
	public var payloadJSON: String
	public var baseRev: Int?
	public var inFlight: Bool
	public var createdAt: String

	public var id: String { mutationID }

	public enum CodingKeys: String, CodingKey {
		case mutationID = "mutation_id"
		case entityType = "entity_type"
		case entityID = "entity_id"
		case op
		case payloadJSON = "payload_json"
		case baseRev = "base_rev"
		case inFlight = "in_flight"
		case createdAt = "created_at"
	}

	public init(
		mutationID: String = ULID.generate(),
		entityID: String,
		op: String,
		payloadJSON: String,
		baseRev: Int?,
		inFlight: Bool = false,
		createdAt: String = LichenDate.iso8601Now()
	) {
		self.mutationID = mutationID
		self.entityType = "note"
		self.entityID = entityID
		self.op = op
		self.payloadJSON = payloadJSON
		self.baseRev = baseRev
		self.inFlight = inFlight
		self.createdAt = createdAt
	}

	/// A fresh outbox row carrying `wire`.
	init(_ wire: NoteMutationWire) throws {
		self.init(
			mutationID: wire.mutationID,
			entityID: wire.patch.id,
			op: wire.op,
			payloadJSON: try Self.payload(wire),
			baseRev: wire.baseRev
		)
	}

	static func payload(_ wire: NoteMutationWire) throws -> String {
		String(decoding: try JSONEncoder().encode(wire), as: UTF8.self)
	}

	public func wire() throws -> NoteMutationWire {
		try JSONDecoder().decode(NoteMutationWire.self, from: Data(payloadJSON.utf8))
	}
}

/// Local SQLite + FTS5 mirror managed via GRDB.swift.
/// Never opened by the Share Extension (only by the main Lichen app).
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

	/// On-disk WAL database inside Application Support (Debug and Release use separate folders).
	public static func openOnDisk(at url: URL? = nil) throws -> LichenDatabase {
		let fileURL: URL
		if let url {
			fileURL = url
		} else {
			let support = try FileManager.default.url(
				for: .applicationSupportDirectory,
				in: .userDomainMask,
				appropriateFor: nil,
				create: true
			)
			let dir = support.appendingPathComponent(LichenIdentifiers.databaseDirectoryName, isDirectory: true)
			try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
			fileURL = dir.appendingPathComponent("lichen.sqlite")
		}
		var config = Configuration()
		config.foreignKeysEnabled = true
		config.busyMode = .timeout(5)
		let pool = try DatabasePool(path: fileURL.path, configuration: config)
		return try LichenDatabase(writer: pool)
	}

	/// In-memory database for unit tests and SwiftUI previews.
	public static func inMemory() throws -> LichenDatabase {
		var config = Configuration()
		config.foreignKeysEnabled = true
		let queue = try DatabaseQueue(configuration: config)
		return try LichenDatabase(writer: queue)
	}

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
					font TEXT NOT NULL DEFAULT 'kozo' CHECK (font IN ('kozo', 'bolex')),
					body TEXT NOT NULL DEFAULT '',
					source_url TEXT,
					author TEXT,
					published_at TEXT,
					conflict_rev_id TEXT,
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
					base_rev INTEGER,
					rev INTEGER NOT NULL,
					created_at TEXT NOT NULL
				);
				CREATE INDEX idx_revisions_cache_note ON note_revisions_cache(note_id, created_at DESC);
			""")
		}
		migrator.registerMigration("v2_distill") { db in
			try db.execute(sql: """
				DROP TABLE IF EXISTS events;
				DROP TABLE IF EXISTS rss_feeds_cache;
				DROP TABLE IF EXISTS rss_items_cache;
				DELETE FROM note_revisions_cache;
				DELETE FROM pending_mutations WHERE entity_type != 'note';
			""")
			// Upgrade any pre-distill outbox rows (stored as bare NotePatch / EntityDeletePayload) to NoteMutationWire.
			let existing = try PendingMutation.fetchAll(db, sql: "SELECT * FROM pending_mutations")
			let decoder = JSONDecoder()
			let encoder = JSONEncoder()
			for row in existing {
				let data = Data(row.payloadJSON.utf8)
				if (try? decoder.decode(NoteMutationWire.self, from: data)) != nil {
					continue
				}
				let wire: NoteMutationWire
				if row.op == "note.delete" {
					wire = .delete(mutationID: row.mutationID, baseRev: row.baseRev, id: row.entityID)
				} else if let patch = try? decoder.decode(NotePatch.self, from: data) {
					wire = .upsert(mutationID: row.mutationID, baseRev: row.baseRev, patch: patch)
				} else {
					Self.logger.warning("Dropping undecodable legacy outbox mutation \(row.mutationID, privacy: .public) (op=\(row.op, privacy: .public))")
					try db.execute(sql: "DELETE FROM pending_mutations WHERE mutation_id = ?", arguments: [row.mutationID])
					continue
				}
				let json = String(decoding: try encoder.encode(wire), as: UTF8.self)
				try db.execute(
					sql: "UPDATE pending_mutations SET payload_json = ? WHERE mutation_id = ?",
					arguments: [json, row.mutationID]
				)
			}
		}
		migrator.registerMigration("v3_read_at") { db in
			let hasReadAt = try db.columns(in: "notes").contains { $0.name == "read_at" }
			if !hasReadAt {
				try db.execute(sql: "ALTER TABLE notes ADD COLUMN read_at TEXT")
			}
		}
		migrator.registerMigration("v4_drop_font") { db in
			// Every note is set in Kozo, so notes no longer carry a body face.
			try db.execute(sql: "ALTER TABLE notes DROP COLUMN font")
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

	public func hasPendingMutations(for noteID: String) throws -> Bool {
		try writer.read { try Self.hasPending(noteID, in: $0) }
	}

	public func hasInFlightMutations(for noteID: String) throws -> Bool {
		try writer.read { try Self.hasPending(noteID, inFlightOnly: true, in: $0) }
	}

	private static func hasPending(_ noteID: String, inFlightOnly: Bool = false, in db: Database) throws -> Bool {
		try Bool.fetchOne(
			db,
			sql: "SELECT EXISTS(SELECT 1 FROM pending_mutations WHERE entity_id = ? AND in_flight >= ?)",
			arguments: [noteID, inFlightOnly ? 1 : 0]
		) ?? false
	}

	/// Claim at most ONE mutation per `entity_id` (its oldest) ordered by `rowid ASC`, up to `limit` distinct notes.
	/// Once marked `in_flight = 1`, a row is never reset back to `0` and never coalesced with later edits.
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

	/// Apply `patch` onto the latest DB row inside one atomic transaction and enqueue or coalesce
	/// into a non-in-flight `NoteMutationWire` outbox row.
	/// Patches with `snapshotBefore == true` (history restore) never coalesce over an unsent upsert
	/// so unsynced local edits reach the server first and are preserved before the restore applies.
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
				if let sourceURL = normalizedPatch.sourceURL { current.sourceURL = sourceURL }
				if let author = normalizedPatch.author { current.author = author }
				if let publishedAt = normalizedPatch.publishedAt { current.publishedAt = publishedAt }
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

			// Coalesce ONLY into an un-sent (`in_flight = 0`) note.upsert when not requesting a pre-restore snapshot.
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

			try db.execute(
				sql: "DELETE FROM pending_mutations WHERE entity_id = ? AND in_flight = 0",
				arguments: [id]
			)
			guard note.rev > 0 || hasInFlight else { return }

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

	public func purgeLocalNote(id: String) throws {
		try writer.write { db in
			try db.execute(sql: "DELETE FROM notes_fts WHERE note_id = ?", arguments: [id])
			try db.execute(sql: "DELETE FROM note_revisions_cache WHERE note_id = ?", arguments: [id])
			try db.execute(sql: "DELETE FROM pending_mutations WHERE entity_id = ?", arguments: [id])
			try db.execute(sql: "DELETE FROM notes WHERE id = ?", arguments: [id])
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
			.map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"*" }
			.joined(separator: " ")
	}

	public func searchNotesFTS(
		query: String,
		space: NoteSpace? = nil,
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
						  AND (? IS NULL OR n.space = ?)
						ORDER BY rank ASC, n.updated_at DESC
						LIMIT ?
					""",
					arguments: [fts, space?.rawValue, space?.rawValue, clampedLimit]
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
					  AND (? IS NULL OR space = ?)
					  AND (title LIKE ? ESCAPE '\\' OR body LIKE ? ESCAPE '\\')
					ORDER BY updated_at DESC
					LIMIT ?
				""",
				arguments: [space?.rawValue, space?.rawValue, pattern, pattern, clampedLimit]
			)
			return rows.map { row in
				NoteSearchMatch(noteID: row["id"] ?? "", snippet: row["snippet"] ?? "", rank: 0)
			}
		}
	}

	// MARK: - Apply Server Sync Response

	/// Atomically apply one page of `/sync` response:
	/// - Deletes acknowledged mutations.
	/// - Advances follow-up `base_rev` only when the server returned the exact body we sent.
	/// - Never overwrites `body` or `rev` on `openDirtyNoteID` while the user has unsaved edits.
	public func applySyncPage(
		sentMutations: [PendingMutation],
		results: [SyncMutationResultDTO],
		changes: [SyncChangeDTO],
		nextSinceRev: Int,
		openDirtyNoteID: String?
	) async throws {
		try await writer.write { db in
			let sentByID = Dictionary(uniqueKeysWithValues: sentMutations.map { ($0.mutationID, $0) })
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
					// Server ignored this mutation (e.g. stale delete vs remote edit, or purged tombstone)
					// and its authoritative row wasn't in this page; reconcile so local state cannot diverge.
					needsFullReconcile = true
				}

				let wasApplied = result.status == "applied"
					|| (result.status == "duplicate" && result.originalStatus != "ignored")
				if let entityID = result.entityID,
				   let newRev = result.rev,
				   wasApplied,
				   let sent = sentByID[result.mutationID]
				{
					var safeToAdvance = true
					if sent.op == "note.upsert",
					   let remote = remoteNotesByID[entityID],
					   let sentBody = try? sent.wire().patch.body,
					   remote.body.replacingOccurrences(of: "\r\n", with: "\n") != sentBody.replacingOccurrences(of: "\r\n", with: "\n")
					{
						safeToAdvance = false
					}
					if safeToAdvance {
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

				if remote.id == openDirtyNoteID,
				   let local = try Note.fetchOne(db, sql: "SELECT * FROM notes WHERE id = ?", arguments: [remote.id]),
				   local.body != remote.body || local.title != remote.title
				{
					// Keep local content AND old local.rev untouched so flushing sends the real base_rev
					// and the server preserves the overwritten remote text in note_revisions.
					continue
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

	/// Every write to `notes` comes through here (or `purgeLocalNote`), which keeps `notes_fts` holding
	/// exactly the live rows' current text. A write that leaves the indexed text as it was (read state,
	/// a trashed note, the server echoing an edit back) skips re-tokenizing the body.
	/// Byte equality: `==` treats differently-normalized Unicode as equal, but the tokenizer does not.
	private static func sameBytes(_ lhs: String, _ rhs: String) -> Bool {
		lhs.utf8.elementsEqual(rhs.utf8)
	}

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
