import Foundation
import OSLog

/// A web URL queued offline by the Share Extension for the main app to flush to `POST /cut`.
public struct QueuedClip: Codable, Sendable, Equatable, Identifiable {
	public let id: String
	public let url: String
	public let title: String?
	public let createdAt: String
	/// How many times extracting this page has failed; after a few, the link alone is saved.
	public var failedExtractions: Int

	public init(
		id: String = ULID.generate(),
		url: String,
		title: String? = nil,
		createdAt: String = LichenDate.iso8601Now(),
		failedExtractions: Int = 0
	) {
		self.id = id
		self.url = url
		self.title = title
		self.createdAt = createdAt
		self.failedExtractions = failedExtractions
	}

	public init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		id = try container.decode(String.self, forKey: .id)
		url = try container.decode(String.self, forKey: .url)
		title = try container.decodeIfPresent(String.self, forKey: .title)
		createdAt = try container.decode(String.self, forKey: .createdAt)
		failedExtractions = try container.decodeIfPresent(Int.self, forKey: .failedExtractions) ?? 0
	}
}

public enum ClipInboxError: Error, LocalizedError, Sendable {
	case appGroupUnavailable(String)

	public var errorDescription: String? {
		switch self {
		case .appGroupUnavailable(let id):
			"App Group container (\(id)) is unavailable for offline queuing"
		}
	}
}

/// File-based App Group `inbox/` queue.
/// Share Extensions write here when offline so they never open GRDB (avoiding iOS `0xDEAD10cc` locks).
public struct ClipInbox: Sendable {
	private static let logger = Logger(subsystem: LichenIdentifiers.bundleID, category: "clip-inbox")
	public let directoryURL: URL

	public init(directoryURL: URL) {
		self.directoryURL = directoryURL
	}

	/// Returns the shared App Group `inbox/` directory when the App Group entitlement is active,
	/// or `nil` when unavailable (never silently falls back to a private per-process directory).
	public static func sharedIfAvailable(
		appGroupID: String = LichenIdentifiers.appGroupID,
		fileManager: FileManager = .default
	) -> ClipInbox? {
		guard let container = fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else {
			return nil
		}
		return ClipInbox(directoryURL: container.appendingPathComponent("inbox", isDirectory: true))
	}

	@discardableResult
	public func enqueue(id: String = ULID.generate(), url: String, title: String? = nil) throws -> QueuedClip {
		let clip = QueuedClip(id: id, url: url, title: title)
		try write(clip)
		return clip
	}

	/// Records one more failed extraction and returns the updated clip.
	@discardableResult
	public func recordFailedExtraction(_ clip: QueuedClip) throws -> QueuedClip {
		var updated = clip
		updated.failedExtractions += 1
		try write(updated)
		return updated
	}

	private func write(_ clip: QueuedClip) throws {
		try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
		let data = try JSONEncoder().encode(clip)
		let fileURL = directoryURL.appendingPathComponent("\(clip.id).json")
		try data.write(to: fileURL, options: [.atomic])
	}

	public func listPending() throws -> [QueuedClip] {
		let fm = FileManager.default
		guard fm.fileExists(atPath: directoryURL.path) else {
			return []
		}
		let urls = try fm.contentsOfDirectory(
			at: directoryURL,
			includingPropertiesForKeys: nil,
			options: [.skipsHiddenFiles]
		)
		let decoder = JSONDecoder()
		var clips: [QueuedClip] = []
		for fileURL in urls where fileURL.pathExtension == "json" {
			do {
				let data = try Data(contentsOf: fileURL)
				let clip = try decoder.decode(QueuedClip.self, from: data)
				clips.append(clip)
			} catch {
				Self.logger.error(
					"Failed to decode queued clip \(fileURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .private)"
				)
			}
		}
		return clips.sorted { $0.id < $1.id }
	}

	public func remove(id: String) throws {
		let fileURL = directoryURL.appendingPathComponent("\(id).json")
		if FileManager.default.fileExists(atPath: fileURL.path) {
			try FileManager.default.removeItem(at: fileURL)
		}
	}
}
