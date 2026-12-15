import Foundation
import LichenCore
import LichenShared
import Observation
import OSLog
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct PendingClipRow: Identifiable, Equatable, Sendable {
	let id: String
	let url: String
	let hostLabel: String
	var failedMessage: String?
}

struct EmptySpaceAction: Identifiable, Equatable, Sendable {
	let id: String
	let title: String
}

enum EditorFocusTarget: Equatable, Sendable {
	case title
	case bodyStart
	case bodyEnd
	case bodyNewLine
}

struct EditorFocusPulse: Equatable, Sendable {
	let id: UUID = UUID()
	let target: EditorFocusTarget
}

extension EnvironmentValues {
	/// Text fields call this when they take focus (see `AppModel.focusRequestHandled`).
	@Entry var focusRequestHandled: () -> Void = {}
}

struct ScrollPulse: Equatable, Sendable {
	let id: UUID = UUID()
	let deltaY: CGFloat
}

struct PreloadedStore: Sendable {
	let database: LichenDatabase
	let databaseInitError: String?
	let liveNotes: [NoteSummary]
	let trashedNotes: [NoteSummary]

	nonisolated static func loadOnDisk() -> PreloadedStore {
		let resolvedDB: LichenDatabase
		var initError: String?
		do {
			resolvedDB = try LichenDatabase.openOnDisk()
		} catch {
			initError = error.localizedDescription
			do {
				resolvedDB = try LichenDatabase.inMemory()
			} catch {
				fatalError("Unable to initialize fallback in-memory LichenDatabase: \(error)")
			}
		}
		return PreloadedStore(database: resolvedDB, databaseInitError: initError)
	}

	nonisolated init(database: LichenDatabase, databaseInitError: String? = nil) {
		self.database = database
		self.databaseInitError = databaseInitError
		self.liveNotes = (try? database.fetchNoteSummaries()) ?? []
		self.trashedNotes = (try? database.fetchTrashedNoteSummaries()) ?? []
	}
}

@Observable
final class AppModel {
	private static let logger = Logger(subsystem: LichenIdentifiers.bundleID, category: "app-model")
	private static let appearanceDefaultsKey = "lichen.appearance"
	private static let hasCredentialsHintKey = "lichen.hasStoredCredentials"

	// Core dependencies
	let database: LichenDatabase
	let keychain: KeychainStore
	let syncEngine: SyncEngine
	let noteSessions: NoteSessionLog?
	private let extractArticle: ArticleExtractor

	// Lightweight cached list summaries (never pulls full Cut/note bodies on reload)
	private(set) var allLiveNotes: [NoteSummary] = []
	private(set) var notesList: [NoteSummary] = []
	private(set) var journalList: [NoteSummary] = []
	private(set) var cutsList: [NoteSummary] = []
	private(set) var trashList: [NoteSummary] = []

	// Precomputed relative time labels keyed by note ID so list rows never re-parse ISO8601 per render.
	private(set) var noteRelativeTimeLabels: [String: String] = [:]

	// Navigation & per-space state
	private(set) var navStack: [Route] = [.list(.note)]
	private(set) var navIndex: Int = 0
	private(set) var cursorIDs: [SpaceTab: String] = [:]
	private(set) var sortOrders: [SpaceTab: ListSortOrder] = [
		.note: .desc,
		.journal: .desc,
		.cut: .desc,
		.trash: .desc,
	]
	private(set) var recentNoteIDs: [String] = []

	// Active document & editor state (dirty-buffer protected)
	private(set) var activeNote: Note?
	private(set) var cutEditing: Bool = false
	var editorTitle: String = ""
	var editorBody: String = ""
	private var isTitleDirty: Bool = false
	private(set) var isBufferDirty: Bool = false
	private var lazyJournalStub: Note?
	private var recentlyDeletedIDs: [String] = []

	// Overlays & status
	var paletteOpen: Bool = false
	var paletteQuery: String = "" {
		didSet { if paletteQuery != oldValue { paletteCursorIndex = 0 } }
	}
	var paletteSubmode: PaletteSubmode = .root
	var palettePromptValue: String = ""
	var paletteServerURLValue: String = LichenIdentifiers.defaultBaseURL.absoluteString
	var paletteServerTokenValue: String = ""
	private(set) var paletteCursorIndex: Int = 0
	private(set) var paletteRows: [PaletteRow] = []
	private(set) var pendingClips: [PendingClipRow] = []
	var paletteErrorMessage: String?

	var isClippingURL: Bool {
		pendingClips.contains { $0.failedMessage == nil }
	}

	var historyOpen: Bool = false
	private(set) var historyRevisions: [NoteRevision] = []
	var selectedRevisionIndex: Int = 0

	var keysSheetOpen: Bool = false
	private(set) var syncStatus: SyncStatus = .nominal
	private(set) var databaseInitError: String?
	private(set) var isConnected: Bool = false
	var appearance: AppAppearance

	// Imperative editor pulses
	private(set) var focusPulse: EditorFocusPulse?
	private(set) var scrollPulse: ScrollPulse?
	private(set) var editorReloadNonce: Int = 0

	private var api: LichenAPI?
	private var credentialsDeferred: Bool = false
	private var isLoadingCredentials: Bool = false
	private var credentialsEpoch: Int = 0
	private var pollTask: Task<Void, Never>?
	private var saveDebounceTask: Task<Void, Never>?
	private var titleDebounceTask: Task<Void, Never>?
	private var pendingClipMutation: (url: String, id: String)?

	var currentRoute: Route {
		navStack.indices.contains(navIndex) ? navStack[navIndex] : .list(.note)
	}

