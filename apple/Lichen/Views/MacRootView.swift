#if os(macOS)
import LichenCore
import LichenShared
import Observation
import SwiftUI

/// Observable window breakpoint state updated directly from `NSWindowDelegate.windowDidResize`
/// so `MacRootView` renders at the exact target breakpoint on frame 1 without an `onGeometryChange` pass.
@Observable
final class MacWindowMetrics {
	private(set) var isCompact: Bool
	/// Always on for the Mac window: the track itself gives way as the window narrows (see `SpineRow`).
	let showBalancingRightTrack = true

	init(width: CGFloat = 1060) {
		self.isCompact = width < LichenMetrics.compactStackThreshold
	}

	func update(width: CGFloat) {
		let compact = width < LichenMetrics.compactStackThreshold
		if compact != isCompact { isCompact = compact }
	}
}

/// Chrome-less macOS workspace hanging on one symmetric 3-track spine (`13ch | 70ch | 13ch`).
/// Zero sidebar, zero tab bar, hard-cut opaque overlays, native keyboard navigation.
struct MacRootView: View {
	@Bindable var model: AppModel
	let metrics: MacWindowMetrics

	init(model: AppModel, metrics: MacWindowMetrics = MacWindowMetrics()) {
		self.model = model
		self.metrics = metrics
	}

