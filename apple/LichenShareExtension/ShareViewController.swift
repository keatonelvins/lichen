import Foundation
import LichenShared
import OSLog
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
import UIKit
typealias PlatformExtensionViewController = UIViewController
#elseif os(macOS)
import AppKit
typealias PlatformExtensionViewController = NSViewController
#endif

/// Share Extension web clipper.
/// By design links ONLY `LichenShared` (never GRDB) so it cannot trigger iOS `0xDEAD10cc`
/// SQLite lock crashes. Posts directly to Worker `POST /cut` using credentials from Keychain,
/// or queues into the App Group `inbox/` directory when offline for the main app to flush.
@objc(ShareViewController)
final class ShareViewController: PlatformExtensionViewController {
	private static let logger = Logger(
		subsystem: LichenIdentifiers.shareExtensionBundleID,
		category: "share-clipper"
	)

	private let state = ShareClipState()

	#if os(macOS)
	override func loadView() {
		self.view = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 148))
	}
	#endif

	override func viewDidLoad() {
		super.viewDidLoad()
		embedSwiftUIView()
		Task { @MainActor in
			await runClip()
		}
	}

	private func embedSwiftUIView() {
		let rootView = ShareClipView(state: state) { [weak self] in
			self?.dismissExtension(cancelled: true)
		}

		#if os(iOS)
		let host = UIHostingController(rootView: rootView)
		addChild(host)
		host.view.translatesAutoresizingMaskIntoConstraints = false
		host.view.backgroundColor = .clear
		view.addSubview(host.view)
		NSLayoutConstraint.activate([
			host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			host.view.topAnchor.constraint(equalTo: view.topAnchor),
			host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
		])
		host.didMove(toParent: self)
		#elseif os(macOS)
		preferredContentSize = NSSize(width: 340, height: 148)
		let host = NSHostingController(rootView: rootView)
		addChild(host)
		host.view.translatesAutoresizingMaskIntoConstraints = false
		view.addSubview(host.view)
		NSLayoutConstraint.activate([
			host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			host.view.topAnchor.constraint(equalTo: view.topAnchor),
			host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
		])
		#endif
	}

	private func runClip() async {
		guard let extracted = await extractSharedURL() else {
			state.phase = .failed("no web url found in shared item")
			return
		}
		state.hostLabel = extracted.url.host() ?? extracted.url.absoluteString
		state.phase = .clipping

		let keychain = KeychainStore.shared
		let credentials: LichenCredentials?
		do {
			credentials = try keychain.loadCredentials()
		} catch {
			Self.logger.error("Keychain read failed in Share Extension: \(error.localizedDescription, privacy: .public)")
			credentials = nil
		}

		let inbox = ClipInbox.sharedIfAvailable()
		let client = ClipClient()

		do {
			let postedImmediately = try await client.clipOrQueue(
				url: extracted.url.absoluteString,
				title: extracted.title,
				credentials: credentials,
				inbox: inbox,
				extract: { url in try await WebArticleExtractor.extract(from: url) }
			)
			if postedImmediately {
				state.phase = .clipped
				try? await Task.sleep(for: .milliseconds(700))
				dismissExtension(cancelled: false)
			} else {
				state.phase = .queuedOffline
				try? await Task.sleep(for: .milliseconds(1100))
				dismissExtension(cancelled: false)
			}
		} catch {
			Self.logger.error("Share clip failed: \(error.localizedDescription, privacy: .public)")
			state.phase = .failed(error.localizedDescription.lowercased())
		}
	}

	private func dismissExtension(cancelled: Bool) {
		if cancelled {
			let err = NSError(
				domain: LichenIdentifiers.shareExtensionBundleID,
				code: NSUserCancelledError
			)
			extensionContext?.cancelRequest(withError: err)
		} else {
			extensionContext?.completeRequest(returningItems: nil)
		}
	}

	private func extractSharedURL() async -> (url: URL, title: String?)? {
		guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
			return nil
		}

		for item in items {
			let itemTitle = normalizedTitle(
				item.attributedTitle?.string ?? item.attributedContentText?.string
			)
			for provider in item.attachments ?? [] {
				if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
				   let url = await loadURL(from: provider, typeIdentifier: UTType.url.identifier)
				{
					let title = (itemTitle == url.absoluteString) ? nil : itemTitle
					return (url, title)
				}
			}
		}

		for item in items {
			for provider in item.attachments ?? [] {
				if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
				   let url = await loadURL(from: provider, typeIdentifier: UTType.plainText.identifier)
				{
					return (url, nil)
				}
			}
		}

		return nil
	}

	private func loadURL(from provider: NSItemProvider, typeIdentifier: String) async -> URL? {
		do {
			let item = try await provider.loadItem(forTypeIdentifier: typeIdentifier)
			if let url = item as? URL, isWebURL(url) {
				return url
			}
			if let string = item as? String {
				return firstWebURL(in: string)
			}
			if let attributed = item as? NSAttributedString {
				return firstWebURL(in: attributed.string)
			}
			if let data = item as? Data {
				if let string = String(data: data, encoding: .utf8)
					?? String(data: data, encoding: .utf16)
					?? String(data: data, encoding: .isoLatin1)
				{
					return firstWebURL(in: string)
				}
			}
		} catch {
			Self.logger.error("Failed loading attachment \(typeIdentifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
		}
		return nil
	}

	private func isWebURL(_ url: URL) -> Bool {
		guard let scheme = url.scheme?.lowercased() else { return false }
		return scheme == "http" || scheme == "https"
	}

	private func firstWebURL(in text: String) -> URL? {
		let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
		if let direct = URL(string: trimmed), isWebURL(direct) {
			return direct
		}
		guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
			return nil
		}
		let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
		for match in detector.matches(in: trimmed, options: [], range: range) {
			if let url = match.url, isWebURL(url) {
				return url
			}
		}
		return nil
	}

	private func normalizedTitle(_ raw: String?) -> String? {
		guard let raw else { return nil }
		let trimmed = raw
			.replacingOccurrences(of: "\n", with: " ")
			.trimmingCharacters(in: .whitespacesAndNewlines)
		return trimmed.isEmpty ? nil : trimmed
	}
}

