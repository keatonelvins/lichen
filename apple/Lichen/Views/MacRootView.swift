#if os(macOS)
import LichenCore
import LichenShared
import Observation
import SwiftUI

/// Set by the window itself, so the first frame is already right; `onGeometryChange` would lag one pass.
@Observable
final class MacWindowMetrics {
	private(set) var isCompact: Bool

	init(width: CGFloat = 1060) {
		self.isCompact = width < LichenMetrics.compactStackThreshold
	}

	func update(width: CGFloat) {
		let compact = width < LichenMetrics.compactStackThreshold
		if compact != isCompact { isCompact = compact }
	}
}

struct MacRootView: View {
	@Bindable var model: AppModel
	let metrics: MacWindowMetrics

	init(model: AppModel, metrics: MacWindowMetrics = MacWindowMetrics()) {
		self.model = model
		self.metrics = metrics
	}

	var body: some View {
		ZStack(alignment: .topTrailing) {
			switch model.currentRoute {
			case .list(let space):
				MacSpaceScrollContainer(model: model, space: space)
			case .note:
				if let note = model.activeNote {
					MacNoteScrollContainer(model: model, note: note)
				} else {
					Color(.ground)
				}
			}

			QuietStatusOverlay(indicator: model.topRightIndicator)

			if model.historyOpen, let note = model.activeNote {
				HistoryView(
					note: note,
					revisions: model.historyRevisions,
					selectedIndex: model.selectedRevisionIndex,
					isMac: true,
					onSelectIndex: { model.selectedRevisionIndex = $0 },
					onRestore: { model.restoreRevision($0) },
					onClose: { model.historyOpen = false }
				)
				.zIndex(20)
			}

			if model.paletteOpen {
				PaletteView(model: model, isMac: true)
					.zIndex(30)
			}

			if model.keysSheetOpen {
				KeysSheetView(onClose: { model.keysSheetOpen = false })
					.zIndex(40)
			}
		}
		.environment(\.isCompact, metrics.isCompact)
		.environment(model)
		.frame(minWidth: 480, minHeight: 420)
		.background(Color(.ground))
	}
}

private struct ScrollSnapshot: Equatable {
	let offsetY: CGFloat
	let reachedBottom: Bool
}

private struct MacSpaceScrollContainer: View {
	let model: AppModel
	let space: SpaceTab

	private var activeListCursorID: String? {
		model.resolvedCursorID(for: space)
	}

	var body: some View {
		ScrollViewReader { scrollProxy in
			ScrollView {
				MacSpaceIndexView(model: model, space: space)
				.padding(.top, LichenMetrics.topSilence)
				.padding(.bottom, LichenMetrics.bottomSilence)
				.padding(.horizontal, LichenMetrics.spineMargin)
				.frame(maxWidth: .infinity, alignment: .top)
			}
			.scrollIndicators(.hidden)
			.onChange(of: activeListCursorID) { _, id in
				guard let id else { return }
				withAnimation(.easeOut(duration: 0.12)) {
					scrollProxy.scrollTo(id)
				}
			}
			.onChange(of: space) { _, nextSpace in
				if let id = model.resolvedCursorID(for: nextSpace) {
					scrollProxy.scrollTo(id)
				}
			}
			.background(Color(.ground))
		}
	}
}

/// Not observable, so recording the offset on every scroll frame redraws nothing.
private final class ScrollYTracker {
	var y: CGFloat = 0
}

private struct MacNoteScrollContainer: View {
	@Bindable var model: AppModel
	let note: Note

	@State private var scrollPosition = ScrollPosition(edge: .top)
	@State private var scrollTracker = ScrollYTracker()

	var body: some View {
		ScrollView {
			MacNoteDocumentView(
				model: model,
				note: note,
				onBodyShift: { shift in
					// The title moved between the left track and the top; keep the line being read where it was.
					guard scrollTracker.y > 0 else { return }
					scrollPosition.scrollTo(y: max(0, scrollTracker.y + shift))
				}
			)
			.padding(.top, LichenMetrics.topSilence)
			.padding(.bottom, LichenMetrics.bottomSilence)
			.padding(.horizontal, LichenMetrics.spineMargin)
			.frame(maxWidth: .infinity, alignment: .top)
		}
		.scrollIndicators(.hidden)
		.scrollPosition($scrollPosition)
		.onScrollGeometryChange(for: ScrollSnapshot.self) { geo in
			ScrollSnapshot(
				offsetY: geo.contentOffset.y,
				reachedBottom: geo.contentSize.height > 0
					&& (geo.contentOffset.y + geo.containerSize.height >= geo.contentSize.height - 48)
			)
		} action: { old, snap in
			scrollTracker.y = snap.offsetY
			if snap.reachedBottom, !old.reachedBottom,
			   let current = model.activeNote,
			   current.space == .cut,
			   !current.isDeleted,
			   !model.cutEditing,
			   !current.isRead
			{
				model.setNoteRead(id: current.id, read: true)
			}
		}
		.onChange(of: model.scrollPulse) { _, pulse in
			guard let pulse else { return }
			let target = max(0, scrollTracker.y + pulse.deltaY)
			withAnimation(.easeOut(duration: 0.18)) {
				scrollPosition.scrollTo(y: target)
			}
		}
		.onChange(of: note.id) { _, _ in
			scrollTracker.y = 0
			scrollPosition.scrollTo(edge: .top)
		}
		.background(Color(.ground))
	}
}

