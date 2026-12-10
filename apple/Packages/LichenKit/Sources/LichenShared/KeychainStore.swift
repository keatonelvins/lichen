import Foundation
import OSLog
import Security

public struct LichenCredentials: Sendable, Equatable {
	public var baseURL: URL
	public var token: String

	public init(baseURL: URL = LichenIdentifiers.defaultBaseURL, token: String) {
		self.baseURL = baseURL
		self.token = token
	}
}

public enum KeychainError: Error, LocalizedError, Sendable {
	case unexpectedStatus(OSStatus)
	case invalidData

	public var errorDescription: String? {
		switch self {
		case .unexpectedStatus(let status):
			"Keychain error (\(status))"
		case .invalidData:
			"Keychain contained invalid UTF-8 data"
		}
	}
}

/// Keychain storage for the Lichen Bearer token and API origin.
/// Uses the data-protection keychain when a shared `accessGroup` is configured so macOS and iOS
/// main app + Share Extension share credentials cleanly without touching GRDB.
public struct KeychainStore: Sendable {
	private static let logger = Logger(subsystem: LichenIdentifiers.bundleID, category: "keychain")
	private static let tokenAccount = "api_token"
	private static let urlAccount = "api_base_url"

	/// Shared Keychain store configured with the Lichen App Group / Keychain Access Group
	/// so the main app and Share Extension read the same credentials when entitlements are active
	/// (automatically falling back to the app-local keychain when running without a paid dev profile).
	public static let shared = KeychainStore(accessGroup: LichenIdentifiers.appGroupID)

	public let service: String
	public let accessGroup: String?

	public init(
		service: String = LichenIdentifiers.keychainService,
		accessGroup: String? = nil
	) {
		self.service = service
		self.accessGroup = accessGroup
	}

	public func loadCredentials() throws -> LichenCredentials? {
		guard let token = try readString(account: Self.tokenAccount), !token.isEmpty else {
			return nil
		}
		let url: URL = if let rawURL = try readString(account: Self.urlAccount),
			let parsed = URL(string: rawURL)
		{
			parsed
		} else {
			LichenIdentifiers.defaultBaseURL
		}
		return LichenCredentials(baseURL: url, token: token)
	}

	public func saveCredentials(_ credentials: LichenCredentials) throws {
		let trimmedToken = credentials.token.trimmingCharacters(in: .whitespacesAndNewlines)
		let normalizedURL = credentials.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
		try writeString(trimmedToken, account: Self.tokenAccount)
		try writeString(normalizedURL, account: Self.urlAccount)
	}

	public func clearCredentials() throws {
		try deleteItem(account: Self.tokenAccount)
		try deleteItem(account: Self.urlAccount)
	}

	private func baseQuery(account: String, includeAccessGroup: Bool) -> [String: Any] {
		var query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account,
		]
		if includeAccessGroup, let accessGroup {
			query[kSecAttrAccessGroup as String] = accessGroup
			query[kSecUseDataProtectionKeychain as String] = true
		}
		return query
	}

	private func readString(account: String) throws -> String? {
		var query = baseQuery(account: account, includeAccessGroup: accessGroup != nil)
		query[kSecReturnData as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitOne

		var result: AnyObject?
		var status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecMissingEntitlement, accessGroup != nil {
			Self.logger.warning("Keychain access group entitlement absent; falling back to app-local keychain")
			var fallback = baseQuery(account: account, includeAccessGroup: false)
			fallback[kSecReturnData as String] = true
			fallback[kSecMatchLimit as String] = kSecMatchLimitOne
			status = SecItemCopyMatching(fallback as CFDictionary, &result)
		}
		if status == errSecItemNotFound, accessGroup != nil {
			// Check legacy app-local partition and migrate transparently if present
			var legacy = baseQuery(account: account, includeAccessGroup: false)
			legacy[kSecReturnData as String] = true
			legacy[kSecMatchLimit as String] = kSecMatchLimitOne
			var legacyResult: AnyObject?
			let legacyStatus = SecItemCopyMatching(legacy as CFDictionary, &legacyResult)
			if legacyStatus == errSecSuccess,
			   let data = legacyResult as? Data,
			   let value = String(data: data, encoding: .utf8)
			{
				try? upsert(data: data, account: account, includeAccessGroup: true)
				return value
			}
			return nil
		}
		if status == errSecItemNotFound {
			return nil
		}
		guard status == errSecSuccess else {
			throw KeychainError.unexpectedStatus(status)
		}
		guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
			throw KeychainError.invalidData
		}
		return value
	}

	private func writeString(_ value: String, account: String) throws {
		let data = Data(value.utf8)
		do {
			try upsert(data: data, account: account, includeAccessGroup: accessGroup != nil)
		} catch KeychainError.unexpectedStatus(errSecMissingEntitlement) where accessGroup != nil {
			Self.logger.warning("Keychain access group entitlement absent; writing to app-local keychain")
			try upsert(data: data, account: account, includeAccessGroup: false)
		}
	}

	private func upsert(data: Data, account: String, includeAccessGroup: Bool) throws {
		let query = baseQuery(account: account, includeAccessGroup: includeAccessGroup)
		let attributes: [String: Any] = [
			kSecValueData as String: data,
			kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
		]
		let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
		if updateStatus == errSecSuccess {
			return
		}
		if updateStatus == errSecItemNotFound {
			var addQuery = query
			addQuery[kSecValueData as String] = data
			addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
			let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
			guard addStatus == errSecSuccess else {
				throw KeychainError.unexpectedStatus(addStatus)
			}
			return
		}
		throw KeychainError.unexpectedStatus(updateStatus)
	}

	private func deleteItem(account: String) throws {
		let query = baseQuery(account: account, includeAccessGroup: accessGroup != nil)
		var status = SecItemDelete(query as CFDictionary)
		if status == errSecMissingEntitlement, accessGroup != nil {
			let fallback = baseQuery(account: account, includeAccessGroup: false)
			status = SecItemDelete(fallback as CFDictionary)
		}
		guard status == errSecSuccess || status == errSecItemNotFound else {
			throw KeychainError.unexpectedStatus(status)
		}
	}
}