	var activeSpace: SpaceTab {
		switch currentRoute {
		case .list(let s):
			return s
		case .note(_, let fromTrash):
			if fromTrash { return .trash }
			switch activeNote?.space {
			case .journal: return .journal
			case .cut: return .cut
			default: return .note
			}
		}
	}

	var topRightIndicator: String? {
		if databaseInitError != nil {
			return "db error"
		}
		return syncStatus.indicatorText
	}

	init(
		database: LichenDatabase? = nil,
		preloaded: PreloadedStore? = nil,
		keychain: KeychainStore = .shared,
		api: LichenAPI? = nil,
		deferCredentialsLoad: Bool = false,
		extractArticle: @escaping ArticleExtractor = { url in try await WebArticleExtractor.extract(from: url) },
		noteSessions: NoteSessionLog? = nil
	) {
		let store = preloaded ?? database.map { PreloadedStore(database: $0) } ?? .loadOnDisk()
		if let initError = store.databaseInitError {
			Self.logger.fault("Failed to open on-disk Lichen database: \(initError, privacy: .public)")
		}
		self.database = store.database
		self.databaseInitError = store.databaseInitError
		self.keychain = keychain
		self.extractArticle = extractArticle
		self.syncEngine = SyncEngine(database: store.database, extractArticle: extractArticle)
		self.noteSessions = noteSessions

		let savedAppearance = UserDefaults.standard.string(forKey: Self.appearanceDefaultsKey)
			.flatMap(AppAppearance.init(rawValue:)) ?? .system
		self.appearance = savedAppearance

		self.allLiveNotes = store.liveNotes
		self.trashList = store.trashedNotes
		rebuildSortedNoteLists()
		rebuildRelativeTimeLabels()

		if let api {
			self.api = api
			self.isConnected = true
			Task { await syncEngine.configure(api: api) }
		} else if deferCredentialsLoad {
			self.isConnected = UserDefaults.standard.bool(forKey: Self.hasCredentialsHintKey)
			self.credentialsDeferred = true
		} else {
			loadStoredCredentials()
		}
	}

	private static var isMacPlatform: Bool {
		#if os(macOS)
		true
		#else
		false
		#endif
	}

	private static func withWebScheme(_ address: String) -> String {
		address.hasPrefix("http://") || address.hasPrefix("https://") ? address : "https://\(address)"
	}

	// MARK: - Lifecycle & Sync

	/// Called at launch and on every return to the foreground.
	func onSceneActive() {
		#if os(iOS)
		noteSessions?.isWindowActive = true
		#endif
		rebuildRelativeTimeLabels()
		startForegroundPolling()
		if credentialsDeferred {
			loadDeferredCredentialsAndSync()
			return
		}
		Task { await syncNow() }
	}

	private func loadDeferredCredentialsAndSync() {
		guard !isLoadingCredentials else { return }
		isLoadingCredentials = true
		let epoch = credentialsEpoch
		let store = keychain
		Task {
			let outcome = await Self.readCredentialsOffMain(from: store)
			self.isLoadingCredentials = false
			if self.credentialsEpoch == epoch {
				switch outcome {
				case .success:
					self.credentialsDeferred = false
				case .failure:
					// Keep deferred flag set so a later foreground activation can retry transient Keychain errors.
					self.credentialsDeferred = true
				}
				let client = self.applyLoadedCredentials(outcome)
				if let client {
					await self.syncEngine.configure(api: client)
				}
			}
			await self.syncNow()
		}
	}

	func onSceneInactive() {
		#if os(iOS)
		noteSessions?.isWindowActive = false
		#endif
		flushActiveBufferIfDirty()
		pollTask?.cancel()
		pollTask = nil
		syncBeforeSuspension()
	}

	/// iOS suspends the app moments after it leaves the screen, often before the debounced sync fires.
	/// Hold it awake for one sync, so an edit never waits for the next launch to reach the server.
	private func syncBeforeSuspension() {
		#if os(iOS)
		guard backgroundSync == .invalid else { return }
		let task = UIApplication.shared.beginBackgroundTask { [weak self] in
			self?.endBackgroundSync()
		}
		backgroundSync = task
		Task {
			await syncNow()
			// A sync already under way returns at once and sends this edit on its next round: wait for it.
			while await syncEngine.isSyncing {
				try? await Task.sleep(for: .milliseconds(200))
			}
			if let api, let sessions = noteSessions?.recent() {
				try? await api.putNoteSessions(sessions)
			}
			if backgroundSync == task {
				endBackgroundSync()
			}
		}
		#endif
	}

	#if os(iOS)
	@ObservationIgnored private var backgroundSync = UIBackgroundTaskIdentifier.invalid

	private func endBackgroundSync() {
		UIApplication.shared.endBackgroundTask(backgroundSync)
		backgroundSync = .invalid
	}
	#endif

	private func startForegroundPolling() {
		pollTask?.cancel()
		pollTask = Task {
			while !Task.isCancelled {
				try? await Task.sleep(for: .seconds(45))
				guard !Task.isCancelled else { break }
				self.rebuildRelativeTimeLabels()
				await self.syncNow()
			}
		}
	}

	@concurrent
	private static func readCredentialsOffMain(from keychain: KeychainStore) async -> Result<LichenCredentials?, Error> {
		do {
			return .success(try keychain.loadCredentials())
		} catch {
			return .failure(error)
		}
	}

