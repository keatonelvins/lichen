import Foundation
import LichenCore
import LichenShared
import Synchronization
import Testing
@testable import Lichen
#if os(macOS)
import AppKit
import SwiftUI
#else
import SwiftUI
import UIKit
#endif

@MainActor
struct AppModelTests {
	private func makeIsolatedModel(
		api: LichenAPI? = nil,
		extractArticle: @escaping ArticleExtractor = { url in
			ExtractedArticle(url: url.absoluteString, title: "Stub", bodyMarkdown: "body")
		}
	) throws -> AppModel {
		let db = try LichenDatabase.inMemory()
		let keychain = KeychainStore(service: "com.keatonelvins.lichen.tests.\(UUID().uuidString)")
		return AppModel(database: db, keychain: keychain, api: api, extractArticle: extractArticle)
	}

	private func seedNotes(_ notes: [Note], in db: LichenDatabase) async throws {
		for note in notes {
			try await db.applyAuthoritativeNote(note, force: true)
		}
	}

	@Test func `list time labels keep counting while nothing else changes`() throws {
		let model = try makeIsolatedModel()
		model.createNewNote(initialTitle: "Fresh")
		let id = try #require(model.notesList.first?.id)
		#expect(model.noteRelativeTimeLabels[id] == "now")

		model.rebuildRelativeTimeLabels(now: Date().addingTimeInterval(5 * 60 + 5))
		#expect(model.noteRelativeTimeLabels[id] == "5m")
	}

	@Test
	func `space navigation, back/forward history, and per-space cursor memory`() async throws {
		let model = try makeIsolatedModel()
		let db = model.database

		let n1 = Note(id: "N1", slug: "alpha", space: .note, title: "Alpha", body: "one", rev: 1, updatedAt: "2026-12-01T10:00:00.000Z")
		let n2 = Note(id: "N2", slug: "beta", space: .note, title: "Beta", body: "two", rev: 2, updatedAt: "2026-12-02T10:00:00.000Z")
		let c1 = Note(id: "C1", slug: "cut-one", space: .cut, title: "Cut One", body: "body", rev: 3, updatedAt: "2026-12-02T11:00:00.000Z")
		try await seedNotes([n1, n2, c1], in: db)
		model.reloadLocalData()

		#expect(model.resolvedCursorID(for: .note) == "N2")
		model.moveListCursor(delta: 1)
		#expect(model.resolvedCursorID(for: .note) == "N1")
		model.moveListCursor(delta: 5)
		#expect(model.resolvedCursorID(for: .note) == "N1")

		model.navigate(to: .list(.cut))
		#expect(model.activeSpace == .cut)
		#expect(model.resolvedCursorID(for: .cut) == "C1")

		model.navigateBack()
		#expect(model.currentRoute == .list(.note))
		#expect(model.resolvedCursorID(for: .note) == "N1")

		model.navigateForward()
		#expect(model.currentRoute == .list(.cut))
	}

	@Test
	func `today journal creates lazily on first keystroke and reuses existing entry`() throws {
		let model = try makeIsolatedModel()
		#expect(model.journalList.isEmpty)

		model.openOrCreateTodayJournal(focusBody: false)
		#expect(model.journalList.isEmpty)
		let firstID = try #require(model.activeNote?.id)
		#expect(model.activeNote?.space == .journal)
		#expect(model.activeNote?.slug == LichenDate.localDayString())

		model.updateEditorBody("Morning walk.")
		model.flushActiveBufferIfDirty()
		#expect(model.journalList.count == 1)
		#expect(model.journalList.first?.journalPreviewLine == "Morning walk.")

		model.navigate(to: .list(.note))
		model.openOrCreateTodayJournal(focusBody: false)
		#expect(model.journalList.count == 1)
		#expect(model.activeNote?.id == firstID)
	}

	@Test(.timeLimit(.minutes(1)))
	func `opening history never leaves old text in the editor under a newer revision`() async throws {
		/// A server holding rev 5 of the note, newer than this device's rev 4.
		struct NewerNoteTransport: HTTPTransport {
			func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
				let url = request.url!
				let note = #"{"id":"H2","slug":"shared","space":"note","title":"Shared","body":"new from the phone","source_url":null,"author":null,"published_at":null,"rev":5,"created_at":"2026-12-03T00:00:00Z","updated_at":"2026-12-03T00:00:00Z","deleted_at":null,"purged_at":null}"#
				let json = if url.path.hasPrefix("/history/") {
					#"{"note":\#(note),"revisions":[]}"#
				} else {
					#"{"v":1,"head_rev":5,"next_since_rev":5,"has_more":false,"results":[],"changes":[{"entity":"note","data":\#(note)}]}"#
				}
				return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
			}
		}
		let credentials = LichenCredentials(baseURL: URL(string: "https://lichen.test")!, token: "t")
		let model = try makeIsolatedModel(api: LichenAPI(credentials: credentials, transport: NewerNoteTransport()))
		try await seedNotes([Note(id: "H2", slug: "shared", space: .note, title: "Shared", body: "old", rev: 4)], in: model.database)
		model.reloadLocalData()
		model.navigate(to: .note("H2", fromTrash: false))
		#expect(model.editorBody == "old")

