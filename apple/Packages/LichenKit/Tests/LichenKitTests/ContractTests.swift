import Foundation
import Synchronization
import Testing
@testable import LichenCore
@testable import LichenShared

/// The app's half of the JSON contract with the worker. `worker/test/contract.test.ts` checks the same
/// samples in `worker/test/fixtures/` against the real worker, so a renamed field fails one side or the other.
struct ContractTests {
	static let fixtures = URL(filePath: #filePath)
		.deletingLastPathComponent() // LichenKitTests
		.deletingLastPathComponent() // Tests
		.deletingLastPathComponent() // LichenKit
		.deletingLastPathComponent() // Packages
		.deletingLastPathComponent() // apple
		.deletingLastPathComponent()
		.appending(path: "worker/test/fixtures")

	static func fixture(_ name: String) throws -> Data {
		try Data(contentsOf: fixtures.appending(path: name))
	}

	/// Every key path in a JSON value, merging array elements: `mutations[].base_rev`.
	static func keyPaths(_ value: Any, _ prefix: String = "") -> Set<String> {
		if let array = value as? [Any] {
			return array.reduce(into: []) { $0.formUnion(keyPaths($1, prefix + "[]")) }
		}
		guard let object = value as? [String: Any] else { return [] }
		return object.reduce(into: []) { paths, entry in
			let path = prefix.isEmpty ? entry.key : "\(prefix).\(entry.key)"
			paths.insert(path)
			paths.formUnion(keyPaths(entry.value, path))
		}
	}

	static func keyPaths(of data: Data) throws -> Set<String> {
		keyPaths(try JSONSerialization.jsonObject(with: data))
	}

	/// Records request bodies by path and answers with canned responses.
	final class RecordingTransport: HTTPTransport, @unchecked Sendable {
		let bodies = Mutex<[String: Data]>([:])
		let responses: [String: Data]

		init(responses: [String: Data]) {
			self.responses = responses
		}

		func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
			let url = try #require(request.url)
			bodies.withLock { $0[url.path] = request.httpBody ?? Data() }
			let data = try #require(responses[url.path])
			return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
		}
	}

	static func api(_ transport: RecordingTransport) -> LichenAPI {
		LichenAPI(credentials: LichenCredentials(baseURL: URL(string: "https://lichen.test")!, token: "t"), transport: transport)
	}

	/// One of each mutation the app sends: create, restore with snapshot, read toggle, delete.
	/// The note IDs match the notes `contract.test.ts` seeds on the worker.
	static func queueOneOfEachMutation(in db: LichenDatabase) async throws -> [PendingMutation] {
		let edit = Note(id: "01CONTRACTEDIT", slug: "contract-edit", title: "Edit", body: "before", rev: 1)
		let cut = Note(id: "01CONTRACTCUT", slug: "contract-cut", space: .cut, title: "Cut", body: "words", rev: 2)
		for note in [edit, cut, Note(id: "01CONTRACTGONE", slug: "contract-gone", title: "Gone", rev: 3)] {
			try await db.applyAuthoritativeNote(note, force: true)
		}
		let new = Note(id: "01CONTRACTNEW", slug: "contract-new", title: "Contract New", body: "fresh")
		try db.saveLocalNote(new, patch: NotePatch(id: new.id, space: .note, slug: new.slug, title: new.title, body: new.body))
		try db.saveLocalNote(edit, patch: NotePatch(id: edit.id, title: "Restored", body: "after", snapshotBefore: true))
		try db.saveLocalNote(cut, patch: NotePatch(id: cut.id, readAt: .some("2026-12-05T12:00:00.000Z")))
		try db.deleteLocalNote(id: "01CONTRACTGONE")
		return try await db.claimPendingMutations()
	}

	static let article = ExtractedArticle(
		url: "https://example.com/essay",
		title: "Essay",
		author: "Ada Lovelace",
		publishedAt: "2026-12-01",
		bodyMarkdown: "# Essay\n\nwords"
	)

	@Test func `sync request and response match the worker's JSON`() async throws {
		let transport = RecordingTransport(responses: ["/sync": try Self.fixture("sync-response.json")])
		let db = try LichenDatabase.inMemory()
		let response = try await Self.api(transport).sync(sinceRev: 0, mutations: try await Self.queueOneOfEachMutation(in: db))

		let sent = try #require(transport.bodies.withLock { $0["/sync"] })
		#expect(try Self.keyPaths(of: sent) == Self.keyPaths(of: Self.fixture("sync-request.json")))

		// A CodingKey that doesn't match the worker's name decodes an optional as nil instead of failing.
		let duplicate = try #require(response.results.first)
		#expect(duplicate.originalStatus == "applied")
		#expect(duplicate.entityID != nil && duplicate.slug != nil && duplicate.rev != nil)
		let notes = Dictionary(uniqueKeysWithValues: response.changes.map { ($0.data.id, $0.data) })
		let cut = try #require(notes["01CONTRACTCUT"])
		#expect(cut.readAt != nil && cut.sourceURL != nil && cut.author != nil && cut.publishedAt != nil)
		#expect(notes["01CONTRACTGONE"]?.deletedAt != nil)
		#expect(notes["01CONTRACTNEW"]?.body == "fresh")
	}

	@Test func `cut request and response match the worker's JSON`() async throws {
		let transport = RecordingTransport(responses: ["/cut": try Self.fixture("cut-response.json")])
		let note = try #require(try await Self.api(transport).saveCut(Self.article, mutationID: "01CONTRACTCLIP"))

		let sent = try #require(transport.bodies.withLock { $0["/cut"] })
		#expect(try Self.keyPaths(of: sent) == Self.keyPaths(of: Self.fixture("cut-request.json")))
		#expect(note.space == .cut && note.sourceURL != nil && note.author != nil && note.publishedAt != nil)
	}

	/// The apps ship before the Worker that drops `font`, so for a while they sync with one that still sends it.
	@Test func `a sync response from a Worker that still sends font decodes`() async throws {
		var response = try JSONSerialization.jsonObject(with: Self.fixture("sync-response.json")) as! [String: Any]
		response["changes"] = (response["changes"] as! [[String: Any]]).map { change in
			var change = change
			var data = change["data"] as! [String: Any]
			data["font"] = "bolex"
			change["data"] = data
			return change
		}
		let transport = RecordingTransport(responses: ["/sync": try JSONSerialization.data(withJSONObject: response)])
		let decoded = try await Self.api(transport).sync(sinceRev: 0, mutations: [])
		#expect(decoded.changes.count == (response["changes"] as! [Any]).count)
	}
}