@Observable
private final class ShareClipState {
	enum Phase: Equatable {
		case clipping
		case clipped
		case queuedOffline
		case failed(String)
	}

	var hostLabel: String = ""
	var phase: Phase = .clipping
}

private struct ShareClipView: View {
	let state: ShareClipState
	let onDone: () -> Void

	@Environment(\.colorScheme) private var colorScheme

	var body: some View {
		VStack(alignment: .leading, spacing: 10) {
			Text(verbatim: "lichen")
				.font(.custom("Kozo-Regular", fixedSize: 15))
				.foregroundStyle(mutedColor)

			switch state.phase {
			case .clipping:
				Text(verbatim: state.hostLabel.isEmpty ? "clipping…" : "clipping \(state.hostLabel)…")
					.font(.custom("Kozo-Regular", fixedSize: 15))
					.foregroundStyle(inkColor)
					.lineLimit(2)

			case .clipped:
				Text(verbatim: "clipped")
					.font(.custom("Kozo-Regular", fixedSize: 15))
					.foregroundStyle(inkColor)
				if !state.hostLabel.isEmpty {
					Text(verbatim: state.hostLabel)
						.font(.custom("Kozo-Regular", fixedSize: 15))
						.foregroundStyle(mutedColor)
						.lineLimit(1)
				}

			case .queuedOffline:
				Text(verbatim: "queued offline")
					.font(.custom("Kozo-Regular", fixedSize: 15))
					.foregroundStyle(inkColor)
				Text(verbatim: "will clip on next sync")
					.font(.custom("Kozo-Regular", fixedSize: 15))
					.foregroundStyle(mutedColor)

			case .failed(let message):
				Text(verbatim: "couldn't clip")
					.font(.custom("Kozo-Regular", fixedSize: 15))
					.foregroundStyle(inkColor)
				Text(verbatim: message)
					.font(.custom("Kozo-Regular", fixedSize: 15))
					.foregroundStyle(mutedColor)
					.lineLimit(3)
				Button(action: onDone) {
					Text(verbatim: "done")
						.font(.custom("Kozo-Regular", fixedSize: 15))
						.foregroundStyle(inkColor)
						.padding(.top, 6)
				}
				.buttonStyle(.plain)
			}
		}
		.padding(24)
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
		.background(groundColor)
	}

	private var groundColor: Color {
		colorScheme == .dark ? .black : .white
	}

	private var inkColor: Color {
		colorScheme == .dark
			? Color(red: 0xFB / 255.0, green: 0xFB / 255.0, blue: 0xFA / 255.0)
			: .black
	}

	private var mutedColor: Color {
		colorScheme == .dark
			? Color(red: 0x82 / 255.0, green: 0x82 / 255.0, blue: 0x7D / 255.0)
			: Color(red: 0x59 / 255.0, green: 0x59 / 255.0, blue: 0x59 / 255.0)
	}
}
