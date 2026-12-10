import Foundation

public protocol HTTPTransport: Sendable {
	func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTransport: HTTPTransport {
	private let session: URLSession

	public init(session: URLSession = .shared) {
		self.session = session
	}

	public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
		let (data, response) = try await session.data(for: request)
		guard let http = response as? HTTPURLResponse else {
			throw LichenAPIError.invalidResponse
		}
		return (data, http)
	}
}

public enum LichenAPIError: Error, LocalizedError, Sendable {
	case missingCredentials
	case invalidURL
	case invalidResponse
	case unsupportedProtocolVersion(Int)
	case unauthorized
	case payloadTooLarge
	case httpError(status: Int, message: String)
	case decodingFailed(String)

	/// True only for permanent payload/resource rejections that will never succeed on retry.
	/// Auth failures (401/403), missing credentials, timeouts (408), and rate limits (429) are NOT permanent
	/// so queued clips are never dropped if a token is rotated or expired.
	public var isPermanentClientError: Bool {
		switch self {
		case .invalidURL, .unsupportedProtocolVersion:
			true
		case .httpError(let status, _):
			(400...499).contains(status) && status != 401 && status != 403 && status != 408 && status != 429
		case .missingCredentials, .unauthorized, .payloadTooLarge, .invalidResponse, .decodingFailed:
			false
		}
	}

	public var errorDescription: String? {
		switch self {
		case .missingCredentials:
			"Lichen is not signed in. Set your API token in Lichen first."
		case .invalidURL:
			"Invalid Lichen server URL"
		case .invalidResponse:
			"Unexpected non-HTTP response"
		case .unsupportedProtocolVersion(let v):
			"Unsupported sync protocol version \(v)"
		case .unauthorized:
			"Unauthorized — check your Lichen Bearer token"
		case .payloadTooLarge:
			"Request exceeded server size limit"
		case .httpError(let status, let message):
			"Server error (\(status)): \(message)"
		case .decodingFailed(let detail):
			"Failed to decode server response: \(detail)"
		}
	}
}

/// Shared, GRDB-free HTTP client used by both `ClipClient` (Share Extension) and `LichenAPI` (main app).
public struct LichenHTTPClient: Sendable {
	public let credentials: LichenCredentials
	private let transport: any HTTPTransport

	private struct ErrorEnvelope: Decodable {
		let error: String?
	}

	public init(
		credentials: LichenCredentials,
		transport: any HTTPTransport = URLSessionTransport()
	) {
		self.credentials = credentials
		self.transport = transport
	}

	public func makeRequest(path: String, method: String = "GET", body: Data? = nil) throws -> URLRequest {
		let base = credentials.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
		guard let url = URL(string: "\(base)\(path)") else {
			throw LichenAPIError.invalidURL
		}
		var req = URLRequest(url: url)
		req.httpMethod = method
		req.timeoutInterval = 25
		req.setValue("Bearer \(credentials.token)", forHTTPHeaderField: "Authorization")
		if let body {
			req.setValue("application/json", forHTTPHeaderField: "Content-Type")
			req.httpBody = body
		}
		return req
	}

	public func sendRaw(path: String, method: String = "GET", body: Data? = nil) async throws -> Data {
		let req = try makeRequest(path: path, method: method, body: body)
		let (data, http) = try await transport.send(req)
		if http.statusCode == 401 {
			throw LichenAPIError.unauthorized
		}
		if http.statusCode == 413 {
			throw LichenAPIError.payloadTooLarge
		}
		guard (200...299).contains(http.statusCode) else {
			let msg = (try? JSONDecoder().decode(ErrorEnvelope.self, from: data).error)
				?? String(data: data, encoding: .utf8)
				?? "HTTP \(http.statusCode)"
			throw LichenAPIError.httpError(status: http.statusCode, message: msg)
		}
		return data
	}

	public func send<T: Decodable>(path: String, method: String = "GET", body: Data? = nil) async throws -> T {
		let data = try await sendRaw(path: path, method: method, body: body)
		do {
			return try JSONDecoder().decode(T.self, from: data)
		} catch {
			throw LichenAPIError.decodingFailed(String(describing: error))
		}
	}
}
