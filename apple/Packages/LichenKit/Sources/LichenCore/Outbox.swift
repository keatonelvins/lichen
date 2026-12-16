import Foundation
import GRDB
import LichenShared

/// The fields a `note.upsert` changes. A field left `nil` keeps what the server has.
public struct NotePatch: Codable, Sendable, Equatable {
	public var id: String
	public var space: NoteSpace?
	public var slug: String?
	public var title: String?
	public var body: String?
	/// `.none` leaves `read_at` untouched; `.some(nil)` marks unread (`read_at = null`); `.some(iso)` marks read.
	public var readAt: String??
	public var snapshotBefore: Bool?

	public enum CodingKeys: String, CodingKey {
		case id
		case space
		case slug
		case title
		case body
		case readAt = "read_at"
		case snapshotBefore = "snapshot_before"
	}

	public init(
		id: String,
		space: NoteSpace? = nil,
		slug: String? = nil,
		title: String? = nil,
		body: String? = nil,
		readAt: String?? = nil,
		snapshotBefore: Bool? = nil
	) {
		self.id = id
		self.space = space
		self.slug = slug
		self.title = title
		self.body = body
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
		self.readAt = c.contains(.readAt) ? .some(try c.decodeIfPresent(String.self, forKey: .readAt)) : nil
		self.snapshotBefore = try c.decodeIfPresent(Bool.self, forKey: .snapshotBefore)
	}

	public var isReadStateOnly: Bool {
		readAt != nil
			&& space == nil && slug == nil && title == nil && body == nil && snapshotBefore == nil
	}

	public func merged(with newer: NotePatch) -> NotePatch {
		var copy = self
		copy.space = newer.space ?? copy.space
		copy.slug = newer.slug ?? copy.slug
		copy.title = newer.title ?? copy.title
		copy.body = newer.body ?? copy.body
		if let readAt = newer.readAt { copy.readAt = readAt }
		if newer.snapshotBefore == true { copy.snapshotBefore = true }
		return copy
	}
}

/// Wire mutation stored verbatim as JSON in `pending_mutations.payload_json` and sent directly to `POST /sync`:
/// the patch's fields, flat, beside the mutation's own.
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
