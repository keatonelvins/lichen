import Foundation
import GRDB
import Synchronization
import Testing
@testable import LichenCore
@testable import LichenShared

struct LichenSharedTests {
	@Test func `slugifier normalizes diacritics, punctuation, and ISO dates`() {
		#expect(Slugifier.slugify("Café & Morning Notes!") == "cafe-morning-notes")
		#expect(Slugifier.isISODate("2026-12-03"))
		#expect(!Slugifier.isISODate("2026-02-30"))
		#expect(!Slugifier.isISODate("not-a-date"))
	}

	@Test func `clip inbox enqueues with caller id, lists in order, and removes queued URLs`() throws {
		let dir = FileManager.default.temporaryDirectory
			.appendingPathComponent("lichen-inbox-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: dir) }

		let inbox = ClipInbox(directoryURL: dir)
		let fixedID = ULID.generate()
		let c1 = try inbox.enqueue(id: fixedID, url: "https://example.com/a", title: "Article A")
		let c2 = try inbox.enqueue(url: "https://example.com/b")
		#expect(c1.id == fixedID)

		let pending = try inbox.listPending()
		#expect(pending.count == 2)
		#expect(pending.map(\.url).contains("https://example.com/a"))
		#expect(pending.map(\.url).contains("https://example.com/b"))

		try inbox.remove(id: c1.id)
		let remaining = try inbox.listPending()
		#expect(remaining == [c2])
	}

	@Test func `fast ISO-8601 parser matches Foundation across UTC, fractional, leap-day, offset, and invalid timestamps`() throws {
		let samples = [
			"1970-01-01T00:00:00Z",
			"2024-02-29T23:59:59.5Z",
			"2026-12-04T18:30:45.123Z",
			"2026-12-04T18:30:45Z",
			"2026-12-04T10:30:45-08:00",
		]
		let withFrac = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
		let withoutFrac = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

		for sample in samples {
			let expected = (try? withFrac.parse(sample)) ?? (try? withoutFrac.parse(sample))
			let actual = try #require(LichenDate.parseISO8601(sample), "Failed parsing \(sample)")
			let expectedDate = try #require(expected)
			#expect(abs(actual.timeIntervalSince1970 - expectedDate.timeIntervalSince1970) < 0.001)
		}

		// Invalid calendar dates and malformed strings must return nil
		#expect(LichenDate.parseISO8601("2025-02-29T00:00:00Z") == nil)
		#expect(LichenDate.parseISO8601("2026-13-01T00:00:00Z") == nil)
		#expect(LichenDate.parseISO8601("not-a-date") == nil)
	}
}

struct TextDiffAndSearchTests {
	@Test func `history diff flips polarity for conflict snapshots and produces word-level diffs`() {
		let normalRev = NoteRevision(id: "r1", noteID: "n1", title: "t", body: "the quick brown fox", source: .app, rev: 1, createdAt: "2026-12-03T00:00:00Z")
		let normalDiff = TextDiff.historyDiff(currentBody: "the slow brown fox\nextra line", revision: normalRev)
		#expect(normalDiff.contains { $0.kind == .add && $0.text == "extra line" })

		let wordDiff = TextDiff.historyWordDiff(currentBody: "the slow brown fox", revision: normalRev)
		#expect(wordDiff.count == 1)
		#expect(wordDiff[0].spans.contains { $0.kind == .del && $0.text == "quick" })
		#expect(wordDiff[0].spans.contains { $0.kind == .add && $0.text == "slow" })
		#expect(TextDiff.revisionSizeLabel(currentBody: "the slow brown fox", revision: normalRev) == "+1 −1 words")

		let conflictRev = NoteRevision(id: "r2", noteID: "n1", title: "t", body: "a\nfrom-conflict", source: .conflict, rev: 1, createdAt: "2026-12-03T00:00:00Z")
		let conflictDiff = TextDiff.historyDiff(currentBody: "a", revision: conflictRev)
		#expect(conflictDiff.contains { $0.kind == .add && $0.text == "from-conflict" })
	}

	@Test func `unified date format covers relative days, same-year month/day, prior-year ISO, and journal day labels`() throws {
		let utc = TimeZone(secondsFromGMT: 0)!
		let now = try #require(LichenDate.parseISO8601("2026-12-04T12:00:00.000Z"))
		#expect(LichenDate.compactRelativeLabel(from: "2026-12-01T12:00:00.000Z", now: now, timeZone: utc) == "3d")
		#expect(LichenDate.compactRelativeLabel(from: "2026-11-20T12:00:00.000Z", now: now, timeZone: utc) == "nov 20")
		#expect(LichenDate.compactRelativeLabel(from: "2025-11-20T12:00:00.000Z", now: now, timeZone: utc) == "2025-11-20")
		#expect(LichenDate.journalDayLabel(forYMD: "2026-12-04", locale: Locale(identifier: "en_US_POSIX")) == "fri dec  4")
		#expect(LichenDate.journalDayLabel(forYMD: "2026-11-20", locale: Locale(identifier: "en_US_POSIX")) == "fri nov 20")
	}

	@Test func `note links find web links and bare domains, skip file names, and shorten long URLs`() throws {
		let text = """
		see mouthwash.studio, SPEC.md, install.sh, v1.2.3, me@foo.com
		(https://en.wikipedia.org/wiki/Foo_(bar)). https://www.crowdsupply.com/modos-tech/modos-paper-monitor/updates/glider
		https://foo.com/bar?fromid=1 www.google.com lichen://todo https://github.com/eikopf/femto
		"""
		let ns = text as NSString
		let links = NoteLinks.find(in: text)
		#expect(links.map { ns.substring(with: $0.range) } == [
			"mouthwash.studio",
			"https://en.wikipedia.org/wiki/Foo_(bar)",
			"https://www.crowdsupply.com/modos-tech/modos-paper-monitor/updates/glider",
			"https://foo.com/bar?fromid=1",
			"www.google.com",
			"https://github.com/eikopf/femto",
		])
		#expect(links.map { $0.shortRange.map(ns.substring(with:)) } == [
			nil,
			"en.wikipedia.org/wiki/Foo_(bar)",
			"crowdsupply.com/modos-tech/modos-paper-monitor",
			"foo.com/bar",
			"google.com",
			"github.com/eikopf/femto",
		])
		#expect(links.map(\.url.absoluteString).first == "https://mouthwash.studio")
		#expect(links[4].url.absoluteString == "https://www.google.com")
	}

	@Test func `search ranks exact, prefix, word, substring, then initials, and ignores scattered letters`() {
		let cases: [(query: String, text: String, rank: SearchRank?)] = [
			("Clip", "clip", .exact),
			("clip", "clip url", .prefix),
			("fell", "grants & fellowships", .wordPrefix),
			("gr fel", "grants & fellowships", .wordPrefix),
			("lip", "clip url", .substring),
			("&", "grants & fellowships", .substring),
			("cu", "clip url", .initials),
			("font", "ideas for non-assistant post-trains", nil),
			("xyz", "notes", nil),
		]
		for c in cases {
			#expect(SearchRank.title(query: c.query, text: c.text) == c.rank, "\(c.query) in \(c.text)")
		}
	}
}

