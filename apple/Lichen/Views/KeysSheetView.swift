import LichenCore
import SwiftUI

struct KeysSheetView: View {
	let onClose: () -> Void

	private static let groups: [(heading: String, entries: [(key: String, desc: String)])] = [
		("go", [
			("⌘k", "search, jump, or run any action"),
			("a s d", "notes, journal, cuts"),
			("⌘1–3", "switch spaces while editing"),
			("h l", "back and forward (← → / ⌘[ ⌘])"),
			("⌘n", "new note (starts in the title)"),
			("⌘j", "today journal"),
			("?", "close keys"),
		]),
		("lists", [
			("j k", "move cursor"),
			(";", "open item (or ↵)"),
			("⌘⌫", "move item to trash"),
			("⌘z", "undo delete"),
			("u", "toggle read on cuts"),
			("r", "restore item in trash"),
		]),
		("note", [
			(";", "jump to bottom to edit"),
			("o", "new line at bottom"),
			("r", "rename title (or ↑ from start)"),
			("⌘ click", "open a link while editing"),
			("j k", "smooth scroll while reading"),
			("⌘⇧h", "history and word diffs"),
			("⌘⇧e", "toggle cut read / edit"),
			("u", "toggle read on cut"),
			("esc", "blur editor (2nd esc returns to list)"),
		]),
	]

	var body: some View {
		ScrollView {
			VStack(alignment: .leading, spacing: 0) {
				SpineRow {
					Text(verbatim: "keys")
						.foregroundStyle(Color(.muted))
				} body: {
					Text(verbatim: "all actions live in ⌘k")
						.font(.kozo)
						.foregroundStyle(Color(.muted))
				}
				.frame(minHeight: LichenMetrics.kozoRowHeight)
				.padding(.bottom, LichenMetrics.kozoRowHeight)

				ForEach(Self.groups, id: \.heading) { group in
					VStack(alignment: .leading, spacing: 0) {
						SpineRow {
							Text(verbatim: group.heading)
								.foregroundStyle(Color(.muted))
						} body: {
							Color.clear.frame(height: 1)
						}
						.frame(minHeight: LichenMetrics.kozoRowHeight)

						ForEach(group.entries, id: \.key) { item in
							SpineRow(compactMeta: .after) {
								Text(verbatim: item.key)
									.monospacedDigit()
									.foregroundStyle(Color(.ink))
							} body: {
								Text(verbatim: item.desc)
									.font(.kozo)
									.foregroundStyle(Color(.muted))
							}
							.frame(minHeight: LichenMetrics.kozoRowHeight)
						}
					}
					.padding(.bottom, LichenMetrics.kozoRowHeight)
				}
			}
			.padding(.top, LichenMetrics.topSilence)
			.padding(.bottom, LichenMetrics.bottomSilence)
			.padding(.horizontal, LichenMetrics.spineMargin)
		}
		.scrollIndicators(.hidden)
		.frame(maxWidth: .infinity, maxHeight: .infinity)
		.background(Color(.ground))
		.contentShape(Rectangle())
		.onTapGesture {
			onClose()
		}
	}
}
