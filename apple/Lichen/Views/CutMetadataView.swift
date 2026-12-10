import LichenCore
import LichenShared
import SwiftUI

/// Flush-right stacked Cut metadata for the Mac left 13ch track, under the title.
struct CutLeftTrackMetadata: View {
	let author: String?
	let sourceURL: String?
	let publishedAt: String?

	var body: some View {
		VStack(alignment: .trailing, spacing: 0) {
			if let author = author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
				Text(verbatim: author.lowercased())
					.foregroundStyle(Color(.muted))
					.gridLines(.kozo)
			}
			if let sourceURL, let url = URL(string: sourceURL), let domain = LichenDate.prettyDomain(from: sourceURL) {
				Link(destination: url) {
					Text(verbatim: domain)
						.underline()
				}
				.foregroundStyle(Color(.muted))
				.gridLines(.kozo)
			}
			if let publishedAt {
				let label = LichenDate.compactRelativeLabel(from: publishedAt)
				if !label.isEmpty {
					Text(verbatim: label)
						.monospacedDigit()
						.foregroundStyle(Color(.muted))
						.gridLines(.kozo)
				}
			}
		}
		.font(.kozo)
		.multilineTextAlignment(.trailing)
	}
}

/// Single quiet muted metadata line under the title on compact Mac windows and iPhone.
struct CutInlineMetadataRow: View {
	let author: String?
	let sourceURL: String?
	let publishedAt: String?

	var body: some View {
		let cleanAuthor = author?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
		let domain = LichenDate.prettyDomain(from: sourceURL)
		let dateLabel = publishedAt.map { LichenDate.compactRelativeLabel(from: $0) } ?? ""

		HStack(alignment: .firstTextBaseline, spacing: 12) {
			if let cleanAuthor, !cleanAuthor.isEmpty {
				Text(verbatim: cleanAuthor)
					.lineLimit(1)
					.truncationMode(.tail)
			}
			if let sourceURL, let url = URL(string: sourceURL), let domain {
				if cleanAuthor?.isEmpty == false {
					Text(verbatim: "·")
				}
				Link(destination: url) {
					Text(verbatim: domain)
						.underline()
				}
				.foregroundStyle(Color(.muted))
				.fixedSize()
			}
			if !dateLabel.isEmpty {
				if cleanAuthor?.isEmpty == false || domain != nil {
					Text(verbatim: "·")
				}
				Text(verbatim: dateLabel)
					.monospacedDigit()
					.fixedSize()
			}
		}
		.font(.kozo)
		.foregroundStyle(Color(.muted))
		.gridLines(.kozo)
	}
}
