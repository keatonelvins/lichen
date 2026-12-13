import Foundation
import LichenCore
import LichenShared

enum SpaceTab: String, CaseIterable, Identifiable, Sendable {
	case note
	case journal
	case cut
	case trash

	var id: String { rawValue }

	static let primaryTabs: [SpaceTab] = [.note, .journal, .cut]

	var stripLabel: String {
		switch self {
		case .note: "notes"
		case .journal: "journal"
		case .cut: "cuts"
		case .trash: "trash"
		}
	}

	var pageTitle: String { stripLabel }

	var allowsAlphaSort: Bool {
		self == .note || self == .cut
	}

	func sortLabel(for order: ListSortOrder) -> String {
		switch order {
		case .desc: "newest"
		case .asc: "oldest"
		case .alpha: "a to z"
		}
	}

	func sortHeaderLabel(for order: ListSortOrder) -> String? {
		guard order != .desc else { return nil }
		return order == .asc ? "oldest" : "a to z"
	}
}

enum Route: Equatable, Hashable, Sendable {
	case list(SpaceTab)
	case note(String, fromTrash: Bool = false)

	var space: SpaceTab {
		switch self {
		case .list(let s): s
		case .note(_, let fromTrash): fromTrash ? .trash : .note
		}
	}
}

enum PaletteScope: Equatable, Sendable {
	case context
	case global
	case searchOnly
}

enum PaletteActionKind: Equatable, Sendable {
	case restoreNote(String)
	case toggleCutEditing
	case toggleRead(String)
	case renameNote
	case openHistory
	case deleteNote(String)
	case cycleSort(SpaceTab)
	case newNote
	case todayJournal
	case promptClipURL
	case openTrash
	case cycleAppearance
	case promptConnectServer
	case openKeys
	case syncNow
}

struct PaletteAction: Identifiable, Equatable, Sendable {
	let id: String
	let title: String
	let scope: PaletteScope
	let shortcut: String?
	let keywords: String
	let kind: PaletteActionKind
}

enum PaletteRowKind: Equatable, Sendable {
	case openNote(String)
	case openPage(SpaceTab)
	case runAction(PaletteAction)
	case createNote(String)
}

struct PaletteRow: Identifiable, Equatable, Sendable {
	let id: String
	let meta: String
	let title: String
	let subtitle: String?
	let kind: PaletteRowKind
}

enum PaletteSubmode: Equatable, Sendable {
	case root
	case promptClipURL
	case promptConnectServer
}

