import Foundation
import GRDB
import LichenShared

public enum NoteSpace: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
	case note
	case journal
	case cut
}

public enum RevisionSource: String, Codable, Sendable, DatabaseValueConvertible {
	case app
	case cli
	case conflict
}

public enum ListSortOrder: String, Codable, Sendable, Equatable {
	case desc
	case asc
	case alpha

	public func next(allowsAlpha: Bool) -> ListSortOrder {
		switch self {
		case .desc: .asc
		case .asc: allowsAlpha ? .alpha : .desc
		case .alpha: .desc
		}
	}
}

public struct Note: Codable, Sendable, Equatable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
	public static let databaseTableName = "notes"

	public var id: String
	public var slug: String
	public var space: NoteSpace
	public var title: String
	public var body: String
	public var sourceURL: String?
	public var author: String?
	public var publishedAt: String?
	public var readAt: String?
	public var rev: Int
	public var createdAt: String
	public var updatedAt: String
	public var deletedAt: String?
	public var purgedAt: String?

	public enum CodingKeys: String, CodingKey {
		case id
		case slug
		case space
		case title
		case body
		case sourceURL = "source_url"
		case author
		case publishedAt = "published_at"
		case readAt = "read_at"
		case rev
		case createdAt = "created_at"
		case updatedAt = "updated_at"
		case deletedAt = "deleted_at"
		case purgedAt = "purged_at"
	}

	public init(
		id: String = ULID.generate(),
		slug: String,
		space: NoteSpace = .note,
		title: String = "",
		body: String = "",
		sourceURL: String? = nil,
		author: String? = nil,
		publishedAt: String? = nil,
		readAt: String? = nil,
		rev: Int = 0,
		createdAt: String = LichenDate.iso8601Now(),
		updatedAt: String = LichenDate.iso8601Now(),
		deletedAt: String? = nil,
		purgedAt: String? = nil
	) {
		self.id = id
		self.slug = slug
		self.space = space
		self.title = title
		self.body = body
		self.sourceURL = sourceURL
		self.author = author
		self.publishedAt = publishedAt
		self.readAt = readAt
		self.rev = rev
		self.createdAt = createdAt
		self.updatedAt = updatedAt
		self.deletedAt = deletedAt
		self.purgedAt = purgedAt
	}

	public var isDeleted: Bool {
		deletedAt != nil
	}

	public var isRead: Bool {
		readAt != nil
	}

	public var displayTitle: String {
		title.isEmpty ? "untitled" : title
	}
}

/// Lightweight projection for list views and palette ranking so reloading lists never pulls
/// full Cut/note bodies into memory.
public struct NoteSummary: Codable, Sendable, Equatable, Hashable, Identifiable, FetchableRecord {
	public var id: String
	public var slug: String
	public var space: NoteSpace
	public var title: String
	public var author: String?
	public var readAt: String?
	public var rev: Int
	public var updatedAt: String
	public var deletedAt: String?
	public var previewSnippet: String

	public enum CodingKeys: String, CodingKey {
		case id
		case slug
		case space
		case title
		case author
		case readAt = "read_at"
		case rev
		case updatedAt = "updated_at"
		case deletedAt = "deleted_at"
		case previewSnippet = "preview_snippet"
	}

	public var isRead: Bool {
		readAt != nil
	}

	public var displayTitle: String {
		title.isEmpty ? "untitled" : title
	}

	public var hasJournalBody: Bool {
		!previewSnippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
	}

	/// First non-empty non-heading/non-quote body line for journal index rows.
	public var journalPreviewLine: String {
		for rawLine in previewSnippet.split(separator: "\n", omittingEmptySubsequences: false) {
			let line = rawLine.trimmingCharacters(in: .whitespaces)
			if line.isEmpty || line.hasPrefix(">") || line.hasPrefix("#") {
				continue
			}
			return line
		}
		return "empty"
	}
}

public struct NoteRevision: Codable, Sendable, Equatable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
	public static let databaseTableName = "note_revisions_cache"

	public var id: String
	public var noteID: String
	public var title: String
	public var body: String
	public var source: RevisionSource
	public var rev: Int
	public var createdAt: String

	public enum CodingKeys: String, CodingKey {
		case id
		case noteID = "note_id"
		case title
		case body
		case source
		case rev
		case createdAt = "created_at"
	}

	public init(
		id: String,
		noteID: String,
		title: String,
		body: String,
		source: RevisionSource,
		rev: Int,
		createdAt: String
	) {
		self.id = id
		self.noteID = noteID
		self.title = title
		self.body = body
		self.source = source
		self.rev = rev
		self.createdAt = createdAt
	}
}

public struct NoteSearchMatch: Sendable, Equatable, Identifiable {
	public let noteID: String
	public let snippet: String
	public let rank: Double

	public var id: String { noteID }

	public init(noteID: String, snippet: String, rank: Double) {
		self.noteID = noteID
		self.snippet = snippet
		self.rank = rank
	}
}

public enum SyncStatus: Sendable, Equatable {
	case nominal
	case offline
	case unsynced
	case unauthorized

	/// Quiet top-right indicator text; offline is normal in local-first apps and never shown.
	/// `(unsynced)` appears only after local changes have waited several minutes without flushing;
	/// `(unauthorized)` always surfaces so a revoked/wrong Bearer token is never silent.
	public var indicatorText: String? {
		switch self {
		case .nominal, .offline: nil
		case .unsynced: "(unsynced)"
		case .unauthorized: "(unauthorized)"
		}
	}
}