struct DatabaseAndSyncEngineTests {
	@Test func `GRDB FTS5, lightweight summaries, per-entity gating, wire JSON outbox, and delete after in-flight create`() async throws {
		let db = try LichenDatabase.inMemory()
		let syncedNote = Note(
			id: "01N1",
			slug: "spine",
			space: .note,
			title: "Typographic Spine",
			body: "Kozo monospace on reflective e-ink.",
			rev: 3
		)
		try await db.applyAuthoritativeNote(syncedNote, force: true)

		let summaries = try db.fetchNoteSummaries().filter { $0.space == .note }
		#expect(summaries.count == 1)
		#expect(summaries.first?.id == "01N1")
		#expect(summaries.first?.previewSnippet == "")

		// Two normal local edits before sync coalesce into ONE queued wire mutation preserving baseRev == 3
		try db.saveLocalNote(syncedNote, patch: NotePatch(id: "01N1", body: "Edit 1 reflective e-ink."))
		try db.saveLocalNote(syncedNote, patch: NotePatch(id: "01N1", body: "Edit 2 reflective e-ink."))
		#expect(try await db.pendingMutationCount() == 1)

		let hits = try db.searchNotesFTS(query: "reflective e-ink")
		#expect(hits.count == 1)
		#expect(hits.first?.noteID == "01N1")

		// Claim marks M1 in_flight=1 with baseRev == 3 and ready-to-send NoteMutationWire JSON
		let firstClaim = try await db.claimPendingMutations()
		#expect(firstClaim.count == 1)
		let firstMutation = try #require(firstClaim.first)
		#expect(firstMutation.baseRev == 3)
		let decodedWire = try JSONDecoder().decode(NoteMutationWire.self, from: Data(firstMutation.payloadJSON.utf8))
		#expect(decodedWire.mutationID == firstMutation.mutationID)
		#expect(decodedWire.baseRev == 3)
		#expect(decodedWire.body == "Edit 2 reflective e-ink.")
		#expect(decodedWire.snapshotBefore == nil)

		// Edit while M1 is in-flight queues M2 separately
		try db.saveLocalNote(syncedNote, patch: NotePatch(id: "01N1", title: "Updated Spine"))
		#expect(try await db.pendingMutationCount() == 2)

		// History restore (`snapshotBefore: true`) does NOT coalesce over unsent M2; queues M3 behind it
		try db.saveLocalNote(syncedNote, patch: NotePatch(id: "01N1", body: "Restored", snapshotBefore: true))
		#expect(try await db.pendingMutationCount() == 3)

		// Per-entity gating returns ONLY M1
		let secondClaim = try await db.claimPendingMutations()
		#expect(secondClaim.count == 1)
		#expect(secondClaim.first?.mutationID == firstMutation.mutationID)

		// Deleting a never-acked note whose create IS in flight enqueues a delete
		let newNote = Note(id: "01NEW", slug: "fresh", space: .note, title: "Fresh", body: "hello", rev: 0)
		try db.saveLocalNote(newNote, patch: NotePatch(id: "01NEW", space: .note, title: "Fresh", body: "hello"))
		_ = try await db.claimPendingMutations()
		try db.deleteLocalNote(id: "01NEW")
		#expect(try await db.pendingMutationCount() == 5)
	}

