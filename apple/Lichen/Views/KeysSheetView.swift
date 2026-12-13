import LichenCore
import SwiftUI

/// Mac `?` keyboard reference overlay hanging on the exact same 3-track spine.
/// Groups shortcuts with blank 24pt lines and places keys for the current screen first.
struct KeysSheetView: View {
	let route: Route
	let activeNote: Note?
	let cutEditing: Bool
	let isCompact: Bool
	let showBalancingRightTrack: Bool
	let onClose: () -> Void

	private struct KeyGroup: Identifiable {
		let id: String
		let heading: String
		let entries: [(key: String, desc: String)]
	}

	private var groups: [KeyGroup] {
		let goGroup = KeyGroup(
			id: "go",
			heading: "go",
			entries: [
				("⌘k", "search, jump, or run any action"),
				("a s d", "notes, journal, cuts"),
				("⌘1–3", "switch spaces while editing"),
				("h l", "back and forward (← → / ⌘[ ⌘])"),
				("⌘n", "new note (starts in the title)"),
				("⌘j", "today journal"),
				("?", "close keys"),
			]
		)

		let listGroup = KeyGroup(
			id: "lists",
			heading: "lists",
			entries: [
				("j k", "move cursor"),
				(";", "open item (or ↵)"),
				("g", "cycle sort order"),
				("⌘⌫", "move item to trash"),
				("⌘z", "undo delete"),
				("u", "toggle read on cuts"),
				("r", "restore item in trash"),
			]
		)

		let editorGroup = KeyGroup(
			id: "editor",
			heading: "note",
			entries: [
				(";", "jump to bottom to edit"),
				("o", "new line at bottom"),
				("r", "rename title (or ↑ from start)"),
				("⌘ click", "open a link while editing"),
				("j k", "smooth scroll while reading"),
				("⌘⇧h", "history and word diffs"),
				("⌘⇧e", "toggle cut read / edit"),
				("u", "toggle read on cut"),
				("esc", "blur editor (2nd esc returns to list)"),
			]
		)

		switch route {
		case .list(let space):
			let hereEntries: [(String, String)] = switch space {
			case .cut:
				[
					("j k", "move cursor"),
					(";", "open cut (or ↵)"),
					("u", "toggle read / unread"),
					("g", "cycle sort order"),
					("⌘⌫", "move to trash"),
				]
			case .trash:
				[
					("j k", "move cursor"),
					(";", "inspect trashed note"),
					("r", "restore note"),
					("esc", "back to notes"),
				]
			case .note, .journal:
				[
					("j k", "move cursor"),
					(";", "open item (or ↵)"),
					("g", "cycle sort order"),
					("⌘⌫", "move to trash"),
					("⌘n", "new note"),
					("⌘j", "today journal"),
				]
			}
			return [
				KeyGroup(id: "here", heading: space.stripLabel, entries: hereEntries),
				goGroup,
				editorGroup,
			]

		case .note:
			let hereEntries: [(String, String)]
			if let note = activeNote, note.isDeleted {
				hereEntries = [
					("r", "restore note"),
					("j k", "smooth scroll"),
					("esc", "return to trash"),
				]
			} else if activeNote?.space == .cut && !cutEditing {
				hereEntries = [
					("j k", "smooth scroll"),
					("u", "toggle read / unread"),
					("⌘⇧e", "edit markdown"),
					("⌘⇧h", "history and word diffs"),
					("esc", "return to cuts"),
				]
			} else {
				hereEntries = [
					(";", "jump to bottom to edit"),
					("o", "new line at bottom"),
					("r", "rename title (or ↑ from start)"),
					("⌘⇧h", "history and word diffs"),
					("esc", "blur editor (2nd esc returns to list)"),
				]
			}
			return [
				KeyGroup(id: "here", heading: "here", entries: hereEntries),
				goGroup,
				listGroup,
			]
		}
	}

	var body: some View {
		ScrollView {
			VStack(alignment: .leading, spacing: 0) {
				SpineRow(isCompact: isCompact, showBalancingRightTrack: showBalancingRightTrack) {
					Text(verbatim: "keys")
						.foregroundStyle(Color(.muted))
				} body: {
					Text(verbatim: "all actions live in ⌘k")
						.font(.kozo)
						.foregroundStyle(Color(.muted))
				}
				.frame(minHeight: LichenMetrics.kozoRowHeight)
				.padding(.bottom, LichenMetrics.kozoRowHeight)

				ForEach(groups) { group in
					VStack(alignment: .leading, spacing: 0) {
						SpineRow(isCompact: isCompact, showBalancingRightTrack: showBalancingRightTrack) {
							Text(verbatim: group.heading)
								.foregroundStyle(Color(.muted))
						} body: {
							Color.clear.frame(height: 1)
						}
						.frame(minHeight: LichenMetrics.kozoRowHeight)

						ForEach(group.entries, id: \.key) { item in
							SpineRow(isCompact: isCompact, showBalancingRightTrack: showBalancingRightTrack, compactMeta: .after) {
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