	@discardableResult
	private func applyLoadedCredentials(_ result: Result<LichenCredentials?, Error>) -> LichenAPI? {
		switch result {
		case .success(let creds):
			if let creds {
				let client = LichenAPI(credentials: creds)
				self.api = client
				self.isConnected = true
				self.paletteServerURLValue = creds.baseURL.absoluteString
				UserDefaults.standard.set(true, forKey: Self.hasCredentialsHintKey)
				return client
			} else {
				self.api = nil
				self.isConnected = false
				UserDefaults.standard.set(false, forKey: Self.hasCredentialsHintKey)
				return nil
			}
		case .failure(let error):
			Self.logger.error("Keychain read failed: \(error.localizedDescription, privacy: .public)")
			self.api = nil
			self.isConnected = false
			return nil
		}
	}

	private func loadStoredCredentials() {
		let client: LichenAPI?
		do {
			client = applyLoadedCredentials(.success(try keychain.loadCredentials()))
		} catch {
			client = applyLoadedCredentials(.failure(error))
		}
		if let client {
			Task { await syncEngine.configure(api: client) }
		}
	}

	/// An empty `token` keeps the saved one, but only for the same server.
	func saveServerConnection(urlString: String, token: String) {
		let url = URL(string: Self.withWebScheme(urlString.trimmingCharacters(in: .whitespacesAndNewlines)))
		let typedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
		let savedToken = api.flatMap { $0.credentials.baseURL.host == url?.host ? $0.credentials.token : nil }
		let tokenToSave = typedToken.isEmpty ? (savedToken ?? "") : typedToken
		guard let url, !tokenToSave.isEmpty else {
			paletteErrorMessage = "enter both server url and bearer token"
			return
		}
		do {
			let creds = LichenCredentials(baseURL: url, token: tokenToSave)
			try keychain.saveCredentials(creds)
			credentialsEpoch += 1
			credentialsDeferred = false
			UserDefaults.standard.set(true, forKey: Self.hasCredentialsHintKey)
			let client = LichenAPI(credentials: creds)
			self.api = client
			self.isConnected = true
			self.paletteErrorMessage = nil
			self.paletteServerTokenValue = ""
			closePalette()
			Task {
				await syncEngine.configure(api: client)
				await syncNow()
			}
		} catch {
			paletteErrorMessage = error.localizedDescription.lowercased()
		}
	}

	func syncNow() async {
		let dirtyID = (isBufferDirty || isTitleDirty) ? activeNote?.id : nil
		await syncEngine.setOpenDirtyNote(id: dirtyID)
		let outcome = await syncEngine.syncNow()
		handleSyncOutcome(outcome)
	}

	private func handleSyncOutcome(_ outcome: SyncOutcome) {
		syncStatus = outcome.status
		if outcome.didChangeData {
			reloadLocalData()
			refreshActiveSelectionAfterSync()
		}
	}

	// MARK: - Local Data Reload & Cached Sorting

	func reloadLocalData() {
		do {
			allLiveNotes = try database.fetchNoteSummaries()
			trashList = try database.fetchTrashedNoteSummaries()
			rebuildSortedNoteLists()
			rebuildRelativeTimeLabels()
		} catch {
			Self.logger.error("Failed reloading GRDB data: \(error.localizedDescription, privacy: .public)")
		}
	}

	/// Also run on each foreground tick, so an idle list's "4m" keeps counting. A tick where no label
	/// rolled over assigns an equal dictionary, which redraws nothing.
	func rebuildRelativeTimeLabels(now: Date = Date()) {
		var noteLabels: [String: String] = Dictionary(minimumCapacity: allLiveNotes.count + trashList.count)
		for note in allLiveNotes {
			noteLabels[note.id] = LichenDate.compactRelativeLabel(from: note.updatedAt, now: now)
		}
		for note in trashList {
			noteLabels[note.id] = LichenDate.compactRelativeLabel(from: note.deletedAt ?? note.updatedAt, now: now)
		}
		noteRelativeTimeLabels = noteLabels
	}

	private func rebuildSortedNoteLists() {
		let bySpace = Dictionary(grouping: allLiveNotes, by: \.space)
		notesList = sortNotes(bySpace[.note] ?? [], order: sortOrders[.note] ?? .desc, bySlug: false)
		journalList = sortNotes(bySpace[.journal] ?? [], order: sortOrders[.journal] ?? .desc, bySlug: true)
		cutsList = sortNotes(bySpace[.cut] ?? [], order: sortOrders[.cut] ?? .desc, bySlug: false)
	}

	/// `input` arrives newest edit first (the order `fetchNoteSummaries` returns), so that order needs no sort.
	private func sortNotes(_ input: [NoteSummary], order: ListSortOrder, bySlug: Bool) -> [NoteSummary] {
		switch order {
		case .desc:
			bySlug ? input.sorted { $0.slug > $1.slug } : input
		case .asc:
			bySlug ? input.sorted { $0.slug < $1.slug } : input.reversed()
		case .alpha:
			input.sorted { $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending }
		}
	}

	private func refreshActiveSelectionAfterSync() {
		guard case .note(let id, _) = currentRoute else { return }
		do {
			guard let refreshed = try database.fetchNote(id: id) else {
				// Note was permanently purged remotely while open (ignore if it's an unsaved lazy journal stub).
				if lazyJournalStub?.id != id {
					activeNote = nil
					isBufferDirty = false
					isTitleDirty = false
					exitToSpaceList()
				}
				return
			}
			// Never clobber activeNote or editor text while the user has unsaved edits.
			guard !isBufferDirty && !isTitleDirty else { return }
			activeNote = refreshed
			if editorTitle != refreshed.title { editorTitle = refreshed.title }
			if editorBody != refreshed.body {
				editorBody = refreshed.body
				editorReloadNonce += 1
			}
		} catch {
			Self.logger.error("Failed refreshing active note after sync: \(error.localizedDescription, privacy: .public)")
		}
	}

	// MARK: - Navigation & Cursor Memory