		model.openHistory()
		while model.activeNote?.rev != 5 {
			try await Task.sleep(for: .milliseconds(10))
		}
		#expect(model.editorBody == "new from the phone")
	}

	@Test(.timeLimit(.minutes(1)))
	func `the version you picked stays picked when the server's history arrives`() async throws {
		struct HistoryTransport: HTTPTransport {
			func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
				let url = request.url!
				func version(_ n: Int) -> String {
					#"{"id":"R\#(n)","note_id":"H3","title":"t","body":"v\#(n)","source":"app","rev":\#(n),"created_at":"2026-12-0\#(n)T00:00:00.000Z"}"#
				}
				let json = if url.path.hasPrefix("/history/") {
					#"{"note":{"id":"H3","slug":"h3","space":"note","title":"t","body":"v4","source_url":null,"author":null,"published_at":null,"rev":4,"created_at":"2026-12-01T00:00:00Z","updated_at":"2026-12-01T00:00:00Z","deleted_at":null,"purged_at":null},"revisions":[\#([4, 3, 2, 1].map(version).joined(separator: ","))]}"#
				} else {
					#"{"v":1,"head_rev":4,"next_since_rev":4,"has_more":false,"results":[],"changes":[]}"#
				}
				return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
			}
		}
		let credentials = LichenCredentials(baseURL: URL(string: "https://lichen.test")!, token: "t")
		let model = try makeIsolatedModel(api: LichenAPI(credentials: credentials, transport: HistoryTransport()))
		try await seedNotes([Note(id: "H3", slug: "h3", space: .note, title: "t", body: "v4", rev: 4)], in: model.database)
		let cached = [3, 2, 1].map {
			NoteRevision(id: "R\($0)", noteID: "H3", title: "t", body: "v\($0)", source: .app, rev: $0, createdAt: "2026-12-0\($0)T00:00:00.000Z")
		}
		try model.database.cacheRevisions(cached, for: "H3")
		model.reloadLocalData()
		model.navigate(to: .note("H3", fromTrash: false))

		model.openHistory()
		model.selectedRevisionIndex = 2
		while model.historyRevisions.count != 4 {
			try await Task.sleep(for: .milliseconds(10))
		}
		#expect(model.historyRevisions[model.selectedRevisionIndex].id == "R1")
	}

	@Test
	func `history restore queues snapshot_before upsert through outbox`() async throws {
		let model = try makeIsolatedModel()
		let db = model.database

		let current = Note(id: "H1", slug: "essay", space: .note, title: "Essay", body: "newer text", rev: 4)
		try await seedNotes([current], in: db)
		let olderRev = NoteRevision(
			id: "REV1",
			noteID: "H1",
			title: "Essay",
			body: "older text",
			source: .conflict,
			rev: 3,
			createdAt: "2026-12-03T10:00:00.000Z"
		)
		try db.cacheRevisions([olderRev], for: "H1")
		model.reloadLocalData()

		model.navigate(to: .note("H1", fromTrash: false))
		// Unsynced local edit before restoring must remain its own earlier queued mutation
		model.updateEditorBody("unsynced draft text")
		model.openHistory()
		#expect(model.historyOpen)
		#expect(model.historyRevisions.count == 1)

		model.restoreRevision(olderRev)
		#expect(!model.historyOpen)
		#expect(model.editorBody == "older text")
		#expect(try db.fetchNote(id: "H1")?.body == "older text")
		#expect(try await db.pendingMutationCount() == 2)

		let firstClaim = try await db.claimPendingMutations()
		let firstWire = try JSONDecoder().decode(NoteMutationWire.self, from: Data(try #require(firstClaim.first).payloadJSON.utf8))
		#expect(firstWire.patch.body == "unsynced draft text")
		#expect(firstWire.patch.snapshotBefore == nil)

		// Simulate server applying first mutation so restore advances and sends next
		let appliedResult = try JSONDecoder().decode(
			SyncMutationResultDTO.self,
			from: Data(#"{"mutation_id":"\#(firstWire.mutationID)","status":"applied","entity":"note","entity_id":"H1","slug":"essay","rev":5}"#.utf8)
		)
		try await db.applySyncPage(
			results: [appliedResult],
			changes: [],
			nextSinceRev: 5,
			openDirtyNoteID: nil
		)
		let secondClaim = try await db.claimPendingMutations()
		let secondWire = try JSONDecoder().decode(NoteMutationWire.self, from: Data(try #require(secondClaim.first).payloadJSON.utf8))
		#expect(secondWire.patch.body == "older text")
		#expect(secondWire.patch.snapshotBefore == true)
		#expect(secondWire.baseRev == 5)
	}

	@Test
	func `first save of a journal stub preserves journal space, trashed today-journal restores, and trashed notes guard history`() async throws {
		let model = try makeIsolatedModel()
		let db = model.database

		model.openOrCreateTodayJournal(focusBody: false)
		let jID = try #require(model.activeNote?.id)
		model.updateEditorBody("Rain all morning.")
		model.flushActiveBufferIfDirty()
		let saved = try #require(try db.fetchNote(id: jID))
		#expect(saved.space == .journal)

		// Trash today's journal, verify openHistory is ignored on trashed note, then cmd-J restores it cleanly
		model.deleteNote(id: jID)
		model.navigate(to: .note(jID, fromTrash: true))
		model.openHistory()
		#expect(!model.historyOpen)

		model.openOrCreateTodayJournal(focusBody: false)
		#expect(model.activeNote?.id == jID)
		#expect(model.activeNote?.isDeleted == false)
	}

	@Test
	func `clipURL ignores double submits while in flight and reuses one mutation_id`() async throws {
		final class CountingTransport: HTTPTransport, @unchecked Sendable {
			let savedMutationIDs = Mutex<[String]>([])
			func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
				let json = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
				let mid = json?["mutation_id"] as? String ?? ""
				savedMutationIDs.withLock { $0.append(mid) }
				let payload = """
				{"note":{"id":"01CLIP","slug":"essay","space":"cut","title":"Essay","body":"clean","source_url":"https://example.org/essay","author":null,"published_at":null,"rev":1,"created_at":"2026-12-03T00:00:00Z","updated_at":"2026-12-03T00:00:00Z","deleted_at":null,"purged_at":null}}
				"""
				return (Data(payload.utf8), HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!)
			}
		}

		let transport = CountingTransport()
		let api = LichenAPI(
			credentials: LichenCredentials(baseURL: URL(string: "https://lichen.test")!, token: "tok"),
			transport: transport
		)
		let extractCount = Mutex<Int>(0)
		let model = try makeIsolatedModel(api: api) { url in
			extractCount.withLock { $0 += 1 }
			try await Task.sleep(for: .milliseconds(120))
			return ExtractedArticle(url: url.absoluteString, title: "Essay", bodyMarkdown: "clean")
		}

		// Two back-to-back submits (e.g. double Return) must only clip once and show inline pending row.
		model.clipURL("https://example.org/essay")
		model.clipURL("https://example.org/essay")
		#expect(model.currentRoute == .list(.cut))
		#expect(model.pendingClips.count == 1)
		#expect(model.pendingClips.first?.failedMessage == nil)

		try await Task.sleep(for: .milliseconds(250))
		#expect(model.pendingClips.isEmpty)
		#expect(extractCount.withLock { $0 } == 1)
		#expect(transport.savedMutationIDs.withLock { $0.count } == 1)
		#expect(model.cutsList.first?.id == "01CLIP")

		// Toggle read/unread on the clipped Cut
		model.toggleNoteRead(id: "01CLIP")
		#expect(model.cutsList.first?.isRead == true)
		model.toggleNoteRead(id: "01CLIP")
		#expect(model.cutsList.first?.isRead == false)
	}

	@Test
	func `palette builds contextual actions and unified search rows`() async throws {
		let model = try makeIsolatedModel()
		let db = model.database

		let note = Note(id: "P1", slug: "design-ethos", space: .note, title: "Design Ethos", body: "quiet software written with love", rev: 1)
		try await seedNotes([note], in: db)
		model.reloadLocalData()

		model.navigate(to: .note("P1", fromTrash: false))
		model.openPalette()
		let actionLabels = model.currentPaletteActions().map(\.title)
		#expect(actionLabels.contains("rename"))
		#expect(actionLabels.contains("history"))
		#expect(actionLabels.contains("delete note"))
		#if os(macOS)
		let rowLabels = model.paletteRows.map(\.title)
		#expect(rowLabels.contains("rename"))
		#expect(rowLabels.contains("history"))
		#expect(rowLabels.contains("delete note"))
		#endif

		model.paletteQuery = "des"
		#expect(model.paletteAutocompleteSuffix == "ign Ethos")

		model.paletteQuery = "ethos"
		model.recomputePaletteRows(isMac: true)
		let firstRow = try #require(model.paletteRows.first)
		#expect(firstRow.title == "Design Ethos")

		model.paletteQuery = "trash"
		model.recomputePaletteRows(isMac: true)
		#expect(!model.paletteRows.contains { $0.id == "page-trash" })
		#expect(model.paletteRows.contains { $0.title == "trash" && $0.meta == "action" })

		model.movePaletteCursor(delta: 1)
		model.paletteQuery = "brand new thought"
		#expect(model.paletteCursorIndex == 0)
		model.recomputePaletteRows(isMac: true)
		#expect(model.paletteRows.first?.id == "create-new")
		#expect(model.paletteRows.first?.meta == "new note")
		#expect(model.paletteRows.first?.title == "brand new thought")
		#expect(model.paletteRows.contains {
			if case .createNote(let t) = $0.kind { return t == "brand new thought" }
			return false
		})
	}

	@Test
	func `theme action cycles system, light, and dark and stays searchable`() throws {
		let model = try makeIsolatedModel()
		let previousSaved = UserDefaults.standard.string(forKey: "lichen.appearance")
		defer {
			if let previousSaved {
				UserDefaults.standard.set(previousSaved, forKey: "lichen.appearance")
			} else {
				UserDefaults.standard.removeObject(forKey: "lichen.appearance")
			}
		}

		model.appearance = .system
		model.openPalette()

		func themeAction() throws -> PaletteAction {
			try #require(model.currentPaletteActions().first { $0.id == "glob-theme" })
		}

		#expect(try themeAction().title == "theme: system")
		model.executeAction(try themeAction())
		#expect(model.appearance == .light)
		#expect(try themeAction().title == "theme: light")

		model.executeAction(try themeAction())
		#expect(model.appearance == .dark)
		#expect(try themeAction().title == "theme: dark")

		model.executeAction(try themeAction())
		#expect(model.appearance == .system)
		#expect(try themeAction().title == "theme: system")

		for term in ["auto", "system", "light", "dark", "theme"] {
			model.paletteQuery = term
			model.recomputePaletteRows(isMac: true)
			#expect(model.paletteRows.contains { $0.id == "act-glob-theme" }, "missing theme row for query \(term)")
		}
	}

	@Test
	func `search ranks a matching action above a body hit and drops scattered title matches`() async throws {
		let model = try makeIsolatedModel()
		try await seedNotes([
			Note(id: "C1", slug: "sister-story", space: .cut, title: "the big sister story", body: "essay", rev: 1),
			Note(id: "N1", slug: "ideas", space: .note, title: "ideas", body: "a family history told through recipes", rev: 2),
		], in: model.database)
		model.reloadLocalData()
		model.navigate(to: .note("N1", fromTrash: false))
		model.openPalette()
		model.paletteQuery = "history"
		model.recomputePaletteRows(isMac: true)

		let titles = model.paletteRows.map(\.title)
		#expect(titles.first == "history")
		#expect(titles.dropFirst().first == "ideas")
		#expect(!titles.contains("the big sister story"))
		#expect(model.paletteRows.last?.id == "create-new")
	}

	@Test
	func `opening a note never replays an earlier focus request`() async throws {
		let model = try makeIsolatedModel()
		try await seedNotes([Note(id: "N1", slug: "alpha", space: .note, title: "Alpha", body: "one", rev: 1)], in: model.database)
		model.reloadLocalData()

		model.createNewNote()
		#expect(model.focusPulse != nil)
		model.navigate(to: .note("N1", fromTrash: false))
		#expect(model.focusPulse == nil)
		model.openOrCreateTodayJournal()
		#expect(model.focusPulse?.target == .bodyEnd)
		model.navigateBack()
		#expect(model.focusPulse == nil)

		// A field taking focus clears the request, but never a newer one issued meanwhile.
		model.requestFocus(.title)
		model.focusRequestHandled()
		try await Task.sleep(for: .milliseconds(20))
		#expect(model.focusPulse == nil)
		model.requestFocus(.title)
		model.focusRequestHandled()
		model.requestFocus(.bodyEnd)
		try await Task.sleep(for: .milliseconds(20))
		#expect(model.focusPulse?.target == .bodyEnd)
	}

	@Test
	func `slugs follow the title`() async throws {
		let model = try makeIsolatedModel()
		let db = model.database
		try await seedNotes([Note(id: "OLD", slug: "untitled-2", space: .note, title: "", body: "ideas", rev: 3)], in: db)

		model.createNewNote()
		let id = try #require(model.activeNote?.id)
		#expect(model.activeNote?.slug == "untitled")
		model.updateEditorTitle("Grants")
		model.flushActiveBufferIfDirty()
		model.updateEditorTitle("Grants & Fellowships")
		model.flushActiveBufferIfDirty()
		#expect(try db.fetchNote(id: id)?.slug == "grants-fellowships")
		let queued = try await db.claimPendingMutations()
		#expect(queued.first?.payloadJSON.contains(#""slug":"grants-fellowships""#) == true)

		model.navigate(to: .list(.note))
		model.navigate(to: .note(id, fromTrash: false))
		model.updateEditorTitle("Funding")
		model.flushActiveBufferIfDirty()
		#expect(try db.fetchNote(id: id)?.slug == "funding")

		model.navigate(to: .note("OLD", fromTrash: false))
		model.updateEditorTitle("lichen")
		model.flushActiveBufferIfDirty()
		#expect(try db.fetchNote(id: "OLD")?.slug == "lichen")

		model.createNewNote()
		let emojiID = try #require(model.activeNote?.id)
		model.updateEditorTitle("✨")
		model.flushActiveBufferIfDirty()
		#expect(try db.fetchNote(id: emojiID)?.slug == "untitled")

		model.createNewNote()
		let dateID = try #require(model.activeNote?.id)
		model.updateEditorTitle("2026-12-08")
		model.flushActiveBufferIfDirty()
		#expect(try db.fetchNote(id: dateID)?.slug == "untitled")

		model.createNewNote(initialTitle: "Ideas")
		#expect(model.focusPulse?.target == .bodyEnd)
	}

	@Test
	func `list delete keeps the cursor in place and undo brings notes back`() async throws {
		let model = try makeIsolatedModel()
		try await seedNotes([
			Note(id: "N1", slug: "a", space: .note, title: "A", body: "", rev: 1, updatedAt: "2026-12-01T10:00:00.000Z"),
			Note(id: "N2", slug: "b", space: .note, title: "B", body: "", rev: 2, updatedAt: "2026-12-02T10:00:00.000Z"),
			Note(id: "N3", slug: "c", space: .note, title: "C", body: "", rev: 3, updatedAt: "2026-12-03T10:00:00.000Z"),
		], in: model.database)
		model.reloadLocalData()

		model.moveListCursor(delta: 1)
		model.deleteCursorItem()
		#expect(model.notesList.map(\.id) == ["N3", "N1"])
		#expect(model.resolvedCursorID(for: .note) == "N1")
		model.deleteCursorItem()
		#expect(model.resolvedCursorID(for: .note) == "N3")

		// Undo puts each note back where it was: trashing and restoring aren't edits.
		model.undoLastDelete()
		#expect(model.notesList.map(\.id) == ["N3", "N1"])
		#expect(model.resolvedCursorID(for: .note) == "N1")
		model.undoLastDelete()
		#expect(model.notesList.map(\.id) == ["N3", "N2", "N1"])
		#expect(!model.canUndoDelete)
		#expect(model.currentRoute == .list(.note))

		model.deleteCursorItem()
		model.navigate(to: .list(.journal))
		#expect(!model.canUndoDelete)

		// Deleting the open note (⌘K → delete) is undoable from the list it lands on.
		model.navigate(to: .note("N1", fromTrash: false))
		model.deleteNote(id: "N1")
		#expect(model.currentRoute == .list(.note))
		#expect(model.canUndoDelete)

		// `r` in Trash restores in place instead of opening the note.
		model.navigate(to: .list(.trash))
		let trashed = model.trashList.map(\.id)
		model.restoreCursorTrashedNote()
		#expect(model.currentRoute == .list(.trash))
		#expect(model.trashList.count == trashed.count - 1)
	}

	@Test
	func `deep links route to spaces and notes`() async throws {
		let model = try makeIsolatedModel()
		try await seedNotes([
			Note(id: "N1", slug: "now", space: .note, title: "now", body: "focus", rev: 1),
		], in: model.database)
		model.reloadLocalData()

		model.handleIncomingURL(try #require(URL(string: "lichen://cuts")))
		#expect(model.currentRoute == .list(.cut))

		model.handleIncomingURL(try #require(URL(string: "lichen://note/now")))
		#expect(model.activeNote?.id == "N1")
	}

	/// What the reader shows, one line per paragraph, with `_` for each cell of indent.
	private func shown(_ markdown: String) -> [String] {
		MarkdownSegment.segments(for: markdown).flatMap { segment -> [String] in
			switch segment {
			case .prose(_, let text, _, _):
				var lines: [String] = []
				(text.string as NSString).enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: .byParagraphs) { line, range, _, _ in
					let style = text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
					let cells = Int((style?.firstLineHeadIndent ?? 0) / LichenMetrics.kozoCellWidth)
					lines.append(String(repeating: "_", count: cells) + (line ?? ""))
				}
				return lines
			case .wide(_, let text, _): return text.components(separatedBy: "\n").map { "|" + $0 }
			case .image(_, let url, let alt): return ["image \(url.absoluteString) \(alt)"]
			case .space: return ["space"]
			}
		}
	}

	@Test func `reader shows common markdown as it was written`() {
		#expect(shown("## 1\\. Title\n\n#hashtag\n###") == ["1. Title", "#hashtag"])
		#expect(shown("> one\n>\n> two") == ["__one", "__two"])
		#expect(shown("- a\n  - nested\n- b\n\n  more of b\n\n3. three") == ["– a", "__– nested", "– b", "__more of b", "3. three"])
		#expect(shown("roses  \nviolets\nare blue") == ["roses\u{2028}violets are blue"])
		#expect(shown("| Name | Size |\n| - | - |\n| one | |\n| three | 33 |") == ["|Name   Size", "|", "|one        ", "|three  33  "])
		#expect(shown("[![a map](https://x.org/m.png)](https://x.org/post) after") == ["image https://x.org/m.png a map", " after"])
		#expect(shown("```swift\nlet x = 1\n  y\n```") == ["|let x = 1", "|  y"])
	}

	@Test func `reader only links to the web`() throws {
		guard case .prose(_, let text, _, _) = MarkdownSegment.segments(for: "[a](https://x.org) [b](shortcuts://run) [c](file:///etc)").first else {
			Issue.record("Expected prose")
			return
		}
		var links: [String] = []
		text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, _ in
			if let url = value as? URL { links.append(url.absoluteString) }
		}
		#expect(links == ["https://x.org"])
	}

	@Test
	func `reader keeps prose in one selectable run, split only by code and images`() throws {
		let md = "# Title\n\nOne\n\n---\n\n- a\n- b\n\n```\ncode\n```\n\nTwo"
		let segments = MarkdownSegment.segments(for: md)
		#expect(segments.count == 3)
		guard case .prose(_, let text, let top, let bottom) = segments[0] else {
			Issue.record("Expected a prose run first")
			return
		}
		#expect(text.string == "Title\nOne\n– a\n– b")
		#expect(top == 0)
		#expect(bottom == LichenMetrics.kozoRowHeight)
		// The rule after "One" is space in the run, not a break in it.
		let one = try #require(text.attribute(.paragraphStyle, at: 6, effectiveRange: nil) as? NSParagraphStyle)
		#expect(one.paragraphSpacing == 2 * LichenMetrics.kozoRowHeight)
		let item = try #require(text.attribute(.paragraphStyle, at: 10, effectiveRange: nil) as? NSParagraphStyle)
		#expect(item.paragraphSpacing == LichenMetrics.kozoParagraphSpacing)
		#expect(item.headIndent == 2 * LichenMetrics.kozoCellWidth)
		// Copying puts a blank line wherever the reader shows a gap, and leaves list items adjacent.
		#expect(text.textWithParagraphGaps == "Title\n\nOne\n\n– a\n– b")
		#expect(text.attributedSubstring(from: NSRange(location: 0, length: 6)).textWithParagraphGaps == "Title\n")
		if case .wide(_, "code", .muted) = segments[1] {} else { Issue.record("Expected the code block second") }
		if case .prose(_, let rest, _, _) = segments[2] { #expect(rest.string == "Two") } else { Issue.record("Expected a prose run last") }
	}

	@Test
	func `cmd-J flushes unflushed edits from previous note and preserves lazy stub on back-forward`() async throws {
		let model = try makeIsolatedModel()
		let db = model.database

		let n1 = Note(id: "PREV1", slug: "prev", space: .note, title: "Prev", body: "initial", rev: 1)
		try await seedNotes([n1], in: db)
		model.reloadLocalData()

		model.navigate(to: .note("PREV1", fromTrash: false))
		model.updateEditorBody("initial + unsaved tail")
		#expect(model.isBufferDirty)

		model.openOrCreateTodayJournal(focusBody: false)

		#expect(try db.fetchNote(id: "PREV1")?.body == "initial + unsaved tail")
		#expect(model.syncStatus == .nominal)

		let stubID = try #require(model.activeNote?.id)
		model.navigateBack()
		#expect(model.activeNote?.id == "PREV1")
		model.navigateForward()
		#expect(model.activeNote?.id == stubID)
	}

	@Test
	func `minimal text diff preserves caret position across remote edits`() throws {
		let diff = try #require(MinimalTextDiff.diffUTF16(from: "hello world", to: "hello brave world"))
		#expect(diff.range == NSRange(location: 6, length: 0))
		#expect(diff.replacement == "brave ")

		#expect(MinimalTextDiff.adjustedCaret(previousLocation: 2, editRange: diff.range, replacementUTF16Length: 6, newTotalLength: 17) == 2)
		#expect(MinimalTextDiff.adjustedCaret(previousLocation: 11, editRange: diff.range, replacementUTF16Length: 6, newTotalLength: 17) == 17)
	}

	#if os(macOS)
	@Test
	func `mac editor keeps its own undo history and drops its selection when it loses focus`() {
		let coordinator = PlainTextEditor.Coordinator(onTextChange: { _ in }, onClimbToTitle: {}, onBlur: {})
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 630, height: 480), styleMask: [.borderless], backing: .buffered, defer: true)
		let tv = LichenNSTextView(usingTextLayoutManager: true)
		tv.frame = NSRect(x: 0, y: 0, width: 630, height: 480)
		tv.allowsUndo = true
		tv.delegate = coordinator
		window.contentView?.addSubview(tv)
		window.makeFirstResponder(tv)
		tv.insertText("oakline.studio\nmouthwash.studio", replacementRange: NSRange(location: NSNotFound, length: 0))
		#expect(coordinator.undoManager.canUndo)
		#expect(window.undoManager?.canUndo != true)

		tv.setSelectedRange((tv.string as NSString).range(of: "mouthwash.studio"))
		window.makeFirstResponder(nil)
		#expect(tv.selectedRange().length == 0)
	}

	/// Waits for SwiftUI to mount a matching AppKit view in `window`.
	private func view<V: NSView>(_ type: V.Type, in window: NSWindow, where match: (V) -> Bool) async -> V? {
		func find(_ view: NSView) -> V? {
			if let view = view as? V, match(view) { return view }
			for subview in view.subviews {
				if let found = find(subview) { return found }
			}
			return nil
		}
		for _ in 0..<50 {
			window.contentView?.layoutSubtreeIfNeeded()
			if let contentView = window.contentView, let found = find(contentView) { return found }
			try? await Task.sleep(for: .milliseconds(20))
		}
		return nil
	}

	private func key(_ chars: String, code: UInt16, _ modifiers: NSEvent.ModifierFlags = [], in window: NSWindow?) throws -> NSEvent {
		try #require(NSEvent.keyEvent(
			with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window?.windowNumber ?? 0,
			context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code
		))
	}

	@Test func `shortcuts leave notes alone while the window is closed or a panel is in front`() async throws {
		let model = try makeIsolatedModel()
		try await seedNotes([Note(id: "K1", slug: "one", space: .note, title: "one", body: "", rev: 1)], in: model.database)
		model.reloadLocalData()
		let keyboard = MacKeyboardController(model: model)
		#expect(try !keyboard.handle(key("\u{7F}", code: 51, .command, in: nil)))
		let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
		#expect(try !keyboard.handle(key("\u{7F}", code: 51, .command, in: panel)))
		#expect(model.notesList.map(\.id) == ["K1"])
	}

	@Test(.timeLimit(.minutes(1)))
	func `leaving the palette goes back to the same place in the note`() async throws {
		let model = try makeIsolatedModel()
		try await seedNotes([Note(id: "K2", slug: "two", space: .note, title: "two", body: "some text", rev: 1)], in: model.database)
		model.reloadLocalData()
		model.navigate(to: .note("K2", fromTrash: false))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
		window.contentView = NSHostingView(rootView: MacRootView(model: model, metrics: MacWindowMetrics()))
		let editor = try #require(await view(LichenNSTextView.self, in: window) { $0.string == "some text" })
		window.makeFirstResponder(editor)
		editor.setSelectedRange(NSRange(location: 4, length: 0))

		let keyboard = MacKeyboardController(model: model)
		#expect(try keyboard.handle(key("k", code: 40, .command, in: window)))
		#expect(model.paletteOpen)
		while window.firstResponder === editor {
			window.contentView?.layoutSubtreeIfNeeded()
			try await Task.sleep(for: .milliseconds(20))
		}
		#expect(try keyboard.handle(key("\u{1B}", code: 53, in: window)))
		try await Task.sleep(for: .milliseconds(100))
		#expect(!model.paletteOpen)
		#expect(window.firstResponder === editor)
		#expect(editor.selectedRange().location == 4)
	}

	@Test(.timeLimit(.minutes(1)))
	func `a long cut is shown whole`() async throws {
		let model = try makeIsolatedModel()
		let body = Array(repeating: String(repeating: "word ", count: 40), count: 12).joined(separator: "\n\n")
		try await seedNotes([Note(id: "C8", slug: "whole", space: .cut, title: "whole", body: body, rev: 1)], in: model.database)
		model.reloadLocalData()
		model.navigate(to: .note("C8", fromTrash: false))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
		window.contentView = NSHostingView(rootView: MacRootView(model: model, metrics: MacWindowMetrics()))
		let reader = try #require(await view(ReaderNSTextView.self, in: window) { $0.frame.height > 0 })
		let layout = try #require(reader.textLayoutManager)
		layout.ensureLayout(for: layout.documentRange)
		#expect(reader.frame.height == layout.usageBoundsForTextContainer.height)
	}

	@Test(.timeLimit(.minutes(1)))
	func `a cut marked unread at its end stays unread until you reach the end again`() async throws {
		let model = try makeIsolatedModel()
		let body = (1...120).map { "Paragraph \($0)." }.joined(separator: "\n\n")
		try await seedNotes([Note(id: "C9", slug: "long", space: .cut, title: "long", body: body, rev: 1)], in: model.database)
		model.reloadLocalData()
		model.navigate(to: .note("C9", fromTrash: false))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
		window.contentView = NSHostingView(rootView: MacRootView(model: model, metrics: MacWindowMetrics()))
		window.orderBack(nil)
		defer { window.orderOut(nil) }
		while model.activeNote?.isRead != true {
			model.requestSmoothScroll(deltaY: 20_000)
			try await Task.sleep(for: .milliseconds(100))
		}
		model.setNoteRead(id: "C9", read: false)
		model.requestSmoothScroll(deltaY: -10)
		try await Task.sleep(for: .milliseconds(400))
		#expect(model.activeNote?.isRead == false)
	}

	@Test(.timeLimit(.minutes(1)))
	func `mac editor shortens links while blurred without changing the note, and clicks open them`() async throws {
		let longURL = "https://www.crowdsupply.com/modos-tech/modos-paper-monitor/updates/a-technical-deep-dive-into-glider"
		let body = "\(longURL)\nreading list mouthwash.studio\nhttps://github.com/eikopf/femto"
		let model = try makeIsolatedModel()
		try await seedNotes([Note(id: "N1", slug: "links", space: .note, title: "links", body: body, rev: 1)], in: model.database)
		model.reloadLocalData()
		model.navigate(to: .note("N1", fromTrash: false))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 720), styleMask: [.titled], backing: .buffered, defer: true)
		window.contentView = NSHostingView(rootView: MacRootView(model: model, metrics: MacWindowMetrics()))
		let editor = try #require(await view(LichenNSTextView.self, in: window) { $0.string == body })
		let baseSize = LichenMetrics.kozoSize
		var opened: [String] = []
		editor.openLink = { opened.append($0.absoluteString) }

		let links = editor.links
		let crowdsupply = try #require(links.first)
		let crowdsupplyShort = try #require(crowdsupply.shortRange)
		func width(_ range: NSRange) -> CGFloat { editor.rects(for: range).reduce(0) { $0 + $1.width } }
		func center(_ range: NSRange) throws -> NSPoint {
			let rect = try #require(editor.rects(for: range).first)
			return NSPoint(x: rect.midX, y: rect.midY)
		}
		/// Clicks the way AppKit does: the window focuses the clicked view first, then calls `mouseDown`.
		func click(_ point: NSPoint, command: Bool = false) throws {
			func event(_ type: NSEvent.EventType) throws -> NSEvent {
				try #require(NSEvent.mouseEvent(
					with: type, location: editor.convert(point, to: nil), modifierFlags: command ? .command : [],
					timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
					eventNumber: 0, clickCount: 1, pressure: 1
				))
			}
			let down = try event(.leftMouseDown)
			editor.currentEvent = { down }
			window.makeFirstResponder(editor)
			// The mouse-up ends AppKit's click tracking; drop it if the click never started tracking.
			NSApp.postEvent(try event(.leftMouseUp), atStart: false)
			editor.mouseDown(with: down)
			_ = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true)
			editor.currentEvent = { nil }
		}
		func everyFontIsBase() -> Bool {
			var allBase = true
			editor.textStorage?.enumerateAttribute(.font, in: NSRange(location: 0, length: editor.textStorage?.length ?? 0)) { font, _, _ in
				if (font as? NSFont)?.pointSize != baseSize { allBase = false }
			}
			return allBase
		}

		// Blurred: the hidden parts take no space, clicks open links, and blank space beside or below one doesn't.
		#expect(abs(width(crowdsupply.range) - width(crowdsupplyShort)) < 3)
		#expect(everyFontIsBase())
		try click(center(crowdsupplyShort))
		try click(center(links[1].range))
		#expect(opened == [longURL, "https://mouthwash.studio"])
		#expect(window.firstResponder !== editor)
		#expect(abs(width(crowdsupply.range) - width(crowdsupplyShort)) < 3)
		let mouthwash = try #require(editor.rects(for: links[1].range).last)
		#expect(editor.link(at: NSPoint(x: mouthwash.maxX + 40, y: mouthwash.midY)) == nil)
		let github = try #require(editor.rects(for: links[2].shortRange ?? links[2].range).last)
		#expect(editor.link(at: NSPoint(x: github.midX, y: github.maxY + 30)) == nil)

		// Clicking plain text edits there, with the links back in full.
		let readingList = (body as NSString).range(of: "reading")
		try click(center(NSRange(location: readingList.location + 3, length: 1)))
		#expect(window.firstResponder === editor)
		#expect(width(crowdsupply.range) > 2 * width(crowdsupplyShort))
		editor.setSelectedRange(NSRange(location: 0, length: 0))
		#expect((editor.typingAttributes[.font] as? NSFont)?.pointSize == baseSize)

		// Editing: ⌘-click opens a link; a plain click wouldn't.
		try click(center(crowdsupplyShort), command: true)
		#expect(opened.count == 3)

		// Typing there is visible, and a focused ⌘Z is saved.
		editor.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
		#expect(everyFontIsBase())
		#expect(model.editorBody == "x" + body)
		editor.undoManager?.undo()
		#expect(model.editorBody == body)

		// Blurred ⌘Z and a later redo never leave the shortened form or its style behind.
		editor.insertText("!", replacementRange: NSRange(location: (body as NSString).length, length: 0))
		window.makeFirstResponder(nil)
		#expect(abs(width(crowdsupply.range) - width(crowdsupplyShort)) < 3)
		editor.undoManager?.undo()
		#expect(editor.string == body)
		#expect(model.editorBody == body)
		window.makeFirstResponder(editor)
		editor.undoManager?.redo()
		#expect(model.editorBody == body + "!")
		#expect(everyFontIsBase())
		editor.undoManager?.undo()
		model.flushActiveBufferIfDirty()
		#expect(try model.database.fetchNote(id: "N1")?.body == body)
	}

	@Test
	func `mac title field clears the new-note focus request once it takes focus`() async throws {
		let model = try makeIsolatedModel()
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 720), styleMask: [.titled], backing: .buffered, defer: true)
		window.contentView = NSHostingView(rootView: MacRootView(model: model, metrics: MacWindowMetrics()))
		model.createNewNote()
		#expect(model.focusPulse?.target == .title)
		// Nothing is left for a title view rebuilt later (window resized across the compact width) to replay.
		for _ in 0..<50 where model.focusPulse != nil {
			window.contentView?.layoutSubtreeIfNeeded()
			try await Task.sleep(for: .milliseconds(20))
		}
		#expect(window.firstResponder is LichenFieldTextView)
		#expect(model.focusPulse == nil)
	}

	@Test
	func `mac title field starts each note with a fresh undo history`() async throws {
		let model = try makeIsolatedModel()
		try await seedNotes([
			Note(id: "N1", slug: "alpha", space: .note, title: "Alpha", body: "one", rev: 1),
			Note(id: "N2", slug: "beta", space: .note, title: "Beta", body: "two", rev: 2),
		], in: model.database)
		model.reloadLocalData()
		model.navigate(to: .note("N1", fromTrash: false))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 720), styleMask: [.titled], backing: .buffered, defer: true)
		window.contentView = NSHostingView(rootView: MacRootView(model: model, metrics: MacWindowMetrics()))

		let alpha = try #require(await view(LichenFieldTextView.self, in: window) { $0.string == "Alpha" })
		window.makeFirstResponder(alpha)
		alpha.insertText(" Notes", replacementRange: NSRange(location: NSNotFound, length: 0))
		#expect(model.editorTitle == "Alpha Notes")
		// Let SwiftUI re-render between edits, as it does between keystrokes.
		func settle() async throws {
			try await Task.sleep(for: .milliseconds(50))
			window.contentView?.layoutSubtreeIfNeeded()
		}
		try await settle()
		alpha.undoManager?.undo()
		#expect(model.editorTitle == "Alpha")
		try await settle()
		alpha.undoManager?.redo()
		#expect(model.editorTitle == "Alpha Notes")
		model.flushActiveBufferIfDirty()

		model.navigate(to: .note("N2", fromTrash: false))
		let beta = try #require(await view(LichenFieldTextView.self, in: window) { $0.string == "Beta" })
		#expect(beta.undoManager?.canUndo != true)
	}

	@Test
	func `undoing a paste with line breaks puts the mac title back`() async throws {
		let model = try makeIsolatedModel()
		try await seedNotes([Note(id: "N1", slug: "title", space: .note, title: "Title", body: "", rev: 1)], in: model.database)
		model.navigate(to: .note("N1", fromTrash: false))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 720), styleMask: [.titled], backing: .buffered, defer: true)
		window.contentView = NSHostingView(rootView: MacRootView(model: model, metrics: MacWindowMetrics()))
		let title = try #require(await view(LichenFieldTextView.self, in: window) { $0.string == "Title" })
		window.makeFirstResponder(title)
		title.setSelectedRange(NSRange(location: 2, length: 0))
		let pasteboard = NSPasteboard.withUniqueName()
		pasteboard.setString("a\r\nb\nc", forType: .string)
		#expect(title.readSelection(from: pasteboard))
		#expect(model.editorTitle == "Tia b ctle")
		#expect(title.selectedRange().location == 7)
		try await Task.sleep(for: .milliseconds(50)) // let SwiftUI re-render, as it does between keystrokes
		title.undoManager?.undo()
		#expect(model.editorTitle == "Title")
	}

	@Test
	func `mac cut title never replays a rename when the cut goes back into edit mode`() async throws {
		let model = try makeIsolatedModel()
		try await seedNotes([Note(id: "C1", slug: "essay", space: .cut, title: "Essay", body: "words", rev: 1)], in: model.database)
		model.reloadLocalData()
		model.navigate(to: .note("C1", fromTrash: false))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 720), styleMask: [.titled], backing: .buffered, defer: true)
		window.contentView = NSHostingView(rootView: MacRootView(model: model, metrics: MacWindowMetrics()))
		func settle() async throws {
			for _ in 0..<10 {
				window.contentView?.layoutSubtreeIfNeeded()
				try await Task.sleep(for: .milliseconds(20))
			}
		}

		// Edit the Markdown and rename: the title takes focus.
		model.toggleCutEditing()
		let title = try #require(await view(LichenFieldTextView.self, in: window) { $0.string == "Essay" })
		try await settle()
		model.requestFocus(.title)
		try await settle()
		#expect(window.firstResponder === title)

		// Back to the reader and into edit mode again: the body takes focus, not the remounted title.
		model.toggleCutEditing()
		try await settle()
		model.toggleCutEditing()
		try await settle()
		#expect(window.firstResponder is LichenNSTextView)
	}

	@Test(.timeLimit(.minutes(1)))
	func `mac editor lays out long multi-link notes contiguously and separates new lines from soft wraps`() async throws {
		let wrapped = String(repeating: "word ", count: 24).trimmingCharacters(in: .whitespaces)
		let section = (1...25).map { i in
			"## Section \(i)\n\n\(wrapped)\nNext line in section \(i) with [link](https://example.org/docs/item-\(i)/details)\n"
		}.joined(separator: "\n")
		let model = try makeIsolatedModel()
		try await seedNotes([Note(id: "ML1", slug: "long-md", space: .note, title: "long-md", body: section, rev: 1)], in: model.database)
		model.reloadLocalData()
		model.navigate(to: .note("ML1", fromTrash: false))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 720), styleMask: [.titled], backing: .buffered, defer: true)
		window.contentView = NSHostingView(rootView: MacRootView(model: model, metrics: MacWindowMetrics()))
		let editor = try #require(await view(LichenNSTextView.self, in: window) { $0.string == section })

		// Querying links across the note must never corrupt TextKit 2 fragment frames.
		_ = editor.link(at: NSPoint(x: 20, y: 12))
		let height = editor.computedContentHeight(forWidth: LichenMetrics.measureWidth)
		let tlm = try #require(editor.textLayoutManager)
		let tcm = try #require(tlm.textContentManager)
		var prevMaxY: CGFloat = 0
		var wrappedDelta: CGFloat?
		var newlineDelta: CGFloat?
		tlm.enumerateTextLayoutFragments(from: tcm.documentRange.location, options: [.ensuresLayout]) { frag in
			#expect(abs(frag.layoutFragmentFrame.minY - prevMaxY) <= 0.5)
			if frag.textLineFragments.count >= 2, wrappedDelta == nil {
				let l0 = frag.textLineFragments[0].typographicBounds
				let l1 = frag.textLineFragments[1].typographicBounds
				wrappedDelta = l1.minY - l0.minY
				newlineDelta = frag.layoutFragmentFrame.height - l1.minY
			}
			prevMaxY = frag.layoutFragmentFrame.maxY
			return true
		}
		#expect(abs(prevMaxY - height) <= 1)
		#expect(wrappedDelta == LichenMetrics.kozoLineHeight)
		#expect(newlineDelta == LichenMetrics.kozoLineHeight + LichenMetrics.kozoParagraphSpacing)
	}

	#endif

	#if os(iOS)
	/// Waits for SwiftUI to mount a matching UIKit view in `window`.
	private func uiView<V: UIView>(_ type: V.Type, in window: UIWindow, where match: (V) -> Bool) async -> V? {
		func find(_ view: UIView) -> V? {
			if let view = view as? V, match(view) { return view }
			for subview in view.subviews {
				if let found = find(subview) { return found }
			}
			return nil
		}
		for _ in 0..<50 {
			window.layoutIfNeeded()
			if let found = find(window) { return found }
			try? await Task.sleep(for: .milliseconds(20))
		}
		return nil
	}

	@Test(.timeLimit(.minutes(1)))
	func `a long cut is shown whole`() async throws {
		let model = try makeIsolatedModel()
		let body = Array(repeating: String(repeating: "word ", count: 40), count: 12).joined(separator: "\n\n")
		try await seedNotes([Note(id: "C8", slug: "whole", space: .cut, title: "whole", body: body, rev: 1)], in: model.database)
		model.reloadLocalData()
		model.navigate(to: .note("C8", fromTrash: false))
		let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
		let window = UIWindow(windowScene: scene)
		window.rootViewController = UIHostingController(rootView: PhoneRootView(model: model))
		window.makeKeyAndVisible()
		defer { window.isHidden = true }
		let reader = try #require(await uiView(ReaderUITextView.self, in: window) { $0.frame.height > 0 })
		let layout = try #require(reader.textLayoutManager)
		layout.ensureLayout(for: layout.documentRange)
		#expect(reader.frame.height >= layout.usageBoundsForTextContainer.height)
	}

	@Test(.timeLimit(.minutes(1)))
	func `iphone editor reads with short tappable links, edits with whole ones, and never changes the note`() async throws {
		let longURL = "https://www.crowdsupply.com/modos-tech/modos-paper-monitor/updates/a-technical-deep-dive-into-glider"
		let body = "\(longURL)\nreading list mouthwash.studio"
		let model = try makeIsolatedModel()
		try await seedNotes([Note(id: "N1", slug: "links", space: .note, title: "links", body: body, rev: 1)], in: model.database)
		model.reloadLocalData()
		model.navigate(to: .note("N1", fromTrash: false))
		let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
		let window = UIWindow(windowScene: scene)
		window.rootViewController = UIHostingController(rootView: PhoneRootView(model: model))
		window.makeKeyAndVisible()
		defer { window.isHidden = true }
		let editor = try #require(await uiView(LichenUITextView.self, in: window) { $0.text == body })
		#expect(editor.textLayoutManager != nil)
		let baseSize = try #require((editor.baseAttributes[.font] as? UIFont)?.pointSize)
		let link = try #require(editor.links.first)
		let short = try #require(link.shortRange)
		func width(_ range: NSRange) -> CGFloat { editor.rects(for: range).reduce(0) { $0 + $1.width } }
		func center(_ range: NSRange) throws -> CGPoint {
			let rect = try #require(editor.rects(for: range).first)
			return CGPoint(x: rect.midX, y: rect.midY)
		}
		func linkAttributes() -> Int {
			var count = 0
			editor.textStorage.enumerateAttribute(.link, in: NSRange(location: 0, length: editor.textStorage.length)) { value, _, _ in
				if value != nil { count += 1 }
			}
			return count
		}

		// Reading: read-only (so the system's link taps work), links styled and shortened.
		#expect(!editor.isEditable && !editor.isEditingNote)
		#expect(abs(width(link.range) - width(short)) < 3)
		#expect(editor.textStorage.attribute(.link, at: short.location, effectiveRange: nil) as? URL == URL(string: longURL))
		#expect(editor.link(at: try center(short)) != nil)
		let reading = (body as NSString).range(of: "reading")
		let plainPoint = try center(NSRange(location: reading.location + 3, length: 1))
		#expect(editor.link(at: plainPoint) == nil)

		// A tap on plain text edits right there, with links whole and no link styling left to type into.
		editor.startEditing(at: plainPoint)
		#expect(editor.isEditingNote && editor.isEditable && editor.isFirstResponder)
		#expect(abs(editor.selectedRange.location - (reading.location + 3)) <= 1)
		#expect(width(link.range) > 2 * width(short))
		#expect(linkAttributes() == 0)
		editor.selectedRange = NSRange(location: 0, length: 0)
		editor.insertText("x")
		#expect((editor.textStorage.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)?.pointSize == baseSize)
		#expect(editor.textStorage.attribute(.link, at: 0, effectiveRange: nil) == nil)
		#expect(model.editorBody == "x" + body)
		editor.undoManager?.undo()
		#expect(model.editorBody == body)

		// Dismissing the keyboard goes back to reading, and the note never saw the short form.
		_ = editor.resignFirstResponder()
		#expect(!editor.isEditable && !editor.isEditingNote)
		#expect(abs(width(link.range) - width(short)) < 3)
		#expect(editor.text == body)

		// A focus request (as from a new note or today's journal) still brings up the keyboard.
		model.requestFocus(.bodyEnd)
		for _ in 0..<50 where !editor.isFirstResponder {
			try await Task.sleep(for: .milliseconds(20))
		}
		#expect(editor.isEditingNote && editor.isFirstResponder)
		try await Task.sleep(for: .milliseconds(20))
		#expect(model.focusPulse == nil)
		_ = editor.resignFirstResponder()
		model.flushActiveBufferIfDirty()
		#expect(try model.database.fetchNote(id: "N1")?.body == body)
	}
	#endif

}
