import Foundation
import LichenShared

// MARK: - Wire DTOs

public struct SyncMutationResultDTO: Codable, Sendable, Equatable {
	public let mutationID: String
	public let status: String
	public let originalStatus: String?
	public let entity: String?
	public let entityID: String?
	public let slug: String?
	public let rev: Int?
	public let error: String?

	public enum CodingKeys: String, CodingKey {
		case mutationID = "mutation_id"
		case status
		case originalStatus = "original_status"
		case entity
		case entityID = "entity_id"
		case slug
		case rev
		case error
	}
}

public struct SyncChangeDTO: Decodable, Sendable, Equatable {
	public let entity: String
	public let data: Note

	public init(entity: String = "note", data: Note) {
		self.entity = entity
		self.data = data
	}
}

public struct SyncResponseDTO: Decodable, Sendable, Equatable {
	public let v: Int
	public let headRev: Int
	public let nextSinceRev: Int
	public let hasMore: Bool
	public let changes: [SyncChangeDTO]
	public let results: [SyncMutationResultDTO]

	public enum CodingKeys: String, CodingKey {
		case v
		case headRev = "head_rev"
		case nextSinceRev = "next_since_rev"
		case hasMore = "has_more"
		case changes
		case results
	}
}

public struct HistoryResponseDTO: Decodable, Sendable, Equatable {
	public let note: Note
	public let revisions: [NoteRevision]
}

private struct SyncRequestWire: Encodable {
	let v = 1
	let since_rev: Int
	let limit: Int
	let mutations: [NoteMutationWire]
}

// MARK: - Client

public struct LichenAPI: Sendable {
	public let credentials: LichenCredentials
	private let http: LichenHTTPClient

	public init(
		credentials: LichenCredentials,
		transport: any HTTPTransport = URLSessionTransport()
	) {
		self.credentials = credentials
		self.http = LichenHTTPClient(credentials: credentials, transport: transport)
	}

	public func sync(
		sinceRev: Int,
		limit: Int = 200,
		mutations: [PendingMutation]
	) async throws -> SyncResponseDTO {
		let body = try JSONEncoder().encode(
			SyncRequestWire(since_rev: sinceRev, limit: limit, mutations: try mutations.map { try $0.wire() })
		)
		let response: SyncResponseDTO = try await http.send(path: "/sync", method: "POST", body: body)
		guard response.v == 1 else {
			throw LichenAPIError.unsupportedProtocolVersion(response.v)
		}
		return response
	}

	public func fetchHistory(noteID: String) async throws -> HistoryResponseDTO {
		let encoded = noteID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? noteID
		return try await http.send(path: "/history/\(encoded)")
	}

	public func putNoteSessions(_ body: Data) async throws {
		_ = try await http.sendRaw(path: "/sessions", method: "PUT", body: body)
	}

	/// Saves an article that was already extracted on this device as a Cut.
	/// Returns `nil` when the server had already applied this `mutationID` and the Cut has since been purged.
	public func saveCut(
		_ article: ExtractedArticle,
		title: String? = nil,
		mutationID: String = ULID.generate()
	) async throws -> Note? {
		struct Envelope: Decodable { let note: Note? }
		let data = try JSONEncoder().encode(CutRequestBody(article: article, title: title, mutationID: mutationID))
		let res: Envelope = try await http.send(path: "/cut", method: "POST", body: data)
		return res.note
	}

	public func permanentDeleteNote(id: String) async throws {
		struct Envelope: Decodable { let deleted: Bool }
		let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
		let _: Envelope = try await http.send(path: "/notes/\(encoded)?permanent=1", method: "DELETE")
	}
}
