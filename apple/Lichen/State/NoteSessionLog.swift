import Foundation
import LichenCore
import LichenShared
import OSLog

/// Which note was in front, when, and how much was typed.
final class NoteSessionLog {
	struct Session: Encodable {
		let note: String
		let space: NoteSpace
		let start: String
		var end = ""
		var inserted = 0
		var deleted = 0
	}

	let fileURL: URL
	private(set) var current: Session?
	private var front: (id: String, space: NoteSpace)?

	var isWindowActive = false {
		didSet {
			guard isWindowActive != oldValue else { return }
			isWindowActive ? begin() : end()
		}
	}

	init(fileURL: URL) {
		self.fileURL = fileURL
	}

	static func onDisk() -> NoteSessionLog {
		NoteSessionLog(fileURL: .applicationSupportDirectory
			.appending(path: LichenIdentifiers.databaseDirectoryName, directoryHint: .isDirectory)
			.appending(path: "note-sessions.jsonl"))
	}

	func show(_ note: Note?) {
		guard note?.id != front?.id else { return }
		end()
		front = note.map { ($0.id, $0.space) }
		begin()
	}

	func recordEdit(from old: String, to new: String) {
		guard current != nil, let diff = MinimalTextDiff.diffUTF16(from: old, to: new) else { return }
		current?.inserted += diff.replacement.utf16.count
		current?.deleted += diff.range.length
	}

	/// About the last month on a phone, as the body of `PUT /sessions`.
	func recent(_ count: Int = 200) -> Data? {
		guard let log = try? String(contentsOf: fileURL, encoding: .utf8) else { return nil }
		return Data("{\"sessions\":[\(log.split(separator: "\n").suffix(count).joined(separator: ","))]}".utf8)
	}

	private func begin() {
		guard isWindowActive, let front else { return }
		current = Session(note: front.id, space: front.space, start: LichenDate.iso8601Now())
	}

	private func end() {
		guard var session = current else { return }
		current = nil
		session.end = LichenDate.iso8601Now()
		do {
			let line = try JSONEncoder().encode(session) + Data("\n".utf8)
			if let file = try? FileHandle(forWritingTo: fileURL) {
				defer { try? file.close() }
				try file.seekToEnd()
				try file.write(contentsOf: line)
			} else {
				try line.write(to: fileURL, options: .withoutOverwriting)
			}
		} catch {
			Logger(subsystem: LichenIdentifiers.bundleID, category: "note-sessions").error("\(error.localizedDescription, privacy: .public)")
		}
	}
}
