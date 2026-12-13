import LichenCore
import LichenShared
import SwiftUI

/// Single quiet muted metadata line under the Cut title.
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