	@Test func `duplicate results rebase follow-ups, 401 preserves queued clips, and v2_distill migrates legacy DB`() async throws {
		// 1. Duplicate result rebases follow-up mutation (including CRLF body normalization)
		let db = try LichenDatabase.inMemory()
		let baseNote = Note(id: "01D1", slug: "dup", space: .note, title: "Dup", body: "v1", rev: 2)
		try await db.applyAuthoritativeNote(baseNote, force: true)
		try db.saveLocalNote(baseNote, patch: NotePatch(id: "01D1", body: "line1\r\nline2"))
		let m1 = try #require((try await db.claimPendingMutations()).first)
		try db.saveLocalNote(baseNote, patch: NotePatch(id: "01D1", body: "line1\nline2\nline3"))

		let remoteAfterM1 = Note(id: "01D1", slug: "dup", space: .note, title: "Dup", body: "line1\nline2", rev: 5)
		try await db.applySyncPage(
			sentMutations: [m1],
			results: [SyncMutationResultDTO(mutationID: m1.mutationID, status: "duplicate", originalStatus: "applied", entity: "note", entityID: "01D1", slug: "dup", rev: 5, error: nil)],
			changes: [SyncChangeDTO(entity: "note", data: remoteAfterM1)],
			nextSinceRev: 5,
			openDirtyNoteID: nil
		)
		let m2 = try #require((try await db.claimPendingMutations()).first)
		#expect(m2.baseRev == 5)
		let m2Wire = try JSONDecoder().decode(NoteMutationWire.self, from: Data(m2.payloadJSON.utf8))
		#expect(m2Wire.baseRev == 5)

		// 2. Retried duplicate of an originally ignored result with missing change resets cursor to reconcile
		try await db.applySyncPage(
			sentMutations: [m2],
			results: [SyncMutationResultDTO(mutationID: m2.mutationID, status: "duplicate", originalStatus: "ignored", entity: "note", entityID: "01D1", slug: "dup", rev: 6, error: nil)],
			changes: [],
			nextSinceRev: 6,
			openDirtyNoteID: nil
		)
		#expect(try await db.headRev() == 0)

		// 2b. Re-creating a locally synced purged journal:YYYY-MM-DD tombstone forces baseRev == nil
		let purgedJournal = Note(
			id: "journal:2026-12-09",
			slug: "2026-12-09",
			space: .journal,
			title: "",
			body: "",
			rev: 9,
			deletedAt: "2026-12-09T01:00:00Z",
			purgedAt: "2026-12-09T02:00:00Z"
		)
		try await db.applyAuthoritativeNote(purgedJournal, force: true)
		let freshJournal = Note(id: "journal:2026-12-09", slug: "2026-12-09", space: .journal, title: "2026-12-09", body: "fresh start")
		try db.saveLocalNote(
			freshJournal,
			patch: NotePatch(id: freshJournal.id, space: .journal, slug: "2026-12-09", title: "2026-12-09", body: "fresh start")
		)
		let jMut = try #require((try await db.claimPendingMutations()).first { $0.entityID == "journal:2026-12-09" })
		#expect(jMut.baseRev == nil)
		let jWire = try JSONDecoder().decode(NoteMutationWire.self, from: Data(jMut.payloadJSON.utf8))
		#expect(jWire.baseRev == nil)
		#expect(try db.fetchNote(id: "journal:2026-12-09")?.body == "fresh start")

		// 2c. read_at encodes set, explicit null clear, and preserves updatedAt when read-only
		let cut = Note(id: "01CUT1", slug: "cut-one", space: .cut, title: "Essay", body: "words", rev: 2, updatedAt: "2026-11-01T00:00:00.000Z")
		try await db.applyAuthoritativeNote(cut, force: true)
		let afterRead = try db.saveLocalNote(cut, patch: NotePatch(id: "01CUT1", readAt: .some("2026-12-04T00:00:00.000Z")))
		#expect(afterRead.isRead)
		#expect(afterRead.updatedAt == "2026-11-01T00:00:00.000Z")
		let afterUnread = try db.saveLocalNote(afterRead, patch: NotePatch(id: "01CUT1", readAt: .some(nil)))
		#expect(!afterUnread.isRead)
		let cutMut = try #require((try await db.claimPendingMutations()).first { $0.entityID == "01CUT1" })
		#expect(cutMut.payloadJSON.contains(#""read_at":null"#))
		#expect(SyncStatus.offline.indicatorText == nil)
		#expect(SyncStatus.unsynced.indicatorText == "(unsynced)")

		// 3. HTTP 401 never deletes queued clips from inbox
		final class UnauthorizedTransport: HTTPTransport, @unchecked Sendable {
			func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
				let res = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
				return (Data(#"{"error":"Unauthorized"}"#.utf8), res)
			}
		}
		let inboxDir = FileManager.default.temporaryDirectory
			.appendingPathComponent("lichen-401-inbox-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: inboxDir) }
		let inbox = ClipInbox(directoryURL: inboxDir)
		_ = try inbox.enqueue(id: "01CLIP401", url: "https://example.org/keep-me", title: "Keep")

		let api = LichenAPI(
			credentials: LichenCredentials(baseURL: URL(string: "https://lichen.test")!, token: "expired"),
			transport: UnauthorizedTransport()
		)
		let engine = SyncEngine(
			database: db,
			inbox: inbox,
			api: api,
			extractArticle: { url in ExtractedArticle(url: url.absoluteString, title: "Keep", author: nil, publishedAt: nil, bodyMarkdown: "body") }
		)
		let outcome = await engine.syncNow()
		#expect(outcome.status == .unauthorized)
		#expect(outcome.status.indicatorText == "(unauthorized)")
		#expect(try inbox.listPending().map(\.id) == ["01CLIP401"])

		// 4. v2_distill migrates legacy v1 DB (drops events/rss tables, wipes revision cache, upgrades bare NotePatch outbox),
		//    and v4_drop_font drops the per-note body face without touching the note
		let dbPath = FileManager.default.temporaryDirectory
			.appendingPathComponent("lichen-v2-mig-\(UUID().uuidString).sqlite").path
		defer { try? FileManager.default.removeItem(atPath: dbPath) }
		do {
			let rawPool = try DatabasePool(path: dbPath)
			try await rawPool.write { rawDB in
				try rawDB.execute(sql: """
					CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
					INSERT INTO grdb_migrations (identifier) VALUES ('v1_initial_schema');
					CREATE TABLE sync_meta (id INTEGER PRIMARY KEY CHECK (id = 1), head_rev INTEGER NOT NULL DEFAULT 0);
					INSERT INTO sync_meta (id, head_rev) VALUES (1, 10);
					CREATE TABLE notes (
						id TEXT PRIMARY KEY, slug TEXT NOT NULL, space TEXT NOT NULL, title TEXT NOT NULL,
						font TEXT NOT NULL DEFAULT 'kozo' CHECK (font IN ('kozo', 'bolex')), body TEXT NOT NULL DEFAULT '',
						source_url TEXT, author TEXT, published_at TEXT, conflict_rev_id TEXT,
						rev INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
						deleted_at TEXT, purged_at TEXT
					);
					INSERT INTO notes (id, slug, space, title, font, body, rev, created_at, updated_at)
					VALUES ('n9', 'serif', 'note', 'Serif', 'bolex', 'old face', 1, '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z');
					CREATE VIRTUAL TABLE notes_fts USING fts5(note_id UNINDEXED, title, body, tokenize = 'unicode61');
					CREATE TABLE events (id TEXT PRIMARY KEY, title TEXT NOT NULL);
					CREATE TABLE rss_feeds_cache (url TEXT PRIMARY KEY);
					CREATE TABLE rss_items_cache (id TEXT PRIMARY KEY);
					CREATE TABLE note_revisions_cache (
						id TEXT PRIMARY KEY, note_id TEXT NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL,
						source TEXT NOT NULL, base_rev INTEGER, rev INTEGER NOT NULL, created_at TEXT NOT NULL
					);
					INSERT INTO note_revisions_cache VALUES ('r1', 'n1', 'T', 'B', 'app', 1, 2, '2026-01-01T00:00:00Z');
					CREATE TABLE pending_mutations (
						mutation_id TEXT PRIMARY KEY, entity_type TEXT NOT NULL, entity_id TEXT NOT NULL,
						op TEXT NOT NULL, payload_json TEXT NOT NULL, base_rev INTEGER,
						in_flight INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL
					);
					INSERT INTO pending_mutations VALUES ('m-cal', 'event', 'e1', 'event.upsert', '{}', NULL, 0, '2026-01-01T00:00:00Z');
					INSERT INTO pending_mutations VALUES ('m-note', 'note', 'n1', 'note.upsert', '{"id":"n1","body":"legacy"}', 4, 0, '2026-01-01T00:00:00Z');
					INSERT INTO pending_mutations VALUES ('m-del', 'note', 'n2', 'note.delete', '{"id":"n2"}', 5, 0, '2026-01-01T00:00:00Z');
				""")
			}
		}
		let migratedPool = try DatabasePool(path: dbPath)
		let migrated = try LichenDatabase(writer: migratedPool)
		#expect(try migrated.fetchCachedRevisions(for: "n1").isEmpty)
		#expect(try await migratedPool.read { try $0.columns(in: "notes").map(\.name) }.contains("font") == false)
		#expect(try migrated.fetchNote(id: "n9")?.body == "old face")
		let claimed = try await migrated.claimPendingMutations()
		#expect(claimed.count == 2)
		let upsertedWire = try JSONDecoder().decode(
			NoteMutationWire.self,
			from: Data(try #require(claimed.first { $0.mutationID == "m-note" }).payloadJSON.utf8)
		)
		#expect(upsertedWire.op == "note.upsert")
		#expect(upsertedWire.baseRev == 4)
		#expect(upsertedWire.body == "legacy")
		let deletedWire = try JSONDecoder().decode(
			NoteMutationWire.self,
			from: Data(try #require(claimed.first { $0.mutationID == "m-del" }).payloadJSON.utf8)
		)
		#expect(deletedWire.op == "note.delete")
		#expect(deletedWire.baseRev == 5)
	}

	@Test func `SyncEngine preserves mutation_id across offline retry and protects open dirty buffer`() async throws {
		final class MockTransport: HTTPTransport, @unchecked Sendable {
			private let lock = NSLock()
			private var _shouldFail = false
			private var _sentMutationIDs: [[String]] = []
			private var _successfulSyncs = 0
			private var _cutCalls: [(id: String, url: String, body: String)] = []

			var shouldFail: Bool {
				get { lock.withLock { _shouldFail } }
				set { lock.withLock { _shouldFail = newValue } }
			}
			var sentMutationIDs: [[String]] { lock.withLock { _sentMutationIDs } }
			var cutCalls: [(id: String, url: String, body: String)] { lock.withLock { _cutCalls } }

			func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
				let url = request.url!
				if url.path == "/cut" {
					if shouldFail { throw URLError(.notConnectedToInternet) }
					let json = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
					let clippedURL = json?["url"] as? String ?? ""
					let mid = json?["mutation_id"] as? String ?? ""
					guard let bodyMd = json?["body_md"] as? String, !bodyMd.isEmpty, json?["title"] is String else {
						return (Data(#"{"error":"Missing body_md"}"#.utf8), HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)!)
					}
					lock.withLock { _cutCalls.append((mid, clippedURL, bodyMd)) }
					if clippedURL.contains("bad-400") {
						return (Data(#"{"error":"Invalid URL"}"#.utf8), HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)!)
					}
					let payload = """
					{"note":{"id":"01CUT1","slug":"clipped","space":"cut","title":"Clipped","body":"markdown","source_url":"\(clippedURL)","author":null,"published_at":null,"rev":1,"created_at":"2026-12-03T00:00:00Z","updated_at":"2026-12-03T00:00:00Z","deleted_at":null,"purged_at":null}}
					"""
					return (Data(payload.utf8), HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)!)
				}

				if url.path == "/sync" {
					let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any] ?? [:]
					let mutations = body["mutations"] as? [[String: Any]] ?? []
					let ids = mutations.compactMap { $0["mutation_id"] as? String }
					// Recorded before failing, so the offline attempt can be compared with its retry.
					lock.withLock { _sentMutationIDs.append(ids) }
					if shouldFail { throw URLError(.notConnectedToInternet) }
					let callNum: Int = lock.withLock {
						_successfulSyncs += 1
						return _successfulSyncs
					}
					let results = mutations.map { m -> [String: Any] in
						[
							"mutation_id": m["mutation_id"] as? String ?? "",
							"status": "applied",
							"entity": "note",
							"entity_id": m["id"] as? String ?? "",
							"rev": 5,
						]
					}
					let changes: [[String: Any]] = callNum == 1 ? [
						[
							"entity": "note",
							"rev": 4,
							"data": [
								"id": "01DIRTY",
								"slug": "dirty",
								"space": "note",
								"title": "Remote Title",
								"body": "remote edit from mac",
								"source_url": NSNull(),
								"author": NSNull(),
								"published_at": NSNull(),
								"rev": 4,
								"created_at": "2026-12-03T00:00:00Z",
								"updated_at": "2026-12-03T00:00:00Z",
								"deleted_at": NSNull(),
								"purged_at": NSNull(),
							],
						],
						[
							"entity": "note",
							"rev": 5,
							"data": [
								"id": "01OUTBOX",
								"slug": "outbox",
								"space": "note",
								"title": "Outbox Note",
								"body": "local edit",
								"source_url": NSNull(),
								"author": NSNull(),
								"published_at": NSNull(),
								"rev": 5,
								"created_at": "2026-12-03T00:00:00Z",
								"updated_at": "2026-12-03T00:00:00Z",
								"deleted_at": NSNull(),
								"purged_at": NSNull(),
							],
						],
					] : []
					let responseObj: [String: Any] = [
						"v": 1,
						"head_rev": 5,
						"next_since_rev": 5,
						"has_more": false,
						"results": results,
						"changes": changes,
					]
					return (try JSONSerialization.data(withJSONObject: responseObj), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
				}
				fatalError("Unexpected path \(url.path)")
			}
		}

		let db = try LichenDatabase.inMemory()
		let inboxDir = FileManager.default.temporaryDirectory
			.appendingPathComponent("lichen-sync-inbox-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: inboxDir) }
		let inbox = ClipInbox(directoryURL: inboxDir)
		try inbox.enqueue(id: "01BADCLIP", url: "https://example.org/bad-400")
		try inbox.enqueue(id: "01GOODCLIP", url: "https://example.org/good")
		try inbox.enqueue(id: "01EMPTYCLIP", url: "https://example.org/empty-page")

		let dirtyNote = Note(id: "01DIRTY", slug: "dirty", space: .note, title: "Local Title", body: "unsaved local buffer", rev: 1)
		try await db.applyAuthoritativeNote(dirtyNote, force: true)

		let outboxNote = Note(id: "01OUTBOX", slug: "outbox", space: .note, title: "Outbox Note", body: "local edit", rev: 1)
		try await db.applyAuthoritativeNote(outboxNote, force: true)
		try db.saveLocalNote(outboxNote, patch: NotePatch(id: "01OUTBOX", body: "local edit"))

		let transport = MockTransport()
		let api = LichenAPI(
			credentials: LichenCredentials(baseURL: URL(string: "https://lichen.test")!, token: "tok"),
			transport: transport
		)
		let extractedURLs = Mutex<[String]>([])
		let engine = SyncEngine(database: db, inbox: inbox, api: api) { url in
			extractedURLs.withLock { $0.append(url.absoluteString) }
			if url.path.contains("empty-page") { throw ArticleExtractionError.noContent }
			return ExtractedArticle(url: url.absoluteString, title: "Clipped", bodyMarkdown: "markdown from device")
		}
		await engine.setOpenDirtyNote(id: "01DIRTY")

		transport.shouldFail = true
		let offlineOutcome = await engine.syncNow()
		#expect(offlineOutcome.status == .offline)

		try db.saveLocalNote(outboxNote, patch: NotePatch(id: "01OUTBOX", body: "local edit 2"))
		#expect(try await db.pendingMutationCount() == 2)

		transport.shouldFail = false
		let onlineOutcome = await engine.syncNow()
		#expect(onlineOutcome.status == .nominal)
		#expect(try inbox.listPending().isEmpty)
		let cuts = transport.cutCalls
		#expect(cuts.map(\.id) == ["01BADCLIP", "01EMPTYCLIP", "01GOODCLIP"])
		#expect(cuts[1].url == "https://example.org/empty-page")
		#expect(cuts[1].body == "[https://example.org/empty-page](https://example.org/empty-page)")
		#expect(cuts[2].body == "markdown from device")
		#expect(extractedURLs.withLock { $0 }.contains("https://example.org/empty-page"))
		// The retry resends the offline attempt's mutation_id; the later edit is its own mutation.
		let sent = transport.sentMutationIDs
		#expect(sent.count == 3)
		#expect(sent[0].count == 1 && sent[1] == sent[0])
		#expect(sent[2].count == 1 && sent[2] != sent[1])

		// Dirty note kept its local body AND old rev == 1 (never overwritten while dirty!)
		let storedDirty = try #require(try db.fetchNote(id: "01DIRTY"))
		#expect(storedDirty.body == "unsaved local buffer")
		#expect(storedDirty.rev == 1)
	}

	@Test func `sync resumes each page from next_since_rev until has_more is false`() async throws {
		final class PagingTransport: HTTPTransport, @unchecked Sendable {
			let sinceRevs = Mutex<[Int]>([])

			func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
				let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any] ?? [:]
				let sinceRev = body["since_rev"] as? Int ?? -1
				sinceRevs.withLock { $0.append(sinceRev) }
				// head_rev differs from next_since_rev, so resuming from the wrong one asks for a page that doesn't exist.
				let page: (id: String, next: Int, hasMore: Bool)
				switch sinceRev {
				case 0: page = ("01PAGEONE", 3, true)
				case 3: page = ("01PAGETWO", 9, false)
				default: throw URLError(.badServerResponse)
				}
				let note: [String: Any] = [
					"id": page.id, "slug": page.id.lowercased(), "space": "note", "title": page.id, "body": "",
					"source_url": NSNull(), "author": NSNull(), "published_at": NSNull(), "read_at": NSNull(), "rev": page.next,
					"created_at": "2026-12-05T00:00:00Z", "updated_at": "2026-12-05T00:00:00Z", "deleted_at": NSNull(), "purged_at": NSNull(),
				]
				let response: [String: Any] = [
					"v": 1, "head_rev": 9, "next_since_rev": page.next, "has_more": page.hasMore,
					"results": [], "changes": [["entity": "note", "rev": page.next, "data": note]],
				]
				return (try JSONSerialization.data(withJSONObject: response), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
			}
		}

		let db = try LichenDatabase.inMemory()
		let transport = PagingTransport()
		let api = LichenAPI(credentials: LichenCredentials(baseURL: URL(string: "https://lichen.test")!, token: "tok"), transport: transport)
		let outcome = await SyncEngine(database: db, inbox: nil, api: api).syncNow()

		#expect(outcome.status == .nominal)
		#expect(transport.sinceRevs.withLock { $0 } == [0, 3])
		#expect(try db.fetchNote(id: "01PAGEONE") != nil)
		#expect(try db.fetchNote(id: "01PAGETWO") != nil)
		#expect(try await db.headRev() == 9)
	}

	@Test func `offline delete moves never-synced note to Trash and restores cleanly`() async throws {
		let db = try LichenDatabase.inMemory()
		let draft = Note(id: "01LOCAL_ONLY", slug: "offline-draft", space: .note, title: "Offline Draft", body: "keep me", rev: 0)
		try db.saveLocalNote(draft, patch: NotePatch(id: "01LOCAL_ONLY", space: .note, slug: "offline-draft", title: "Offline Draft", body: "keep me"))

		try db.deleteLocalNote(id: "01LOCAL_ONLY")
		#expect(try db.fetchNoteSummaries().isEmpty)
		#expect(try db.fetchTrashedNoteSummaries().map(\.id) == ["01LOCAL_ONLY"])
		#expect(try await db.pendingMutationCount() == 0)

		let restored = try #require(try db.restoreLocalNote(id: "01LOCAL_ONLY"))
		#expect(!restored.isDeleted)
		#expect(try db.fetchNoteSummaries().map(\.id) == ["01LOCAL_ONLY"])
		#expect(try await db.pendingMutationCount() == 1)
	}

	@Test func `trashing a synced note sends its unsent edits first, so Trash keeps the latest text`() async throws {
		let db = try LichenDatabase.inMemory()
		var note = Note(id: "01T", slug: "draft", space: .note, title: "Draft", body: "old", rev: 3)
		try await db.applyAuthoritativeNote(note, force: true)
		note.body = "latest"
		try db.saveLocalNote(note, patch: NotePatch(id: note.id, body: note.body))
		try db.deleteLocalNote(id: note.id)

		let edit = try #require(try await db.claimPendingMutations().first)
		#expect(edit.op == "note.upsert")
		#expect(try edit.wire().patch.body == "latest")

		let result = try JSONDecoder().decode(
			SyncMutationResultDTO.self,
			from: Data(#"{"mutation_id":"\#(edit.mutationID)","status":"applied","entity":"note","entity_id":"01T","rev":4}"#.utf8)
		)
		note.rev = 4
		try await db.applySyncPage(
			sentMutations: [edit], results: [result], changes: [SyncChangeDTO(data: note)], nextSinceRev: 4, openDirtyNoteID: nil
		)
		let delete = try #require(try await db.claimPendingMutations().first)
		#expect(delete.op == "note.delete")
		#expect(try delete.wire().baseRev == 4)
		#expect(try db.fetchNote(id: note.id)?.body == "latest")
	}

	@Test func `a journal day typed before its first sync never claims the other device's revision`() async throws {
		let db = try LichenDatabase.inMemory()
		let phone = Note(id: "journal:2026-12-16", slug: "2026-12-16", space: .journal, body: "from the phone", rev: 4)
		try await db.applySyncPage(
			sentMutations: [], results: [], changes: [SyncChangeDTO(data: phone)], nextSinceRev: 4, openDirtyNoteID: phone.id
		)

		let mac = Note(id: phone.id, slug: phone.slug, space: .journal, body: "from the mac")
		try db.saveLocalNote(mac, patch: NotePatch(id: mac.id, space: .journal, slug: mac.slug, title: "", body: mac.body))

		let sent = try #require(try await db.claimPendingMutations().first)
		#expect(try sent.wire().baseRev == nil)
	}

	@Test func `search follows a note through edits, read state, trash, restore, and a server echo`() async throws {
		let db = try LichenDatabase.inMemory()
		func found(_ query: String) throws -> [String] { try db.searchNotesFTS(query: query).map(\.noteID) }
		var note = Note(id: "01FTS", slug: "fts", space: .cut, title: "Heron", body: "wading in reeds", rev: 2)
		try await db.applyAuthoritativeNote(note, force: true)
		#expect(try found("reeds") == ["01FTS"])

		// Writes that leave the text alone keep the note findable.
		note = try db.saveLocalNote(note, patch: NotePatch(id: "01FTS", readAt: .some("2026-12-05T12:00:00.000Z")))
		note.rev = 3
		try await db.applyAuthoritativeNote(note, force: true)
		#expect(try found("reeds") == ["01FTS"] && found("heron") == ["01FTS"])

		// An edit swaps the indexed words, title included.
		try db.saveLocalNote(note, patch: NotePatch(id: "01FTS", title: "Egret", body: "standing in shallows"))
		#expect(try found("reeds").isEmpty && found("heron").isEmpty)
		#expect(try found("shallows") == ["01FTS"] && found("egret") == ["01FTS"])

		try db.deleteLocalNote(id: "01FTS")
		#expect(try found("shallows").isEmpty)
		_ = try db.restoreLocalNote(id: "01FTS")
		#expect(try found("shallows") == ["01FTS"])
	}

	@Test func `claiming takes each note's oldest mutation, oldest note first, up to the limit`() async throws {
		let db = try LichenDatabase.inMemory()
		for id in ["A", "B", "C"] {
			try db.saveLocalNote(Note(id: id, slug: id.lowercased(), title: id), patch: NotePatch(id: id, space: .note, slug: id.lowercased(), title: id, body: "one"))
		}
		let first = try await db.claimPendingMutations(limit: 2)
		#expect(first.map(\.entityID) == ["A", "B"] && first.allSatisfy(\.inFlight))

		// A's claimed row can't absorb the next edit, so a second row queues behind it and stays unclaimed.
		try db.saveLocalNote(Note(id: "A", slug: "a"), patch: NotePatch(id: "A", body: "two"))
		let second = try await db.claimPendingMutations(limit: 10)
		#expect(second.map(\.mutationID) == first.map(\.mutationID) + [try #require(second.last).mutationID])
		#expect(second.map(\.entityID) == ["A", "B", "C"])
		#expect(try await db.pendingMutationCount() == 4)
	}

	@Test func `trashing and restoring keep a note's last edit time, and Trash lists newest deletion first`() async throws {
		let db = try LichenDatabase.inMemory()
		let older = Note(id: "01OLD", slug: "old", title: "Old", rev: 1, updatedAt: "2026-11-01T00:00:00.000Z")
		let newer = Note(id: "01NEW", slug: "new", title: "New", rev: 2, updatedAt: "2026-12-01T00:00:00.000Z")
		try await db.applyAuthoritativeNote(older, force: true)
		try await db.applyAuthoritativeNote(newer, force: true)

		try db.deleteLocalNote(id: "01NEW")
		try await Task.sleep(for: .milliseconds(5))
		try db.deleteLocalNote(id: "01OLD")
		#expect(try db.fetchNote(id: "01NEW")?.updatedAt == newer.updatedAt)
		#expect(try db.fetchTrashedNoteSummaries().map(\.id) == ["01OLD", "01NEW"])

		let restored = try #require(try db.restoreLocalNote(id: "01NEW"))
		#expect(restored.updatedAt == newer.updatedAt)
	}
}

@MainActor
struct ArticleExtractionTests {
	private static let articleHTML = """
	<!doctype html>
	<html>
		<head>
			<title>Quiet Computing</title>
			<meta name="author" content="Jane Doe" />
			<meta property="article:published_time" content="2026-11-20T12:00:00Z" />
		</head>
		<body>
			<nav><a href="/">Home</a><a href="/about">About</a></nav>
			<article>
				<h1>Quiet Computing</h1>
				<p>Software should stay silent until it has something real to say. Every extra border, badge, and spinner steals attention from the words on the page.</p>
				<blockquote>Simplicity is about subtracting the obvious.</blockquote>
				<p>When a tool respects a calm typographic spine, reading and writing feel effortless across screens.</p>
			</article>
			<footer>Copyright Example Org</footer>
		</body>
	</html>
	"""

	@Test(.timeLimit(.minutes(1)))
	func `bundled defuddle extracts clean Markdown and metadata inside an offscreen web view`() async throws {
		let article = try await WebArticleExtractor.extract(
			html: Self.articleHTML,
			baseURL: URL(string: "https://example.org/quiet-computing")!
		)
		#expect(article.title == "Quiet Computing")
		#expect(article.author == "Jane Doe")
		#expect(article.publishedAt?.hasPrefix("2026-11-20") == true)
		#expect(article.url == "https://example.org/quiet-computing")
		#expect(article.bodyMarkdown.contains("Software should stay silent"))
		#expect(article.bodyMarkdown.contains("> Simplicity is about subtracting the obvious."))
		#expect(!article.bodyMarkdown.contains("<p>"))
		#expect(!article.bodyMarkdown.contains("Copyright Example Org"))
	}

	@Test func `a Google Doc is read through its plain-HTML view, whichever way it was shared`() throws {
		let doc = "1DocIdUsedOnlyInTests000000000000000000000"
		let textURL = "https://docs.google.com/document/d/\(doc)/mobilebasic"
		for shared in [
			"https://docs.google.com/document/d/\(doc)/edit?tab=t.0#heading=h.abc123",
			"https://docs.google.com/document/d/\(doc)",
			"https://docs.google.com/document/u/1/d/\(doc)/view?usp=sharing",
			"https://docs.google.com/a/example.org/document/d/\(doc)/edit",
		] {
			#expect(WebArticleExtractor.googleDocTextURL(try #require(URL(string: shared)))?.absoluteString == textURL)
		}
		for other in [
			"https://docs.google.com/document/d/e/2PACX-1vQabc/pub",
			"https://docs.google.com/spreadsheets/d/\(doc)/edit",
			"https://example.org/document/d/\(doc)/edit",
		] {
			#expect(WebArticleExtractor.googleDocTextURL(try #require(URL(string: other))) == nil)
		}
		#expect(ArticleExtractionError.docNotShared.isPermanent)
	}

	@Test(.timeLimit(.minutes(1)))
	func `links routed through Google's redirect point straight at their targets`() async throws {
		let html = """
		<html><head><title>Weekend Away</title></head><body><article><h1>Weekend Away</h1>
		<p><a href="https://www.google.com/url?q=https://photos.app.goo.gl/abc&amp;sa=D&amp;source=editors">Ten best pictures</a></p>
		<p>Three nights in a canal town on the way south, with a long walk every morning before breakfast and a slow lunch after.</p>
		</article></body></html>
		"""
		let article = try await WebArticleExtractor.extract(
			html: html, baseURL: URL(string: "https://docs.google.com/document/d/x/mobilebasic")!
		)
		#expect(article.bodyMarkdown.contains("[Ten best pictures](https://photos.app.goo.gl/abc)"))
	}

	@Test(.timeLimit(.minutes(1)))
	func `a page with no article and a non-web address fail permanently`() async throws {
		await #expect(throws: ArticleExtractionError.noContent) {
			_ = try await WebArticleExtractor.extract(
				html: "<html><head><title></title></head><body></body></html>",
				baseURL: URL(string: "https://example.org/empty")!
			)
		}
		await #expect(throws: ArticleExtractionError.invalidURL) {
			_ = try await WebArticleExtractor.extract(from: URL(string: "file:///etc/hosts")!)
		}
		#expect(ArticleExtractionError.noContent.isPermanent)
		#expect(!ArticleExtractionError.timedOut.isPermanent)
	}

	@Test(.enabled(if: ProcessInfo.processInfo.environment["LICHEN_LIVE_TESTS"] != nil), .timeLimit(.minutes(1)))
	func `live page loads, extracts, and an unreachable host fails as a transient load error`() async throws {
		let article = try await WebArticleExtractor.extract(
			from: URL(string: "https://blog.cloudflare.com/sqlite-in-durable-objects/")!
		)
		#expect(article.title.contains("SQLite"))
		#expect(article.bodyMarkdown.count > 5_000)
		#expect(article.url.hasPrefix("https://blog.cloudflare.com/"))

		do {
			_ = try await WebArticleExtractor.extract(from: URL(string: "https://nonexistent.lichen.invalid/")!)
			Issue.record("expected a load failure")
		} catch let error as ArticleExtractionError {
			#expect(!error.isPermanent)
		}
	}

	@Test func `cut request carries extracted Markdown and lets a shared title override the page title`() throws {
		let article = ExtractedArticle(
			url: "https://example.org/a", title: "Page Title", author: "Ada",
			publishedAt: "2026-11-20T12:00:00Z", bodyMarkdown: "# Body"
		)
		let plain = try JSONSerialization.jsonObject(
			with: JSONEncoder().encode(CutRequestBody(article: article, mutationID: "01M"))
		) as? [String: Any]
		#expect(plain?["title"] as? String == "Page Title")
		#expect(plain?["body_md"] as? String == "# Body")
		#expect(plain?["author"] as? String == "Ada")
		#expect(plain?["mutation_id"] as? String == "01M")
		#expect(plain?["source"] as? String == "app")
		#expect(CutRequestBody(article: article, title: "  Shared  ", mutationID: "01M").title == "Shared")
		#expect(CutRequestBody(article: article, title: "   ", mutationID: "01M").title == "Page Title")
	}

	@Test(.timeLimit(.minutes(1)))
	func `a page whose scripts never yield is abandoned at the deadline instead of hanging`() async throws {
		let html = """
		<html><head><title>Stuck</title></head><body><article><p>Some text.</p></article>
		<script>window.addEventListener("load", () => { setTimeout(() => { for (;;) {} }, 0); });</script>
		</body></html>
		"""
		let clock = ContinuousClock()
		let started = clock.now
		await #expect(throws: ArticleExtractionError.timedOut) {
			_ = try await WebArticleExtractor.extract(
				html: html, baseURL: URL(string: "https://example.org/stuck")!, timeout: .seconds(2)
			)
		}
		#expect(clock.now - started < .seconds(8))
	}

	@Test(.timeLimit(.minutes(1)))
	func `cancelling an extraction ends it promptly`() async throws {
		let html = """
		<html><body><script>window.addEventListener("load", () => { setTimeout(() => { for (;;) {} }, 0); });</script></body></html>
		"""
		let task = Task { @MainActor in
			try await WebArticleExtractor.extract(html: html, baseURL: URL(string: "https://example.org/stuck")!)
		}
		try await Task.sleep(for: .milliseconds(600))
		let clock = ContinuousClock()
		let cancelledAt = clock.now
		task.cancel()
		await #expect(throws: CancellationError.self) { _ = try await task.value }
		#expect(clock.now - cancelledAt < .seconds(3))
	}

	@Test(.timeLimit(.minutes(1)))
	func `an article inserted by script after load is still extracted`() async throws {
		let html = """
		<html><head><title>Late Render</title></head><body><div id="app"></div>
		<script>
		setTimeout(() => {
			document.getElementById("app").innerHTML = "<article><h1>Late Render</h1><p>This article only exists once the page's own script has run, well after the load event has fired for the document.</p><p>A second paragraph gives the extractor enough prose to keep.</p></article>";
		}, 700);
		</script></body></html>
		"""
		let article = try await WebArticleExtractor.extract(
			html: html, baseURL: URL(string: "https://example.org/late")!
		)
		#expect(article.bodyMarkdown.contains("only exists once the page's own script has run"))
	}

	@Test func `a queued clip that keeps failing is retried a few times, then saved as a link, never dropped`() async throws {
		let dir = FileManager.default.temporaryDirectory
			.appendingPathComponent("lichen-retry-inbox-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		let inbox = ClipInbox(directoryURL: dir)
		try inbox.enqueue(id: "01FLAKY", url: "https://www.example.org/flaky", title: "  ")
		let alwaysTimesOut: ArticleExtractor = { _ in throw ArticleExtractionError.timedOut }

		for attempt in 1..<SyncEngine.maxQueuedExtractionAttempts {
			let clip = try #require(try inbox.listPending().first)
			#expect(await SyncEngine.articleForQueuedClip(clip, inbox: inbox, extract: alwaysTimesOut) == nil)
			#expect(try inbox.listPending().first?.failedExtractions == attempt)
		}
		let clip = try #require(try inbox.listPending().first)
		let fallback = await SyncEngine.articleForQueuedClip(clip, inbox: inbox, extract: alwaysTimesOut)
		#expect(fallback == ExtractedArticle(
			url: "https://www.example.org/flaky", title: "example.org",
			bodyMarkdown: "[https://www.example.org/flaky](https://www.example.org/flaky)",
			isLinkOnly: true
		))
		// Flagged on the wire so the Worker keeps any Cut already saved from this URL.
		let linkOnlyJSON = try JSONSerialization.jsonObject(
			with: JSONEncoder().encode(CutRequestBody(article: try #require(fallback), mutationID: "01LINK"))
		) as? [String: Any]
		#expect(linkOnlyJSON?["link_only"] as? Bool == true)

		let dead = QueuedClip(id: "01DEAD", url: "https://example.org/gone", title: "Gone Essay")
		let saved = await SyncEngine.articleForQueuedClip(dead, inbox: inbox) { _ in
			throw ArticleExtractionError.httpStatus(404)
		}
		#expect(saved?.title == "Gone Essay")
		#expect(ArticleExtractionError.httpStatus(404).isPermanent)
		#expect(!ArticleExtractionError.httpStatus(503).isPermanent)
		#expect(ArticleExtractionError.notAWebPage.isPermanent)

		let legacy = try JSONDecoder().decode(
			QueuedClip.self,
			from: Data(#"{"id":"01OLD","url":"https://example.org/old","createdAt":"2026-12-03T00:00:00Z"}"#.utf8)
		)
		#expect(legacy.failedExtractions == 0)
	}

	@Test func `share clip is written to the inbox before extraction starts and cleared only on success or permanent failure`() async throws {
		let dir = FileManager.default.temporaryDirectory
			.appendingPathComponent("lichen-first-inbox-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		let inbox = ClipInbox(directoryURL: dir)
		let client = ClipClient()
		let credentials = LichenCredentials(baseURL: URL(string: "https://lichen.invalid")!, token: "t")

		let queuedDuringExtraction = Mutex<[String]>([])
		let posted = try await client.clipOrQueue(
			url: "https://example.org/slow", credentials: credentials, inbox: inbox,
			extract: { _ in
				queuedDuringExtraction.withLock { $0 = (try? inbox.listPending().map(\.url)) ?? [] }
				throw ArticleExtractionError.timedOut
			}
		)
		#expect(!posted)
		#expect(queuedDuringExtraction.withLock { $0 } == ["https://example.org/slow"])
		#expect(try inbox.listPending().map(\.url) == ["https://example.org/slow"])

		await #expect(throws: ArticleExtractionError.timedOut) {
			_ = try await client.clipOrQueue(
				url: "https://example.org/slow", credentials: credentials, inbox: nil,
				extract: { _ in throw ArticleExtractionError.timedOut }
			)
		}
	}

	@Test func `share clip queues the URL when signed out and refuses a page with no article`() async throws {
		let dir = FileManager.default.temporaryDirectory
			.appendingPathComponent("lichen-share-inbox-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		let inbox = ClipInbox(directoryURL: dir)
		let client = ClipClient()

		let posted = try await client.clipOrQueue(
			url: "https://example.org/later", credentials: nil, inbox: inbox,
			extract: { _ in Issue.record("must not extract while signed out"); throw ArticleExtractionError.timedOut }
		)
		#expect(!posted)
		#expect(try inbox.listPending().map(\.url) == ["https://example.org/later"])

		let credentials = LichenCredentials(baseURL: URL(string: "https://lichen.invalid")!, token: "t")
		await #expect(throws: ArticleExtractionError.noContent) {
			_ = try await client.clipOrQueue(
				url: "https://example.org/empty", credentials: credentials, inbox: inbox,
				extract: { _ in throw ArticleExtractionError.noContent }
			)
		}
		#expect(try inbox.listPending().count == 1)
	}
}