enum PaletteEngine {
	static func actions(
		route: Route,
		activeNote: Note?,
		cutEditing: Bool,
		sortOrder: ListSortOrder,
		appearance: AppAppearance,
		isMac: Bool,
		isConnected: Bool
	) -> [PaletteAction] {
		var list: [PaletteAction] = []

		// 1. Contextual actions
		if let note = activeNote {
			if note.isDeleted {
				list.append(
					PaletteAction(
						id: "ctx-restore",
						title: "restore",
						scope: .context,
						shortcut: "r",
						keywords: "undelete trash recover",
						kind: .restoreNote(note.id)
					)
				)
			} else {
				if note.space == .cut {
					list.append(
						PaletteAction(
							id: "ctx-cut-read",
							title: note.isRead ? "mark unread" : "mark read",
							scope: .context,
							shortcut: "u",
							keywords: "read unread cut archive done",
							kind: .toggleRead(note.id)
						)
					)
					list.append(
						PaletteAction(
							id: "ctx-cut-mode",
							title: cutEditing ? "read mode" : "edit markdown",
							scope: .context,
							shortcut: "⌘⇧e",
							keywords: "cut markdown reader edit",
							kind: .toggleCutEditing
						)
					)
				}

				if note.space != .cut || cutEditing {
					list.append(
						PaletteAction(
							id: "ctx-rename",
							title: "rename",
							scope: .context,
							shortcut: "r",
							keywords: "title edit name",
							kind: .renameNote
						)
					)
				}

				list.append(
					PaletteAction(
						id: "ctx-history",
						title: "history",
						scope: .context,
						shortcut: "⌘⇧h",
						keywords: "revisions snapshots diff undo",
						kind: .openHistory
					)
				)
				list.append(
					PaletteAction(
						id: "ctx-delete-note",
						title: "delete note",
						scope: .context,
						shortcut: nil,
						keywords: "trash remove",
						kind: .deleteNote(note.id)
					)
				)
			}
		} else if case .list(let space) = route, space != .trash {
			list.append(
				PaletteAction(
					id: "ctx-sort",
					title: "sort: \(space.sortLabel(for: sortOrder))",
					scope: .context,
					shortcut: "g",
					keywords: "order newest oldest alpha",
					kind: .cycleSort(space)
				)
			)
		}

		// 2. Global actions
		list.append(
			PaletteAction(
				id: "glob-new-note",
				title: "new note",
				scope: .global,
				shortcut: "⌘n",
				keywords: "create write blank",
				kind: .newNote
			)
		)
		list.append(
			PaletteAction(
				id: "glob-journal",
				title: "today journal",
				scope: .global,
				shortcut: "⌘j",
				keywords: "daily log entry today",
				kind: .todayJournal
			)
		)
		list.append(
			PaletteAction(
				id: "glob-clip",
				title: "clip url",
				scope: .global,
				shortcut: nil,
				keywords: "cut save article web clipper",
				kind: .promptClipURL
			)
		)
		list.append(
			PaletteAction(
				id: "glob-trash",
				title: "trash",
				scope: .global,
				shortcut: nil,
				keywords: "deleted notes restore bin",
				kind: .openTrash
			)
		)
		list.append(
			PaletteAction(
				id: "glob-theme",
				title: "theme: \(appearance.paletteLabel)",
				scope: .global,
				shortcut: nil,
				keywords: "theme appearance auto system light dark mode eink",
				kind: .cycleAppearance
			)
		)
		list.append(
			PaletteAction(
				id: "glob-connect",
				title: isConnected ? "server settings" : "connect server",
				scope: isConnected ? .searchOnly : .global,
				shortcut: nil,
				keywords: "sync token api url auth login",
				kind: .promptConnectServer
			)
		)
		if isConnected {
			list.append(
				PaletteAction(
					id: "glob-sync",
					title: "sync now",
					scope: .searchOnly,
					shortcut: nil,
					keywords: "refresh pull push",
					kind: .syncNow
				)
			)
		}
		if isMac {
			list.append(
				PaletteAction(
					id: "mac-keys",
					title: "keys",
					scope: .searchOnly,
					shortcut: "?",
					keywords: "shortcuts help keyboard",
					kind: .openKeys
				)
			)
		}

		return list
	}