	var body: some View {
		let isCompact = metrics.isCompact
		let showBalancingRightTrack = metrics.showBalancingRightTrack

		ZStack(alignment: .topTrailing) {
			switch model.currentRoute {
			case .list(let space):
				MacSpaceScrollContainer(
					model: model,
					space: space,
					isCompact: isCompact,
					showBalancingRightTrack: showBalancingRightTrack
				)
			case .note:
				if let note = model.activeNote {
					MacNoteScrollContainer(
						model: model,
						note: note,
						isCompact: isCompact,
						showBalancingRightTrack: showBalancingRightTrack
					)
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
					isCompact: isCompact,
					showBalancingRightTrack: showBalancingRightTrack,
					onSelectIndex: { model.selectedRevisionIndex = $0 },
					onRestore: { model.restoreRevision($0) },
					onClose: { model.historyOpen = false }
				)
				.zIndex(20)
			}

			if model.paletteOpen {
				PaletteView(
					model: model,
					isMac: true,
					isCompact: isCompact,
					showBalancingRightTrack: showBalancingRightTrack
				)
				.zIndex(30)
			}

			if model.keysSheetOpen {
				KeysSheetView(
					route: model.currentRoute,
					activeNote: model.activeNote,
					cutEditing: model.cutEditing,
					isCompact: isCompact,
					showBalancingRightTrack: showBalancingRightTrack,
					onClose: { model.keysSheetOpen = false }
				)
				.zIndex(40)
			}
		}
		.environment(\.focusRequestHandled, model.focusRequestHandled)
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
	let isCompact: Bool
	let showBalancingRightTrack: Bool

	private var activeListCursorID: String? {
		model.resolvedCursorID(for: space)
	}

	var body: some View {
		ScrollViewReader { scrollProxy in
			ScrollView {
				MacSpaceIndexView(
					model: model,
					space: space,
					isCompact: isCompact,
					showBalancingRightTrack: showBalancingRightTrack
				)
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

/// Non-observable scroll offset storage so `.onScrollGeometryChange` records `y` without
/// invalidating `MacNoteScrollContainer` and re-evaluating the editor on every scroll frame.
private final class ScrollYTracker {
	var y: CGFloat = 0
}

private struct MacNoteScrollContainer: View {
	@Bindable var model: AppModel
	let note: Note
	let isCompact: Bool
	let showBalancingRightTrack: Bool

	@State private var scrollPosition = ScrollPosition(edge: .top)
	@State private var scrollTracker = ScrollYTracker()

	var body: some View {
		ScrollView {
			MacNoteDocumentView(
				model: model,
				note: note,
				isCompact: isCompact,
				showBalancingRightTrack: showBalancingRightTrack,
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
		} action: { _, snap in
			scrollTracker.y = snap.offsetY
			if snap.reachedBottom,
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
	let isCompact: Bool
	let showBalancingRightTrack: Bool

	private var itemCount: Int {
		switch space {
		case .note: model.notesList.count
		case .journal: model.journalList.count
		case .cut: model.pendingClips.count + model.cutsList.count
		case .trash: model.trashList.count
		}
	}

	var body: some View {
		// Use plain VStack for typical lists (avoids LazyVStack virtualization startup cost);
		// switch to LazyVStack automatically for large workspaces.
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
							isCompact: isCompact,
							showBalancingRightTrack: showBalancingRightTrack,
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
							isCompact: isCompact,
							showBalancingRightTrack: showBalancingRightTrack,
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
							isCompact: isCompact,
							showBalancingRightTrack: showBalancingRightTrack,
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
							isCompact: isCompact,
							showBalancingRightTrack: showBalancingRightTrack,
							onOpen: { model.navigate(to: .note(cut.id, fromTrash: false)) }
						)
						.id(cut.id)
					}
				}

			case .trash:
				if model.trashList.isEmpty {
					SpineRow(isCompact: isCompact, showBalancingRightTrack: showBalancingRightTrack) {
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
							isCompact: isCompact,
							showBalancingRightTrack: showBalancingRightTrack,
							onOpen: { model.navigate(to: .note(note.id, fromTrash: true)) }
						)
						.id(note.id)
					}
				}
			}
	}

	@ViewBuilder
	private var indexHeaderRow: some View {
		let sortLabel = space.sortHeaderLabel(for: model.sortOrders[space] ?? .desc)
		SpineRow(isCompact: isCompact, showBalancingRightTrack: showBalancingRightTrack, compactMeta: .before) {
			Text(verbatim: space.stripLabel)
				.foregroundStyle(Color(.muted))
		} body: {
			if space == .trash {
				Text(verbatim: "kept 1 year")
					.font(.kozo)
					.foregroundStyle(Color(.muted))
			} else if let sortLabel {
				Text(verbatim: sortLabel)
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
			SpineRow(
				isCompact: isCompact,
				showBalancingRightTrack: showBalancingRightTrack,
				hasCursor: action.id == cursorID
			) {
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
	let isCompact: Bool
	let showBalancingRightTrack: Bool
	let onOpen: () -> Void

	var body: some View {
		SpineRow(
			isCompact: isCompact,
			showBalancingRightTrack: showBalancingRightTrack,
			hasCursor: hasCursor,
			compactMeta: .after
		) {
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
	let isCompact: Bool
	let showBalancingRightTrack: Bool
	let onOpen: () -> Void

	var body: some View {
		let dayLabel = LichenDate.journalDayLabel(forYMD: entry.slug)
		SpineRow(
			isCompact: isCompact,
			showBalancingRightTrack: showBalancingRightTrack,
			hasCursor: hasCursor,
			compactMeta: .after
		) {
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
	let isCompact: Bool
	let showBalancingRightTrack: Bool
	let onRetry: () -> Void
	let onDismiss: () -> Void

	var body: some View {
		SpineRow(
			isCompact: isCompact,
			showBalancingRightTrack: showBalancingRightTrack,
			hasCursor: hasCursor,
			compactMeta: .after
		) {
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
	let isCompact: Bool
	let showBalancingRightTrack: Bool
	/// How far the body moved down the document when the window crossed the compact width.
	var onBodyShift: (CGFloat) -> Void = { _ in }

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
				SpineRow(
					isCompact: isCompact,
					showBalancingRightTrack: showBalancingRightTrack,
					hasCursor: true,
					compactMeta: .after
				) {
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

			// Notes & journal put short titles in the 13ch left track (top on compact);
			// Cuts always stack their longer headline + inline byline above the centered 70ch column.
			SpineRow(
				isCompact: stacksHeader,
				showBalancingRightTrack: showBalancingRightTrack,
				metaAlignment: .top
			) {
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
					.onGeometryChange(for: BodyAnchor.self) { geometry in
						BodyAnchor(isCompact: isCompact, top: geometry.frame(in: .named(Self.documentSpace)).minY)
					} action: { old, new in
						if old.isCompact != new.isCompact { onBodyShift(new.top - old.top) }
					}
				}
			}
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
@MainActor
private func makeMacPreviewModel(route: Route? = nil, openPalette: Bool = false) -> AppModel {
	let db = try! LichenDatabase.inMemory()
	let model = AppModel(database: db, keychain: KeychainStore(service: "com.keatonelvins.lichen.preview"))
	let n1 = Note(
		id: "PREV_N1",
		slug: "quiet-software",
		space: .note,
		title: "Quiet Software",
		body: "Everything you write is pure, uniform plain text.\n\nNo cards, no borders, no badges, no spinners.",
		rev: 1,
		updatedAt: "2026-12-03T18:00:00.000Z"
	)
	let n2 = Note(
		id: "PREV_N2",
		slug: "reading-slowly",
		space: .note,
		title: "Notes on Reading Slowly",
		body: "The screen should feel like an unhurried sheet of paper.\n\nWhen nothing is wrong, sync is completely invisible.",
		rev: 2,
		updatedAt: "2026-12-02T14:00:00.000Z"
	)
	let cut = Note(
		id: "PREV_C1",
		slug: "on-craft",
		space: .cut,
		title: "Tools That Get Out of the Way",
		body: "Good software respects attention in HTML and CSS.\n\n- Keep one rhythm\n- Subtract chrome\n\n> Restraint is not the absence of capability, it is the absence of friction.\n\nKeep the surface calm so the words carry all the weight.",
		sourceURL: "https://example.org/essays/tools-that-get-out-of-the-way",
		author: "Jane Doe",
		publishedAt: "2026-11-28T12:00:00.000Z",
		rev: 3,
		updatedAt: "2026-12-01T09:00:00.000Z"
	)
	for n in [n1, n2, cut] {
		_ = try? db.saveLocalNote(
			n,
			patch: NotePatch(id: n.id, space: n.space, slug: n.slug, title: n.title, body: n.body, sourceURL: n.sourceURL, author: n.author, publishedAt: n.publishedAt)
		)
	}
	model.reloadLocalData()
	if let route { model.navigate(to: route) }
	if openPalette { model.openPalette() }
	return model
}

#Preview("Mac Notes List") {
	MacRootView(model: makeMacPreviewModel())
		.frame(width: 1100, height: 640)
}

#Preview("Mac Half Screen") {
	MacRootView(model: makeMacPreviewModel(), metrics: MacWindowMetrics(width: 756))
		.frame(width: 756, height: 640)
}

#Preview("Mac Half Screen Note") {
	MacRootView(model: makeMacPreviewModel(route: .note("PREV_C1", fromTrash: false)), metrics: MacWindowMetrics(width: 756))
		.frame(width: 756, height: 640)
}

#Preview("Mac Note") {
	MacRootView(model: makeMacPreviewModel(route: .note("PREV_N1", fromTrash: false)))
		.frame(width: 1100, height: 640)
}

#Preview("Mac Cut") {
	MacRootView(model: makeMacPreviewModel(route: .note("PREV_C1", fromTrash: false)))
		.frame(width: 1100, height: 640)
}

#Preview("Mac Command Palette") {
	MacRootView(model: makeMacPreviewModel(openPalette: true))
		.frame(width: 1100, height: 640)
}
#endif
#endif