	func navigate(to route: Route) {
		flushActiveBufferIfDirty()
		if currentRoute == route {
			syncActiveEntities(for: route)
			return
		}
		if navIndex < navStack.count - 1 {
			navStack.removeSubrange((navIndex + 1)...)
		}
		navStack.append(route)
		navIndex = navStack.count - 1
		historyOpen = false
		cutEditing = false
		syncActiveEntities(for: route)
	}

	func navigateBack() {
		flushActiveBufferIfDirty()
		guard navIndex > 0 else { return }
		navIndex -= 1
		historyOpen = false
		cutEditing = false
		syncActiveEntities(for: currentRoute)
	}

	func navigateForward() {
		flushActiveBufferIfDirty()
		guard navIndex < navStack.count - 1 else { return }
		navIndex += 1
		historyOpen = false
		cutEditing = false
		syncActiveEntities(for: currentRoute)
	}

	func exitToSpaceList() {
		let targetSpace = activeSpace
		let listRoute = Route.list(targetSpace)
		if navIndex > 0, navStack[navIndex - 1] == listRoute {
			navigateBack()
		} else {
			navigate(to: listRoute)
		}
	}

	private func syncActiveEntities(for route: Route) {
		defer { noteSessions?.show(activeNote) }
		activeNote = nil
		isBufferDirty = false
		isTitleDirty = false
		recentlyDeletedIDs = [] // ⌘Z on a list only undoes deletes made there
		focusPulse = nil // one-shot: a newly mounted editor must not replay an old pulse
		Task { await syncEngine.setOpenDirtyNote(id: nil) }

		guard case .note(let id, let fromTrash) = route else { return }
		do {
			if let note = try database.fetchNote(id: id) {
				activeNote = note
				editorTitle = note.title
				editorBody = note.body
				editorReloadNonce += 1
				let spaceKey: SpaceTab = fromTrash ? .trash : (SpaceTab(rawValue: note.space.rawValue) ?? .note)
				cursorIDs[spaceKey] = note.id
				if !note.isDeleted {
					recordRecent(noteID: note.id)
				}
			} else if let stub = lazyJournalStub, stub.id == id {
				activeNote = stub
				editorTitle = stub.title
				editorBody = stub.body
				editorReloadNonce += 1
			}
		} catch {
			Self.logger.error("Failed loading note \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
		}
	}

	private func recordRecent(noteID: String) {
		recentNoteIDs.removeAll { $0 == noteID }
		recentNoteIDs.insert(noteID, at: 0)
		if recentNoteIDs.count > 12 {
			recentNoteIDs.removeLast(recentNoteIDs.count - 12)
		}
	}

	func listItemIDs(for space: SpaceTab) -> [String] {
		let itemIDs: [String] = switch space {
		case .note: notesList.map(\.id)
		case .journal: journalList.map(\.id)
		case .cut: pendingClips.map { "clip:\($0.id)" } + cutsList.map(\.id)
		case .trash: trashList.map(\.id)
		}
		if itemIDs.isEmpty {
			return emptyActions(for: space).map(\.id)
		}
		return itemIDs
	}

	func emptyActions(for space: SpaceTab) -> [EmptySpaceAction] {
		switch space {
		case .note:
			if isConnected {
				return [EmptySpaceAction(id: "empty:new-note", title: "new note")]
			}
			return [
				EmptySpaceAction(id: "empty:new-note", title: "new note"),
				EmptySpaceAction(id: "empty:connect", title: "connect server"),
			]
		case .journal:
			return [EmptySpaceAction(id: "empty:today-journal", title: "today journal")]
		case .cut:
			if isConnected {
				return [EmptySpaceAction(id: "empty:clip-url", title: "clip url")]
			}
			return [
				EmptySpaceAction(id: "empty:connect", title: "connect server"),
				EmptySpaceAction(id: "empty:clip-url", title: "clip url"),
			]
		case .trash:
			return []
		}
	}

	func runEmptyAction(id: String) {
		switch id {
		case "empty:new-note":
			createNewNote()
		case "empty:today-journal":
			openOrCreateTodayJournal()
		case "empty:clip-url":
			openClipPrompt()
		case "empty:connect":
			openConnectPrompt()
		default:
			break
		}
	}

	func openClipPrompt() {
		flushActiveBufferIfDirty()
		paletteQuery = ""
		paletteSubmode = .promptClipURL
		palettePromptValue = clipboardHTTPURL() ?? ""
		paletteErrorMessage = nil
		pendingClipMutation = nil
		paletteOpen = true
	}

	func openConnectPrompt() {
		flushActiveBufferIfDirty()
		paletteQuery = ""
		paletteSubmode = .promptConnectServer
		paletteErrorMessage = nil
		paletteOpen = true
	}

	private func clipboardHTTPURL() -> String? {
		let raw: String?
		#if os(macOS)
		raw = NSPasteboard.general.string(forType: .string)
		#else
		raw = UIPasteboard.general.string
		#endif
		guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
			  !trimmed.isEmpty,
			  !trimmed.contains("\n"),
			  let url = URL(string: trimmed),
			  let scheme = url.scheme?.lowercased(),
			  (scheme == "http" || scheme == "https"),
			  url.host() != nil
		else {
			return nil
		}
		return trimmed
	}

	func resolvedCursorID(for space: SpaceTab) -> String? {
		let ids = listItemIDs(for: space)
		guard !ids.isEmpty else { return nil }
		if let saved = cursorIDs[space], ids.contains(saved) {
			return saved
		}
		return ids.first
	}

	func moveListCursor(delta: Int) {
		guard case .list(let space) = currentRoute else { return }
		let ids = listItemIDs(for: space)
		guard !ids.isEmpty else { return }
		let currentIdx = resolvedCursorID(for: space).flatMap { ids.firstIndex(of: $0) } ?? 0
		let nextIdx = max(0, min(ids.count - 1, currentIdx + delta))
		cursorIDs[space] = ids[nextIdx]
	}

	func openCursorItem() {
		guard case .list(let space) = currentRoute, let id = resolvedCursorID(for: space) else { return }
		if id.hasPrefix("empty:") {
			runEmptyAction(id: id)
			return
		}
		if id.hasPrefix("clip:") {
			let clipID = String(id.dropFirst("clip:".count))
			retryPendingClip(id: clipID)
			return
		}
		navigate(to: .note(id, fromTrash: space == .trash))
	}

	func restoreCursorTrashedNote() {
		guard case .list(.trash) = currentRoute,
			  let id = resolvedCursorID(for: .trash),
			  !id.hasPrefix("empty:")
		else { return }
		moveCursorOff(id, in: .trash)
		do {
			try restoreInPlace(id)
		} catch {
			Self.logger.error("Failed restoring note: \(error.localizedDescription, privacy: .public)")
		}
	}

	func toggleCursorCutRead() {
		guard case .list(.cut) = currentRoute,
			  let id = resolvedCursorID(for: .cut),
			  !id.hasPrefix("empty:"),
			  !id.hasPrefix("clip:")
		else { return }
		toggleNoteRead(id: id)
	}

	func deleteCursorItem() {
		guard case .list(let space) = currentRoute, space != .trash,
			  let id = resolvedCursorID(for: space),
			  !id.hasPrefix("empty:"),
			  !id.hasPrefix("clip:")
		else { return }
		moveCursorOff(id, in: space)
		deleteNote(id: id)
	}

	/// Moves the list cursor to the next row (or the previous one at the end) before `id` leaves the list.
	private func moveCursorOff(_ id: String, in space: SpaceTab) {
		let ids = listItemIDs(for: space)
		guard let index = ids.firstIndex(of: id) else { return }
		cursorIDs[space] = ids.indices.contains(index + 1) ? ids[index + 1] : (index > 0 ? ids[index - 1] : nil)
	}

	var canUndoDelete: Bool {
		!recentlyDeletedIDs.isEmpty
	}

	/// Restores the latest delete without leaving the list.
	func undoLastDelete() {
		do {
			while let id = recentlyDeletedIDs.popLast() {
				// Skip notes restored or purged since.
				guard try database.fetchNote(id: id)?.isDeleted == true, let restored = try restoreInPlace(id) else {
					continue
				}
				cursorIDs[SpaceTab(rawValue: restored.space.rawValue) ?? .note] = restored.id
				return
			}
		} catch {
			Self.logger.error("Failed undoing delete: \(error.localizedDescription, privacy: .public)")
		}
	}

	func setNoteRead(id: String, read: Bool) {
		do {
			guard var note = try database.fetchNote(id: id), !note.isDeleted else { return }
			guard note.isRead != read else { return }
			let nextReadAt: String? = read ? LichenDate.iso8601Now() : nil
			note.readAt = nextReadAt
			if activeNote?.id == id { activeNote = note }
			try database.saveLocalNote(note, patch: NotePatch(id: id, readAt: .some(nextReadAt)))
			reloadLocalData()
			scheduleBackgroundSync()
		} catch {
			Self.logger.error("Failed updating read state: \(error.localizedDescription, privacy: .public)")
		}
	}

	func toggleNoteRead(id: String) {
		let currentlyRead = (activeNote?.id == id ? activeNote?.isRead : nil)
			?? cutsList.first(where: { $0.id == id })?.isRead
			?? (try? database.fetchNote(id: id)?.isRead)
			?? false
		setNoteRead(id: id, read: !currentlyRead)
	}

	func cycleSort(for space: SpaceTab) {
		guard space != .trash else { return }
		let current = sortOrders[space] ?? .desc
		sortOrders[space] = current.next(allowsAlpha: space.allowsAlphaSort)
		rebuildSortedNoteLists()
	}

	// MARK: - Note Creation & Editing

	func createNewNote(initialTitle: String = "", focus: EditorFocusTarget? = nil) {
		let id = ULID.generate()
		let slug = Slugifier.slugify(initialTitle.isEmpty ? "untitled" : initialTitle)
		let note = Note(id: id, slug: slug, space: .note, title: initialTitle, body: "")
		do {
			try database.saveLocalNote(
				note,
				patch: NotePatch(id: id, space: .note, slug: slug, title: initialTitle, body: "")
			)
			reloadLocalData()
			navigate(to: .note(id, fromTrash: false))
			requestFocus(focus ?? (initialTitle.isEmpty && Self.isMacPlatform ? .title : .bodyEnd))
			scheduleBackgroundSync()
		} catch {
			Self.logger.error("Failed creating note: \(error.localizedDescription, privacy: .public)")
		}
	}

	func openOrCreateTodayJournal(focusBody: Bool = true) {
		flushActiveBufferIfDirty()
		let today = LichenDate.localDayString()
		let id = "journal:\(today)"
		do {
			if let existing = try database.fetchNote(id: id) {
				lazyJournalStub = nil
				if existing.isDeleted {
					_ = try database.restoreLocalNote(id: existing.id)
					reloadLocalData()
					scheduleBackgroundSync()
				}
				navigate(to: .note(existing.id, fromTrash: false))
			} else {
				// Lazily initialized in memory; first keystroke persists to GRDB (no empty stubs).
				lazyJournalStub = Note(id: id, slug: today, space: .journal, title: today, body: "")
				navigate(to: .note(id, fromTrash: false))
			}
		} catch {
			Self.logger.error("Failed opening today's journal: \(error.localizedDescription, privacy: .public)")
		}
		if focusBody {
			requestFocus(.bodyEnd)
		}
	}

	func updateEditorTitle(_ newTitle: String) {
		let clean = newTitle.replacingOccurrences(of: "\n", with: " ")
		guard clean != editorTitle, var note = activeNote, !note.isDeleted else { return }
		noteSessions?.recordEdit(from: editorTitle, to: clean)
		editorTitle = clean
		note.title = clean
		note.updatedAt = LichenDate.iso8601Now()
		activeNote = note
		isTitleDirty = true
		Task { await syncEngine.setOpenDirtyNote(id: note.id) }

		titleDebounceTask?.cancel()
		titleDebounceTask = Task {
			try? await Task.sleep(for: .milliseconds(250))
			guard !Task.isCancelled else { return }
			self.flushActiveBufferIfDirty()
		}
	}

	func updateEditorBody(_ newBody: String) {
		guard newBody != editorBody, activeNote != nil, activeNote?.isDeleted == false else { return }
		noteSessions?.recordEdit(from: editorBody, to: newBody)
		editorBody = newBody
		isBufferDirty = true
		Task { await syncEngine.setOpenDirtyNote(id: activeNote?.id) }

		saveDebounceTask?.cancel()
		saveDebounceTask = Task {
			try? await Task.sleep(for: .milliseconds(350))
			guard !Task.isCancelled else { return }
			self.flushActiveBufferIfDirty()
		}
	}

	func flushActiveBufferIfDirty() {
		saveDebounceTask?.cancel()
		saveDebounceTask = nil
		titleDebounceTask?.cancel()
		titleDebounceTask = nil
		guard (isBufferDirty || isTitleDirty), var note = activeNote, !note.isDeleted else { return }

		let flushedBody = isBufferDirty
		let flushedTitle = isTitleDirty
		let bodyToSave = editorBody

		note.title = editorTitle
		note.body = bodyToSave
		note.updatedAt = LichenDate.iso8601Now()
		// A date-shaped slug would take that day's journal slug.
		let followedSlug = Slugifier.slug(from: note.title) ?? "untitled"
		let movesSlug = flushedTitle && note.space != .journal && !Slugifier.isISODate(followedSlug)
		if movesSlug {
			note.slug = followedSlug
		}
		activeNote = note
		isBufferDirty = false
		isTitleDirty = false
		if lazyJournalStub?.id == note.id {
			lazyJournalStub = nil
		}
		Task { await syncEngine.setOpenDirtyNote(id: nil) }

		do {
			let isNewStub = (try database.fetchNote(id: note.id)) == nil
			let patch: NotePatch = if isNewStub {
				NotePatch(id: note.id, space: note.space, slug: note.slug, title: note.title, body: bodyToSave)
			} else {
				NotePatch(
					id: note.id,
					slug: movesSlug ? note.slug : nil,
					title: flushedTitle ? note.title : nil,
					body: flushedBody ? bodyToSave : nil
				)
			}
			try database.saveLocalNote(note, patch: patch)
			reloadLocalData()
			scheduleBackgroundSync()
		} catch {
			Self.logger.error("Failed flushing editor buffer: \(error.localizedDescription, privacy: .public)")
		}
	}

	func toggleCutEditing() {
		guard activeNote?.space == .cut, activeNote?.isDeleted == false else { return }
		cutEditing.toggle()
		if cutEditing {
			requestFocus(.bodyEnd)
		}
	}

	func deleteNote(id: String) {
		do {
			try database.deleteLocalNote(id: id)
			reloadLocalData()
			if activeNote?.id == id {
				exitToSpaceList()
			}
			recentlyDeletedIDs.append(id)
			scheduleBackgroundSync()
		} catch {
			Self.logger.error("Failed deleting note: \(error.localizedDescription, privacy: .public)")
		}
	}

	func restoreNote(id: String) {
		do {
			if let restored = try restoreInPlace(id) {
				navigate(to: .note(restored.id, fromTrash: false))
			}
		} catch {
			Self.logger.error("Failed restoring note: \(error.localizedDescription, privacy: .public)")
		}
	}

	@discardableResult
	private func restoreInPlace(_ id: String) throws -> Note? {
		guard let restored = try database.restoreLocalNote(id: id) else { return nil }
		reloadLocalData()
		scheduleBackgroundSync()
		return restored
	}

	func permanentDeleteNote(id: String) {
		Task {
			do {
				// Let any in-flight create/delete for this note finish first so a 404 can never race an in-flight create.
				if try database.hasInFlightMutations(for: id) {
					await syncNow()
					if try database.hasInFlightMutations(for: id) {
						Self.logger.warning("Deferring permanent delete of \(id, privacy: .public) while mutation is still in flight")
						return
					}
				}
				let localNote = try database.fetchNote(id: id)
				let hasPending = try database.hasPendingMutations(for: id)
				let existsRemotely = (localNote?.rev ?? 0) > 0 || hasPending
				if existsRemotely {
					guard let api else {
						Self.logger.warning("Cannot permanently delete synced note \(id, privacy: .public) while signed out")
						return
					}
					do {
						try await api.permanentDeleteNote(id: id)
					} catch LichenAPIError.httpError(status: 404, _) {
						// Already absent or purged on server; safe to purge local copy.
					}
				}
				try database.purgeLocalNote(id: id)
				reloadLocalData()
				if activeNote?.id == id {
					navigate(to: .list(.trash))
				}
			} catch {
				Self.logger.error("Permanent delete failed: \(error.localizedDescription, privacy: .public)")
			}
		}
	}

	// MARK: - History & Snapshot Restore

	func openHistory() {
		flushActiveBufferIfDirty()
		guard let note = activeNote, !note.isDeleted else { return }
		historyOpen = true
		historyRevisions = (try? database.fetchCachedRevisions(for: note.id)) ?? []
		selectInitialHistoryRevision()

		guard let api else { return }
		Task {
			do {
				let res = try await api.fetchHistory(noteID: note.id)
				try database.cacheRevisions(res.revisions, for: note.id)
				let hasPending = (try? database.hasPendingMutations(for: note.id)) ?? true
				if !hasPending && !isBufferDirty && !isTitleDirty {
					try await database.applyAuthoritativeNote(res.note)
					reloadLocalData()
				}
				if activeNote?.id == note.id {
					if !hasPending && !isBufferDirty && !isTitleDirty {
						activeNote = res.note
					}
					historyRevisions = res.revisions
					selectInitialHistoryRevision()
				}
			} catch {
				Self.logger.warning("Failed fetching history: \(error.localizedDescription, privacy: .public)")
			}
		}
	}

	private func selectInitialHistoryRevision() {
		if let idx = historyRevisions.firstIndex(where: { $0.source == .conflict }) {
			selectedRevisionIndex = idx
		} else if historyRevisions.count > 1 {
			selectedRevisionIndex = 1
		} else {
			selectedRevisionIndex = 0
		}
	}

	/// Restore a historical snapshot through the normal offline-capable `/sync` outbox,
	/// requesting `snapshot_before = true` so the current body is preserved in history first.
	func restoreRevision(_ revision: NoteRevision) {
		flushActiveBufferIfDirty()
		guard var note = activeNote, !note.isDeleted, note.id == revision.noteID else { return }
		note.title = revision.title
		note.body = revision.body
		note.updatedAt = LichenDate.iso8601Now()
		do {
			try database.saveLocalNote(
				note,
				patch: NotePatch(
					id: note.id,
					title: revision.title,
					body: revision.body,
					snapshotBefore: true
				)
			)
			activeNote = note
			editorTitle = note.title
			editorBody = note.body
			editorReloadNonce += 1
			historyOpen = false
			reloadLocalData()
			scheduleBackgroundSync()
		} catch {
			Self.logger.error("Failed restoring snapshot: \(error.localizedDescription, privacy: .public)")
		}
	}

	// MARK: - Cuts (Web Clipper)

	func clipURL(_ rawURL: String, retryMutationID: String? = nil) {
		let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else { return }
		let normalized = Self.withWebScheme(trimmed)

		// Ignore duplicate in-flight submit for the exact same URL (or an already in-flight retry).
		if let retryMutationID {
			guard pendingClips.contains(where: { $0.id == retryMutationID && $0.failedMessage != nil }) else {
				return
			}
		} else if pendingClips.contains(where: { $0.url == normalized && $0.failedMessage == nil }) {
			return
		}

		// Reuse one mutation_id per prompt URL or retry so retries never create `-2` copies.
		let mutationID: String
		if let retryMutationID {
			mutationID = retryMutationID
		} else if let pending = pendingClipMutation, pending.url == normalized {
			mutationID = pending.id
		} else {
			mutationID = ULID.generate()
			pendingClipMutation = (normalized, mutationID)
		}

		guard let api else {
			guard let inbox = ClipInbox.sharedIfAvailable() else {
				paletteErrorMessage = "connect server first"
				return
			}
			do {
				_ = try inbox.enqueue(id: mutationID, url: normalized)
				pendingClipMutation = nil
				paletteErrorMessage = nil
				closePalette()
			} catch {
				Self.logger.error("Failed queuing offline clip: \(error.localizedDescription, privacy: .public)")
				paletteErrorMessage = "couldn't queue clip — connect server first"
			}
			return
		}

		guard let pageURL = URL(string: normalized) else {
			paletteErrorMessage = "not a web address"
			return
		}

		let hostLabel = LichenDate.prettyDomain(from: normalized) ?? normalized
		if let idx = pendingClips.firstIndex(where: { $0.id == mutationID }) {
			pendingClips[idx].failedMessage = nil
		} else {
			pendingClips.insert(PendingClipRow(id: mutationID, url: normalized, hostLabel: hostLabel, failedMessage: nil), at: 0)
		}

		paletteErrorMessage = nil
		closePalette()
		navigate(to: .list(.cut))
		cursorIDs[.cut] = "clip:\(mutationID)"

		Task {
			do {
				let article = try await extractArticle(pageURL)
				let note = try await api.saveCut(article, mutationID: mutationID)
				if pendingClipMutation?.id == mutationID { pendingClipMutation = nil }
				pendingClips.removeAll { $0.id == mutationID }
				guard let note else { return }
				try await database.applyAuthoritativeNote(note)
				reloadLocalData()
				cursorIDs[.cut] = note.id
			} catch {
				if let idx = pendingClips.firstIndex(where: { $0.id == mutationID }) {
					pendingClips[idx].failedMessage = error.localizedDescription.lowercased()
				}
			}
		}
	}

	func retryPendingClip(id: String) {
		guard let row = pendingClips.first(where: { $0.id == id }), row.failedMessage != nil else { return }
		clipURL(row.url, retryMutationID: row.id)
	}

	func dismissPendingClip(id: String) {
		pendingClips.removeAll { $0.id == id }
	}

	var paletteAutocompleteSuffix: String {
		PaletteEngine.autocompleteSuffix(query: paletteQuery, liveNotes: allLiveNotes)
	}

	// MARK: - Deep Links

	func handleIncomingURL(_ url: URL) {
		guard url.scheme?.lowercased() == "lichen" else { return }
		let host = (url.host() ?? "").lowercased()
		let pathSlug = url.pathComponents.filter { $0 != "/" }.first ?? ""
		switch host {
		case "notes":
			navigate(to: .list(.note))
		case "journal":
			navigate(to: .list(.journal))
		case "today":
			openOrCreateTodayJournal()
		case "cuts":
			navigate(to: .list(.cut))
		case "trash":
			navigate(to: .list(.trash))
		case "note":
			if !pathSlug.isEmpty, let note = try? database.fetchNote(slug: pathSlug) {
				navigate(to: .note(note.id, fromTrash: false))
			}
		default:
			let slug = !host.isEmpty ? host : pathSlug
			if !slug.isEmpty, let note = try? database.fetchNote(slug: slug) {
				navigate(to: .note(note.id, fromTrash: false))
			}
		}
	}

	// MARK: - Palette

	func openPalette() {
		flushActiveBufferIfDirty()
		paletteQuery = ""
		paletteSubmode = .root
		palettePromptValue = ""
		paletteErrorMessage = nil
		pendingClipMutation = nil
		paletteCursorIndex = 0
		paletteOpen = true
		recomputePaletteRows(isMac: Self.isMacPlatform)
	}

	func closePalette() {
		paletteOpen = false
		paletteSubmode = .root
		paletteQuery = ""
		palettePromptValue = ""
		paletteErrorMessage = nil
		pendingClipMutation = nil
	}

	func currentPaletteActions() -> [PaletteAction] {
		PaletteEngine.actions(
			route: currentRoute,
			activeNote: activeNote,
			cutEditing: cutEditing,
			sortOrder: sortOrders[activeSpace] ?? .desc,
			appearance: appearance,
			isMac: Self.isMacPlatform,
			isConnected: isConnected
		)
	}

	func recomputePaletteRows(isMac: Bool) {
		let fts: [NoteSearchMatch]
		if paletteQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
			fts = []
		} else {
			do {
				fts = try database.searchNotesFTS(query: paletteQuery, limit: 25)
			} catch {
				Self.logger.error("FTS5 search failed: \(error.localizedDescription, privacy: .public)")
				fts = []
			}
		}
		paletteRows = PaletteEngine.buildRows(
			query: paletteQuery,
			liveNotes: allLiveNotes,
			ftsMatches: fts,
			recentNoteIDs: recentNoteIDs,
			actions: currentPaletteActions(),
			isMac: isMac
		)
		if paletteRows.isEmpty || paletteCursorIndex >= paletteRows.count {
			paletteCursorIndex = 0
		}
	}