	static func buildRows(
		query: String,
		liveNotes: [NoteSummary],
		ftsMatches: [NoteSearchMatch],
		recentNoteIDs: [String],
		actions: [PaletteAction],
		isMac: Bool
	) -> [PaletteRow] {
		let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

		if trimmed.isEmpty {
			let liveByID = Dictionary(uniqueKeysWithValues: liveNotes.map { ($0.id, $0) })
			var ordered: [NoteSummary] = []
			var seen = Set<String>()
			for id in recentNoteIDs {
				if let note = liveByID[id] {
					ordered.append(note)
					seen.insert(id)
				}
			}
			for note in liveNotes where !seen.contains(note.id) {
				ordered.append(note)
			}
			let capped = Array(ordered.prefix(isMac ? 6 : 5))
			var rows = capped.map { note in
				let meta: String = switch note.space {
				case .journal: "journal"
				case .cut: "cut"
				case .note: LichenDate.compactRelativeLabel(from: note.updatedAt)
				}
				return PaletteRow(
					id: "note-\(note.id)",
					meta: meta,
					title: note.displayTitle,
					subtitle: isMac ? note.author?.lowercased() : nil,
					kind: .openNote(note.id)
				)
			}
			if isMac {
				let visibleActions = actions.filter { $0.scope == .context || $0.scope == .global }
				for action in visibleActions {
					rows.append(
						PaletteRow(
							id: "act-\(action.id)",
							meta: action.shortcut ?? (action.scope == .context ? "action" : ""),
							title: action.title,
							subtitle: nil,
							kind: .runAction(action)
						)
					)
				}
			}
			return rows
		}

		var exactTitleMatch = false
		let query = SearchRank.Query(trimmed)
		let ftsByID = Dictionary(uniqueKeysWithValues: ftsMatches.map { ($0.noteID, $0) })

		var notes: [(rank: SearchRank, note: NoteSummary, snippet: String?)] = []
		for note in liveNotes {
			let titleRank = SearchRank.title(query: query, text: note.title)
			if titleRank == .exact {
				exactTitleMatch = true
			}
			let ftsHit = ftsByID[note.id]
			let bestRank = [titleRank, SearchRank.title(query: query, text: note.slug)].compactMap(\.self).min()
			func authorHit() -> Bool { note.author.flatMap { SearchRank.title(query: query, text: $0) } != nil }
			guard let rank = bestRank ?? (ftsHit != nil || authorHit() ? .body : nil) else { continue }
			let snippet: String? = if let ftsHit, !ftsHit.snippet.isEmpty {
				ftsHit.snippet.replacingOccurrences(of: "\n", with: " ")
			} else {
				note.author?.lowercased()
			}
			notes.append((rank, note, snippet))
		}
		notes.sort { ($0.rank.rawValue, $1.note.updatedAt) < ($1.rank.rawValue, $0.note.updatedAt) }

		// Notes, pages, and actions share one ranking; ties keep that order (notes newest first).
		var ranked: [(rank: SearchRank, row: PaletteRow)] = notes.prefix(20).map { entry in
			let meta = entry.note.space == .note
				? LichenDate.compactRelativeLabel(from: entry.note.updatedAt)
				: entry.note.space.rawValue
			return (entry.rank, PaletteRow(
				id: "note-\(entry.note.id)",
				meta: meta,
				title: entry.note.displayTitle,
				subtitle: entry.snippet,
				kind: .openNote(entry.note.id)
			))
		}

		// Trash is offered once, as the global `trash` action.
		for tab in SpaceTab.allCases where tab != .trash {
			if let rank = SearchRank.title(query: query, text: tab.pageTitle) {
				ranked.append((rank, PaletteRow(id: "page-\(tab.rawValue)", meta: "page", title: tab.pageTitle, subtitle: nil, kind: .openPage(tab))))
			}
		}

		for action in actions {
			let keywordHit = SearchRank.title(query: query, text: action.keywords).map { $0 <= .wordPrefix } ?? false
			guard let rank = SearchRank.title(query: query, text: action.title) ?? (keywordHit ? .body : nil) else { continue }
			let meta: String = if isMac {
				action.shortcut ?? (action.scope == .context ? "here" : "action")
			} else {
				""
			}
			ranked.append((rank, PaletteRow(id: "act-\(action.id)", meta: meta, title: action.title, subtitle: nil, kind: .runAction(action))))
		}

		var rows = ranked.enumerated()
			.sorted { ($0.element.rank.rawValue, $0.offset) < ($1.element.rank.rawValue, $1.offset) }
			.map(\.element.row)

		if !exactTitleMatch {
			rows.append(
				PaletteRow(
					id: "create-new",
					meta: "new note",
					title: trimmed,
					subtitle: nil,
					kind: .createNote(trimmed)
				)
			)
		}

		return rows
	}

	/// Returns the remaining inline autocomplete suffix when a live note's title starts with `query`.
	static func autocompleteSuffix(query: String, liveNotes: [NoteSummary]) -> String {
		guard !query.isEmpty, !query.hasPrefix(" ") else { return "" }
		let lower = query.lowercased()
		guard let match = liveNotes.first(where: {
			let t = $0.title.lowercased()
			return t.hasPrefix(lower) && $0.title.count > query.count
		}) else {
			return ""
		}
		return String(match.title.dropFirst(query.count))
	}
}