private struct MacSpaceIndexView: View {
	let model: AppModel
	let space: SpaceTab

	private var itemCount: Int {
		switch space {
		case .note: model.notesList.count
		case .journal: model.journalList.count
		case .cut: model.pendingClips.count + model.cutsList.count
		case .trash: model.trashList.count
		}
	}

	var body: some View {
		// `LazyVStack` is slower to start, so only long lists use it.
		if itemCount > 100 {
			LazyVStack(alignment: .leading, spacing: 0) {
				spaceRows
			}
		} else {
			VStack(alignment: .leading, spacing: 0) {
				spaceRows
			}
		}
	}

	@ViewBuilder
	private var spaceRows: some View {
		let cursorID = model.resolvedCursorID(for: space)
		let todayYMD = LichenDate.localDayString()

		indexHeaderRow

			switch space {
			case .note:
				if model.notesList.isEmpty {
					emptyActionRows(for: .note, cursorID: cursorID)
				} else {
					ForEach(model.notesList) { note in
						MacNoteRow(
							note: note,
							timeLabel: model.noteRelativeTimeLabels[note.id] ?? "",
							hasCursor: note.id == cursorID,
							onOpen: { model.navigate(to: .note(note.id, fromTrash: false)) }
						)
						.id(note.id)
					}
				}

			case .journal:
				if model.journalList.isEmpty {
					emptyActionRows(for: .journal, cursorID: cursorID)
				} else {
					ForEach(model.journalList) { entry in
						MacJournalRow(
							entry: entry,
							isToday: entry.slug == todayYMD,
							hasCursor: entry.id == cursorID,
							onOpen: { model.navigate(to: .note(entry.id, fromTrash: false)) }
						)
						.id(entry.id)
					}
				}

			case .cut:
				if model.pendingClips.isEmpty && model.cutsList.isEmpty {
					emptyActionRows(for: .cut, cursorID: cursorID)
				} else {
					ForEach(model.pendingClips) { clip in
						MacPendingClipRow(
							clip: clip,
							hasCursor: "clip:\(clip.id)" == cursorID,
							onRetry: { model.retryPendingClip(id: clip.id) },
							onDismiss: { model.dismissPendingClip(id: clip.id) }
						)
						.id("clip:\(clip.id)")
					}
					ForEach(model.cutsList) { cut in
						MacNoteRow(
							note: cut,
							timeLabel: model.noteRelativeTimeLabels[cut.id] ?? "",
							hasCursor: cut.id == cursorID,
							onOpen: { model.navigate(to: .note(cut.id, fromTrash: false)) }
						)
						.id(cut.id)
					}
				}

			case .trash:
				if model.trashList.isEmpty {
					SpineRow {
						Color.clear.frame(height: 1)
					} body: {
						Text(verbatim: "nothing in trash")
							.font(.kozo)
							.foregroundStyle(Color(.muted))
					}
					.frame(minHeight: LichenMetrics.kozoRowHeight)
				} else {
					ForEach(model.trashList) { note in
						MacNoteRow(
							note: note,
							timeLabel: model.noteRelativeTimeLabels[note.id] ?? "",
							hasCursor: note.id == cursorID,
							onOpen: { model.navigate(to: .note(note.id, fromTrash: true)) }
						)
						.id(note.id)
					}
				}
			}
	}

	@ViewBuilder
	private var indexHeaderRow: some View {
		SpineRow(compactMeta: .before) {
			Text(verbatim: space.stripLabel)
				.foregroundStyle(Color(.muted))
		} body: {
			if space == .trash {
				Text(verbatim: "kept 1 year")
					.font(.kozo)
					.foregroundStyle(Color(.muted))
			} else {
				Color.clear.frame(height: 1)
			}
		}
		.frame(minHeight: LichenMetrics.kozoRowHeight)
		.padding(.bottom, LichenMetrics.kozoRowHeight)
	}

