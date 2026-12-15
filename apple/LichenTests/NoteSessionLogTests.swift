import Foundation
import LichenCore
import LichenShared
import Testing
@testable import Lichen

@MainActor
struct NoteSessionLogTests {
	private nonisolated struct Line: Decodable {
		let note, space, start, end: String
		let inserted, deleted: Int
	}

	private let log = NoteSessionLog(fileURL: .temporaryDirectory.appending(path: "note-sessions-\(UUID().uuidString).jsonl"))

	private func lines() throws -> [Line] {
		try Data(contentsOf: log.fileURL).split(separator: 0x0A).map { try JSONDecoder().decode(Line.self, from: Data($0)) }
	}

	@Test
	func `logs a line per note in front, counting edits`() throws {
		defer { try? FileManager.default.removeItem(at: log.fileURL) }
		log.show(Note(id: "J1", slug: "j", space: .journal, title: "", body: ""))
		#expect(log.current == nil)
		log.isWindowActive = true
		log.recordEdit(from: "", to: "some words")
		log.recordEdit(from: "some words", to: "some")
		log.show(Note(id: "C1", slug: "c", space: .cut, title: "", body: ""))
		log.isWindowActive = false
		log.recordEdit(from: "", to: "ignored")

		let written = try lines()
		#expect(written.map(\.note) == ["J1", "C1"])
		#expect(written.map(\.space) == ["journal", "cut"])
		#expect(written.map(\.inserted) == [10, 0])
		#expect(written.map(\.deleted) == [6, 0])
		#expect(written.allSatisfy { $0.start <= $0.end })
	}

	@Test
	func `sends only the latest lines`() throws {
		defer { try? FileManager.default.removeItem(at: log.fileURL) }
		#expect(log.recent() == nil)
		log.isWindowActive = true
		for id in ["N1", "N2", "N3"] {
			log.show(Note(id: id, slug: id, space: .note, title: "", body: ""))
		}
		log.isWindowActive = false

		let sent = try JSONDecoder().decode([String: [Line]].self, from: #require(log.recent(2)))
		#expect(sent["sessions"]?.map(\.note) == ["N2", "N3"])
	}

	@Test
	func `opening a note is not typing`() async throws {
		defer { try? FileManager.default.removeItem(at: log.fileURL) }
		let db = try LichenDatabase.inMemory()
		let keychain = KeychainStore(service: "com.keatonelvins.lichen.tests.\(UUID().uuidString)")
		let model = AppModel(database: db, keychain: keychain, noteSessions: log)
		try await db.applyAuthoritativeNote(Note(id: "N1", slug: "alpha", space: .note, title: "Alpha", body: "hello", rev: 1), force: true)
		model.reloadLocalData()
		log.isWindowActive = true

		model.navigate(to: .note("N1", fromTrash: false))
		#expect(log.current?.inserted == 0)
		model.updateEditorBody("hello there")
		model.updateEditorTitle("Alpha!")
		model.navigate(to: .list(.note))

		let written = try lines()
		#expect(written.map(\.note) == ["N1"])
		#expect(written.map(\.inserted) == [7])
	}
}