	func movePaletteCursor(delta: Int) {
		guard !paletteRows.isEmpty else { return }
		let count = paletteRows.count
		paletteCursorIndex = (paletteCursorIndex + delta + count) % count
	}

	func runPaletteRow(_ row: PaletteRow) {
		switch row.kind {
		case .openNote(let id):
			closePalette()
			navigate(to: .note(id, fromTrash: false))
		case .openPage(let tab):
			closePalette()
			navigate(to: .list(tab))
		case .createNote(let title):
			closePalette()
			createNewNote(initialTitle: title, focus: .bodyEnd)
		case .runAction(let action):
			executeAction(action)
		}
	}

	func executeAction(_ action: PaletteAction) {
		switch action.kind {
		case .restoreNote(let id):
			closePalette()
			restoreNote(id: id)
		case .toggleCutEditing:
			closePalette()
			toggleCutEditing()
		case .toggleRead(let id):
			toggleNoteRead(id: id)
			recomputePaletteRows(isMac: Self.isMacPlatform)
		case .renameNote:
			closePalette()
			requestFocus(.title)
		case .openHistory:
			closePalette()
			openHistory()
		case .deleteNote(let id):
			closePalette()
			deleteNote(id: id)
		case .cycleSort(let space):
			cycleSort(for: space)
			recomputePaletteRows(isMac: Self.isMacPlatform)
		case .newNote:
			closePalette()
			createNewNote()
		case .todayJournal:
			closePalette()
			openOrCreateTodayJournal()
		case .promptClipURL:
			paletteSubmode = .promptClipURL
			palettePromptValue = clipboardHTTPURL() ?? ""
			paletteErrorMessage = nil
			pendingClipMutation = nil
		case .openTrash:
			closePalette()
			navigate(to: .list(.trash))
		case .cycleAppearance:
			appearance = appearance.next
			UserDefaults.standard.set(appearance.rawValue, forKey: Self.appearanceDefaultsKey)
			recomputePaletteRows(isMac: Self.isMacPlatform)
		case .promptConnectServer:
			paletteSubmode = .promptConnectServer
			paletteErrorMessage = nil
		case .openKeys:
			closePalette()
			keysSheetOpen = true
		case .syncNow:
			closePalette()
			Task { await syncNow() }
		}
	}

	// MARK: - Pulses & Helpers

	func requestFocus(_ target: EditorFocusTarget) {
		focusPulse = EditorFocusPulse(target: target)
	}

	/// A field took focus, so the pending request has done its job (or a click overtook it). Clearing
	/// it keeps a view that remounts later from replaying it.
	/// Deferred, since focus can change during a view update; a newer request is left alone.
	func focusRequestHandled() {
		guard let pending = focusPulse?.id else { return }
		Task { @MainActor in
			if self.focusPulse?.id == pending {
				self.focusPulse = nil
			}
		}
	}

	func requestSmoothScroll(deltaY: CGFloat) {
		scrollPulse = ScrollPulse(deltaY: deltaY)
	}

	private func scheduleBackgroundSync() {
		let engine = syncEngine
		Task { [weak self] in
			await engine.scheduleDebouncedSync { [weak self] outcome in
				Task { @MainActor in
					guard let self else { return }
					self.handleSyncOutcome(outcome)
				}
			}
		}
	}
}