	@ViewBuilder
	private func emptyActionRows(for space: SpaceTab, cursorID: String?) -> some View {
		ForEach(model.emptyActions(for: space)) { action in
			SpineRow(hasCursor: action.id == cursorID) {
				Color.clear.frame(height: 1)
			} body: {
				Button {
					model.runEmptyAction(id: action.id)
				} label: {
					Text(verbatim: action.title)
						.font(.kozo)
						.foregroundStyle(Color(.ink))
						.frame(maxWidth: .infinity, minHeight: LichenMetrics.kozoRowHeight, alignment: .leading)
				}
				.buttonStyle(.plain)
			}
			.frame(minHeight: LichenMetrics.kozoRowHeight)
			.id(action.id)
		}
	}
}

private struct MacNoteRow: View {
	let note: NoteSummary
	let timeLabel: String
	let hasCursor: Bool
	let onOpen: () -> Void

	var body: some View {
		SpineRow(hasCursor: hasCursor, compactMeta: .after) {
			Text(verbatim: timeLabel)
				.monospacedDigit()
				.foregroundStyle(Color(.muted))
		} body: {
			Button(action: onOpen) {
				Text(verbatim: note.space == .cut && !note.isRead ? "\(note.displayTitle) ·" : note.displayTitle)
					.font(.kozo)
					.foregroundStyle(Color(.ink))
					.lineLimit(1)
					.frame(maxWidth: .infinity, minHeight: LichenMetrics.kozoRowHeight, alignment: .leading)
			}
			.buttonStyle(.plain)
		}
		.frame(minHeight: LichenMetrics.kozoRowHeight)
	}
}

private struct MacJournalRow: View {
	let entry: NoteSummary
	let isToday: Bool
	let hasCursor: Bool
	let onOpen: () -> Void

	var body: some View {
		let dayLabel = LichenDate.journalDayLabel(forYMD: entry.slug)
		SpineRow(hasCursor: hasCursor, compactMeta: .after) {
			Text(verbatim: isToday ? "· \(dayLabel)" : dayLabel)
				.monospacedDigit()
				.foregroundStyle(isToday ? Color(.ink) : Color(.muted))
		} body: {
			Button(action: onOpen) {
				Text(verbatim: entry.journalPreviewLine)
					.font(.kozo)
					.foregroundStyle(entry.hasJournalBody ? Color(.ink) : Color(.muted))
					.lineLimit(1)
					.frame(maxWidth: .infinity, minHeight: LichenMetrics.kozoRowHeight, alignment: .leading)
			}
			.buttonStyle(.plain)
		}
		.frame(minHeight: LichenMetrics.kozoRowHeight)
	}
}

private struct MacPendingClipRow: View {
	let clip: PendingClipRow
	let hasCursor: Bool
	let onRetry: () -> Void
	let onDismiss: () -> Void

	var body: some View {
		SpineRow(hasCursor: hasCursor, compactMeta: .after) {
			Text(verbatim: clip.failedMessage == nil ? "clipping" : "failed")
				.foregroundStyle(clip.failedMessage == nil ? Color(.muted) : Color(.ink))
		} body: {
			VStack(alignment: .leading, spacing: 0) {
				HStack(alignment: .firstTextBaseline, spacing: 16) {
					Text(verbatim: clip.hostLabel)
						.font(.kozo)
						.foregroundStyle(clip.failedMessage == nil ? Color(.muted) : Color(.ink))
						.lineLimit(1)
					if clip.failedMessage != nil {
						Button(action: onRetry) {
							Text(verbatim: "retry")
								.font(.kozo)
								.foregroundStyle(Color(.ink))
						}
						.buttonStyle(.plain)
						Button(action: onDismiss) {
							Text(verbatim: "dismiss")
								.font(.kozo)
								.foregroundStyle(Color(.muted))
						}
						.buttonStyle(.plain)
					}
				}
				.frame(minHeight: LichenMetrics.kozoRowHeight, alignment: .leading)
				if let err = clip.failedMessage {
					Text(verbatim: err)
						.font(.kozo)
						.foregroundStyle(Color(.muted))
						.lineLimit(1)
						.frame(minHeight: LichenMetrics.kozoRowHeight, alignment: .leading)
				}
			}
			.frame(maxWidth: .infinity, alignment: .leading)
		}
		.padding(.bottom, LichenMetrics.kozoRowHeight)
	}
}

private struct MacNoteDocumentView: View {
	@Bindable var model: AppModel
	let note: Note
	/// How far the body moved down the document when the window crossed the compact width.
	var onBodyShift: (CGFloat) -> Void = { _ in }

