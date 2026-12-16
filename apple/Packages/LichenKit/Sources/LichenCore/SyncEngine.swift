import Foundation
import LichenShared
import OSLog

public struct SyncOutcome: Sendable, Equatable {
	public let status: SyncStatus
	public let didChangeData: Bool

	public init(status: SyncStatus, didChangeData: Bool = false) {
		self.status = status
		self.didChangeData = didChangeData
	}
}

public actor SyncEngine {
	private static let logger = Logger(subsystem: LichenIdentifiers.bundleID, category: "sync")

	private let database: LichenDatabase
	private let inboxProvider: @Sendable () -> ClipInbox?
	private lazy var inbox = inboxProvider()
	private let extractArticle: ArticleExtractor?
	private var api: LichenAPI?
	public private(set) var isSyncing = false
	private var syncRequestedWhileRunning = false
	private var lastSyncFailedOffline = false
	private var lastSyncUnauthorized = false
	private var openDirtyNoteID: String?
	private var debounceSleepTask: Task<Void, Never>?

	public init(
		database: LichenDatabase,
		inbox: @autoclosure @escaping @Sendable () -> ClipInbox? = ClipInbox.sharedIfAvailable(),
		api: LichenAPI? = nil,
		extractArticle: ArticleExtractor? = nil
	) {
		self.database = database
		self.inboxProvider = inbox
		self.api = api
		self.extractArticle = extractArticle
	}

	static let maxQueuedExtractionAttempts = 3

	static func articleForQueuedClip(
		_ clip: QueuedClip,
		inbox: ClipInbox,
		extract: ArticleExtractor
	) async -> ExtractedArticle? {
		guard let pageURL = URL(string: clip.url) else {
			return .linkOnly(url: clip.url, title: clip.title)
		}
		do {
			return try await extract(pageURL)
		} catch let error as ArticleExtractionError where error.isPermanent {
			logger.notice("Saving link only for queued clip \(clip.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
			return .linkOnly(url: clip.url, title: clip.title)
		} catch is CancellationError {
			return nil
		} catch {
			let attempts = (try? inbox.recordFailedExtraction(clip).failedExtractions) ?? clip.failedExtractions + 1
			logger.warning("Extraction attempt \(attempts) failed for queued clip \(clip.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
			return attempts >= maxQueuedExtractionAttempts ? .linkOnly(url: clip.url, title: clip.title) : nil
		}
	}

	public func configure(api: LichenAPI?) {
		self.api = api
		lastSyncUnauthorized = false
		if api == nil {
			lastSyncFailedOffline = false
		}
	}

	public func setOpenDirtyNote(id: String?) {
		openDirtyNoteID = id
	}

	public static let unsyncedGracePeriod: TimeInterval = 180

	public func currentStatus(now: Date = Date()) async -> SyncStatus {
		if lastSyncUnauthorized { return .unauthorized }
		do {
			if let oldest = try await database.oldestPendingMutationDate(),
			   now.timeIntervalSince(oldest) >= Self.unsyncedGracePeriod
			{
				return .unsynced
			}
			if lastSyncFailedOffline { return .offline }
			return .nominal
		} catch {
			Self.logger.error("Failed reading sync status from DB: \(error.localizedDescription, privacy: .private)")
			return .unsynced
		}
	}

	/// A new call restarts the wait, but never cancels a sync already under way.
	public func scheduleDebouncedSync(
		delay: Duration = .milliseconds(1500),
		onComplete: (@Sendable (SyncOutcome) -> Void)? = nil
	) {
		debounceSleepTask?.cancel()
		debounceSleepTask = Task {
			do {
				try await Task.sleep(for: delay)
			} catch {
				return
			}
			Task {
				let outcome = await self.syncNow()
				onComplete?(outcome)
			}
		}
	}

	public func syncNow() async -> SyncOutcome {
		guard let api else {
			return SyncOutcome(status: await currentStatus())
		}
		if isSyncing {
			syncRequestedWhileRunning = true
			return SyncOutcome(status: await currentStatus())
		}

		isSyncing = true
		defer { isSyncing = false }

		var didChangeData = false

		while true {
			syncRequestedWhileRunning = false

			if let inbox, let extractArticle {
				do {
					let queuedClips = try inbox.listPending()
					for clip in queuedClips {
						try Task.checkCancellation()
						do {
							let article = await Self.articleForQueuedClip(clip, inbox: inbox, extract: extractArticle)
							guard let article else { continue }
							if let note = try await api.saveCut(article, title: clip.title, mutationID: clip.id) {
								try await database.applyAuthoritativeNote(note)
								didChangeData = true
							}
							try inbox.remove(id: clip.id)
						} catch LichenAPIError.unauthorized {
							Self.logger.error("Unauthorized (HTTP 401) flushing clip inbox; preserving queued clips")
							lastSyncUnauthorized = true
							break
						} catch let apiError as LichenAPIError where apiError.isPermanentClientError {
							Self.logger.error("Dropping permanently rejected queued clip \(clip.id, privacy: .public): \(apiError.localizedDescription, privacy: .private)")
							try? inbox.remove(id: clip.id)
						} catch {
							Self.logger.warning("Transient failure flushing clip \(clip.id, privacy: .public): \(error.localizedDescription, privacy: .private)")
						}
					}
				} catch is CancellationError {
					return SyncOutcome(status: await currentStatus(), didChangeData: didChangeData)
				} catch {
					Self.logger.error("Failed listing clip inbox: \(error.localizedDescription, privacy: .private)")
				}
			}

			var hasMore = true
			var pageCount = 0
			let maxPages = 100
			var mutationBatchLimit = 10

			while hasMore && pageCount < maxPages {
				pageCount += 1
				let claimed: [PendingMutation]
				let sinceRev: Int
				do {
					claimed = try await database.claimPendingMutations(limit: mutationBatchLimit)
					sinceRev = try await database.headRev()
				} catch {
					Self.logger.error("Local DB error before sync: \(error.localizedDescription, privacy: .private)")
					return SyncOutcome(status: .unsynced, didChangeData: didChangeData)
				}

				do {
					try Task.checkCancellation()
					let response = try await api.sync(sinceRev: sinceRev, limit: 200, mutations: claimed)
					try await database.applySyncPage(
						results: response.results,
						changes: response.changes,
						nextSinceRev: response.nextSinceRev,
						openDirtyNoteID: openDirtyNoteID
					)
					if !response.changes.isEmpty || !response.results.isEmpty {
						didChangeData = true
					}
					lastSyncFailedOffline = false
					lastSyncUnauthorized = false
					let remainingPending = try await database.pendingMutationCount()
					hasMore = response.hasMore || remainingPending > 0
				} catch is CancellationError {
					return SyncOutcome(status: await currentStatus(), didChangeData: didChangeData)
				} catch LichenAPIError.payloadTooLarge where mutationBatchLimit > 1 {
					mutationBatchLimit = 1
					Self.logger.warning("Sync batch hit HTTP 413; retrying single-mutation batches")
					continue
				} catch LichenAPIError.unauthorized {
					lastSyncUnauthorized = true
					Self.logger.error("Sync unauthorized (HTTP 401)")
					return SyncOutcome(status: await currentStatus(), didChangeData: didChangeData)
				} catch {
					lastSyncFailedOffline = true
					Self.logger.warning("Sync failed (offline/transient): \(error.localizedDescription, privacy: .private)")
					return SyncOutcome(status: await currentStatus(), didChangeData: didChangeData)
				}
			}

			if hasMore {
				return SyncOutcome(status: .unsynced, didChangeData: didChangeData)
			}
			// Read the status first: a request arriving during that `await` would otherwise be dropped.
			let outcome = SyncOutcome(status: await currentStatus(), didChangeData: didChangeData)
			if !syncRequestedWhileRunning {
				return outcome
			}
		}
	}
}