	@Environment(\.isCompact) private var isCompact

	private nonisolated struct BodyAnchor: Equatable {
		let isCompact: Bool
		let top: CGFloat
	}

	private nonisolated static let documentSpace = "lichen.note.document"

	var body: some View {
		let isReadOnlyCut = note.space == .cut && !model.cutEditing
		let isEditable = !note.isDeleted && !isReadOnlyCut
		let stacksHeader = isCompact || note.space == .cut

		VStack(alignment: .leading, spacing: 0) {
			if note.isDeleted {
				SpineRow(hasCursor: true, compactMeta: .after) {
					Text(verbatim: "r")
						.foregroundStyle(Color(.muted))
				} body: {
					Button {
						model.restoreNote(id: note.id)
					} label: {
						Text(verbatim: "restore from trash")
							.font(.kozo)
							.foregroundStyle(Color(.ink))
							.frame(maxWidth: .infinity, minHeight: LichenMetrics.kozoRowHeight, alignment: .leading)
					}
					.buttonStyle(.plain)
				}
				.frame(minHeight: LichenMetrics.kozoRowHeight)
				.padding(.bottom, LichenMetrics.kozoRowHeight)
			}

			// A cut's headline is too long for the left track, so it always goes above the body.
			SpineRow(metaAlignment: .top) {
				InlineTitleField(
					text: model.editorTitle,
					style: stacksHeader ? .top : .leftTrack,
					isEditable: isEditable,
					focusPulse: model.focusPulse,
					onChange: { model.updateEditorTitle($0) },
					onDropToBody: { model.requestFocus(.bodyStart) }
				)
				.id(note.id) // fresh field, and undo history, per note
				.padding(.bottom, note.space == .cut ? LichenMetrics.kozoParagraphSpacing : (isCompact ? LichenMetrics.kozoRowHeight : 0))
			} body: {
				VStack(alignment: .leading, spacing: 0) {
					if note.space == .cut {
						CutInlineMetadataRow(
							author: note.author,
							sourceURL: note.sourceURL,
							publishedAt: note.publishedAt ?? note.updatedAt
						)
						.padding(.bottom, LichenMetrics.kozoRowHeight)
					}

					Group {
						if isReadOnlyCut {
							MarkdownReaderView(markdown: model.editorBody)
						} else {
							MacNoteBodyEditor(model: model, note: note, isEditable: isEditable)
						}
					}
					.onGeometryChange(for: BodyAnchor.self) { [isCompact] geometry in
						BodyAnchor(isCompact: isCompact, top: geometry.frame(in: .named(Self.documentSpace)).minY)
					} action: { old, new in
						if old.isCompact != new.isCompact { onBodyShift(new.top - old.top) }
					}
				}
			}
			.environment(\.isCompact, stacksHeader)
		}
		.coordinateSpace(.named(Self.documentSpace))
	}
}

/// The only view that reads the live body, so a keystroke re-renders the editor and not the title beside it.
private struct MacNoteBodyEditor: View {
	let model: AppModel
	let note: Note
	let isEditable: Bool

	var body: some View {
		PlainTextEditor(
			documentID: note.id,
			text: model.editorBody,
			isEditable: isEditable,
			shortensLinks: note.space != .cut,
			reloadNonce: model.editorReloadNonce,
			focusPulse: model.focusPulse,
			onTextChange: { model.updateEditorBody($0) },
			onClimbToTitle: { model.requestFocus(.title) },
			onBlur: { model.flushActiveBufferIfDirty() }
		)
	}
}

#if DEBUG
#Preview("Mac Notes List") {
	MacRootView(model: makePreviewModel())
		.frame(width: 1100, height: 640)
}

#Preview("Mac Half Screen") {
	MacRootView(model: makePreviewModel(), metrics: MacWindowMetrics(width: 756))
		.frame(width: 756, height: 640)
}

#Preview("Mac Half Screen Note") {
	MacRootView(model: makePreviewModel(route: .note("PREV_C1", fromTrash: false)), metrics: MacWindowMetrics(width: 756))
		.frame(width: 756, height: 640)
}

#Preview("Mac Note") {
	MacRootView(model: makePreviewModel(route: .note("PREV_N1", fromTrash: false)))
		.frame(width: 1100, height: 640)
}

#Preview("Mac Cut") {
	MacRootView(model: makePreviewModel(route: .note("PREV_C1", fromTrash: false)))
		.frame(width: 1100, height: 640)
}

#Preview("Mac Command Palette") {
	MacRootView(model: makePreviewModel(openPalette: true))
		.frame(width: 1100, height: 640)
}
#endif
#endif
