#if os(iOS)
import LichenCore
import LichenShared
import SwiftUI
import UIKit

struct PhoneRootView: View {
	@Bindable var model: AppModel

	@State private var containerSize: CGSize = CGSize(width: 393, height: 852)
	@State private var paletteDragOffset: CGFloat = 0
	@State private var isDraggingPalette: Bool = false
	@State private var backSwipeOffset: CGFloat = 0
	@State private var isSwipingBack: Bool = false
	@State private var isKeyboardUp: Bool = false
	/// Where a drag that began while typing started: it selects text or hides the keyboard, never opens the palette.
	@State private var typingDragStart: CGPoint?
	@State private var indexScrollAtTop: Bool = true
	@State private var detailScrollAtTop: Bool = true
	@Environment(\.scenePhase) private var scenePhase

	private var hasDetail: Bool {
		if case .list = model.currentRoute { return false }
		return true
	}

	var body: some View {
		ZStack(alignment: .top) {
			PhoneIndexLayer(
				model: model,
				activeTab: model.activeSpace,
				onScrollAtTopChanged: { indexScrollAtTop = $0 }
			)
			.zIndex(0)

			if hasDetail {
				PhoneDetailLayer(
					model: model,
					onScrollAtTopChanged: { detailScrollAtTop = $0 }
				)
				.offset(x: model.historyOpen ? 0 : max(0, backSwipeOffset))
				.zIndex(10)
			}

			if model.historyOpen, let note = model.activeNote {
				HistoryView(
					note: note,
					revisions: model.historyRevisions,
					selectedIndex: model.selectedRevisionIndex,
					isMac: false,
					onSelectIndex: { model.selectedRevisionIndex = $0 },
					onRestore: { model.restoreRevision($0) },
					onClose: { model.historyOpen = false }
				)
				.offset(x: max(0, backSwipeOffset))
				.zIndex(20)
			}

			PaletteView(model: model, isMac: false)
			.offset(y: computedPaletteOffsetY)
			.opacity(model.paletteOpen || isDraggingPalette ? 1 : 0)
			.allowsHitTesting(model.paletteOpen || isDraggingPalette)
			.zIndex(30)
		}
		.background(Color(.ground))
		.onGeometryChange(for: CGSize.self) { $0.size } action: { _, size in
			if size.width > 0 && size.height > 0 {
				containerSize = size
			}
		}
		.onChange(of: scenePhase) { _, phase in
			if phase != .active {
				resetActiveGestures()
			}
		}
		.onChange(of: model.currentRoute) { _, route in
			detailScrollAtTop = true
			resetActiveGestures()
			if case .list = route, model.focusPulse == nil {
				dismissKeyboard()
			}
		}
		.simultaneousGesture(unifiedGesture)
		.onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
			isKeyboardUp = true
		}
		.onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
			isKeyboardUp = false
		}
		.environment(model)
	}

	private func resetActiveGestures() {
		isDraggingPalette = false
		paletteDragOffset = 0
		isSwipingBack = false
		backSwipeOffset = 0
	}

	private var computedPaletteOffsetY: CGFloat {
		let h = max(1, containerSize.height)
		if isDraggingPalette {
			if model.paletteOpen {
				return min(0, max(-h, paletteDragOffset))
			} else {
				return min(0, max(-h, -h + paletteDragOffset))
			}
		}
		return model.paletteOpen ? 0 : -(h + 120)
	}

	private var unifiedGesture: some Gesture {
		DragGesture(minimumDistance: 10, coordinateSpace: .local)
			.onChanged { value in
				let dx = value.translation.width
				let dy = value.translation.height
				let startX = value.startLocation.x
				let startY = value.startLocation.y
				if isKeyboardUp && typingDragStart != value.startLocation {
					typingDragStart = value.startLocation
				}

				if isDraggingPalette {
					paletteDragOffset = dy
					return
				}
				if isSwipingBack {
					backSwipeOffset = max(0, dx)
					return
				}

				if model.paletteOpen && dy < -12 && abs(dy) > abs(dx) * 1.25 {
					dismissKeyboard()
					isDraggingPalette = true
					paletteDragOffset = dy
					return
				}

				// History only opens the palette from the top strip, so scrolling back up in it never does.
				let canPullPalette: Bool = if model.historyOpen {
					startY <= 56
				} else if hasDetail {
					startY <= 56 || detailScrollAtTop
				} else {
					startY <= 88 || indexScrollAtTop
				}
				if !model.paletteOpen && typingDragStart != value.startLocation && canPullPalette && dy > 16 && dy > abs(dx) * 1.4 {
					dismissKeyboard()
					model.recomputePaletteRows(isMac: false)
					isDraggingPalette = true
					paletteDragOffset = dy
					return
				}

				if !model.paletteOpen && (model.historyOpen || hasDetail) && startX <= 32 && dx > 12 && dx > abs(dy) * 1.3 {
					dismissKeyboard()
					isSwipingBack = true
					backSwipeOffset = dx
					return
				}
			}
			.onEnded { value in
				let settle = Animation.interactiveSpring(response: 0.24, dampingFraction: 0.92)
				if isDraggingPalette {
					let dy = value.translation.height
					let predictedY = value.predictedEndTranslation.height
					if model.paletteOpen {
						let shouldClose = -dy >= 56 || -predictedY >= 140
						withAnimation(settle) {
							isDraggingPalette = false
							paletteDragOffset = 0
							if shouldClose { model.closePalette() }
						}
					} else {
						let shouldOpen = dy >= 64 || predictedY >= 160
						withAnimation(settle) {
							isDraggingPalette = false
							paletteDragOffset = 0
							if shouldOpen { model.openPalette() }
						}
					}
				} else if isSwipingBack {
					let dx = value.translation.width
					let predictedX = value.predictedEndTranslation.width
					let shouldDismiss = dx >= 76 || predictedX >= 180
					if shouldDismiss {
						withAnimation(.easeOut(duration: 0.18)) {
							backSwipeOffset = containerSize.width
						} completion: {
							if model.historyOpen {
								model.historyOpen = false
							} else {
								model.exitToSpaceList()
							}
							isSwipingBack = false
							backSwipeOffset = 0
						}
					} else {
						withAnimation(settle) {
							isSwipingBack = false
							backSwipeOffset = 0
						}
					}
				}
			}
	}

	private func dismissKeyboard() {
		UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
	}
}

private struct PhoneIndexLayer: View {
	let model: AppModel
	let activeTab: SpaceTab
	let onScrollAtTopChanged: (Bool) -> Void

	var body: some View {
		VStack(spacing: 0) {
			ScrollView {
				VStack(alignment: .leading, spacing: 0) {
					if let indicator = model.topRightIndicator {
						Text(verbatim: indicator)
							.font(.kozo)
							.foregroundStyle(Color(.ink))
							.frame(maxWidth: .infinity, alignment: .trailing)
							.padding(.bottom, 12)
					}

					if activeTab == .trash {
						HStack(spacing: 12) {
							Text(verbatim: "trash")
								.foregroundStyle(Color(.ink))
							Text(verbatim: "kept 1 year")
								.foregroundStyle(Color(.muted))
						}
						.font(.kozo)
						.frame(minHeight: LichenMetrics.kozoRowHeight)
						.padding(.bottom, LichenMetrics.kozoRowHeight)
					}

					PhoneListContent(model: model, space: activeTab)

					if activeTab == .note || activeTab == .journal {
						Color.clear
							.frame(maxWidth: .infinity, minHeight: 180)
							.contentShape(Rectangle())
							.onTapGesture {
								switch activeTab {
								case .note: model.createNewNote(focus: .bodyEnd)
								case .journal: model.openOrCreateTodayJournal(focusBody: true)
								default: break
								}
							}
					}
				}
				.padding(.top, 36)
				.padding(.horizontal, 20)
				.padding(.bottom, 24)
			}
			.scrollIndicators(.hidden)
			.scrollDismissesKeyboard(.interactively)
			.onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y <= 4 } action: { _, atTop in
				onScrollAtTopChanged(atTop)
			}

			HStack(spacing: 16) {
				ForEach(SpaceTab.primaryTabs) { tab in
					Button {
						model.navigate(to: .list(tab))
					} label: {
						Text(verbatim: tab.stripLabel)
							.font(.kozo)
							.foregroundStyle(activeTab == tab ? Color(.ink) : Color(.muted))
							.frame(minHeight: 44)
					}
					.buttonStyle(.plain)
					if tab != SpaceTab.primaryTabs.last {
						Spacer(minLength: 0)
					}
				}
			}
			.padding(.horizontal, 20)
			.padding(.bottom, 6)
			.background(Color(.ground))
		}
		.background(Color(.ground))
	}
}

private struct PhoneListContent: View {
	let model: AppModel
	let space: SpaceTab

	var body: some View {
		let todayYMD = LichenDate.localDayString()

		switch space {
		case .note:
			if model.notesList.isEmpty {
				phoneEmptyActions(for: .note)
			} else {
				ForEach(model.notesList) { note in
					PhoneNoteRow(title: note.displayTitle, time: model.noteRelativeTimeLabels[note.id] ?? "") {
						model.navigate(to: .note(note.id, fromTrash: false))
					}
				}
			}

		case .journal:
			if model.journalList.isEmpty {
				phoneEmptyActions(for: .journal)
			} else {
				ForEach(model.journalList) { entry in
					let isToday = entry.slug == todayYMD
					let dayLabel = LichenDate.journalDayLabel(forYMD: entry.slug)
					Button {
						model.navigate(to: .note(entry.id, fromTrash: false))
					} label: {
						VStack(alignment: .leading, spacing: 0) {
							HStack {
								Text(verbatim: isToday ? "· \(dayLabel)" : dayLabel)
									.monospacedDigit()
									.foregroundStyle(isToday ? Color(.ink) : Color(.muted))
								Spacer()
								Text(verbatim: model.noteRelativeTimeLabels[entry.id] ?? "")
									.monospacedDigit()
									.foregroundStyle(Color(.muted))
							}
							.frame(minHeight: LichenMetrics.kozoRowHeight)
							Text(verbatim: entry.journalPreviewLine)
								.foregroundStyle(entry.hasJournalBody ? Color(.ink) : Color(.muted))
								.lineLimit(1)
								.frame(minHeight: LichenMetrics.kozoLineHeight, alignment: .leading)
						}
						.font(.kozo)
						.padding(.bottom, 12)
					}
					.buttonStyle(.plain)
				}
			}

		case .cut:
			if model.pendingClips.isEmpty && model.cutsList.isEmpty {
				phoneEmptyActions(for: .cut)
			} else {
				ForEach(model.pendingClips) { clip in
					VStack(alignment: .leading, spacing: 0) {
						HStack(alignment: .firstTextBaseline, spacing: 12) {
							Text(verbatim: clip.hostLabel)
								.foregroundStyle(clip.failedMessage == nil ? Color(.muted) : Color(.ink))
								.lineLimit(1)
							Spacer()
							if clip.failedMessage != nil {
								Button {
									model.retryPendingClip(id: clip.id)
								} label: {
									Text(verbatim: "retry")
										.foregroundStyle(Color(.ink))
								}
								.buttonStyle(.plain)
							} else {
								Text(verbatim: "clipping")
									.foregroundStyle(Color(.muted))
							}
						}
						.frame(minHeight: LichenMetrics.kozoLineHeight)
						if let err = clip.failedMessage {
							Text(verbatim: err)
								.foregroundStyle(Color(.muted))
								.lineLimit(1)
								.frame(minHeight: LichenMetrics.kozoLineHeight, alignment: .leading)
						}
					}
					.font(.kozo)
					.padding(.bottom, 24)
				}

				ForEach(model.cutsList) { cut in
					PhoneNoteRow(title: cut.isRead ? cut.displayTitle : "\(cut.displayTitle) ·", time: model.noteRelativeTimeLabels[cut.id] ?? "") {
						model.navigate(to: .note(cut.id, fromTrash: false))
					}
				}
			}

		case .trash:
			if model.trashList.isEmpty {
				Text(verbatim: "nothing in trash")
					.font(.kozo)
					.foregroundStyle(Color(.muted))
					.frame(minHeight: LichenMetrics.kozoRowHeight)
			} else {
				ForEach(model.trashList) { note in
					PhoneNoteRow(title: note.displayTitle, time: model.noteRelativeTimeLabels[note.id] ?? "", spacing: nil) {
						model.navigate(to: .note(note.id, fromTrash: true))
					}
				}
			}
		}
	}

	@ViewBuilder
	private func phoneEmptyActions(for space: SpaceTab) -> some View {
		ForEach(model.emptyActions(for: space)) { action in
			Button {
				model.runEmptyAction(id: action.id)
			} label: {
				Text(verbatim: "— \(action.title)")
					.font(.kozo)
					.foregroundStyle(Color(.ink))
					.frame(maxWidth: .infinity, minHeight: LichenMetrics.kozoRowHeight, alignment: .leading)
					.padding(.vertical, 5)
			}
			.buttonStyle(.plain)
		}
	}
}

private struct PhoneNoteRow: View {
	let title: String
	let time: String
	var spacing: CGFloat? = 16
	let onOpen: () -> Void

	var body: some View {
		Button(action: onOpen) {
			HStack(alignment: .firstTextBaseline, spacing: spacing) {
				Text(verbatim: title)
					.foregroundStyle(Color(.ink))
					.lineLimit(1)
				Spacer()
				Text(verbatim: time)
					.monospacedDigit()
					.foregroundStyle(Color(.muted))
			}
			.font(.kozo)
			.frame(minHeight: LichenMetrics.kozoRowHeight)
			.padding(.vertical, 5)
		}
		.buttonStyle(.plain)
	}
}

/// The only view that reads the live body, so a keystroke re-renders the editor and not the title above it.
private struct PhoneNoteBodyEditor: View {
	let model: AppModel
	let note: Note
	let isEditable: Bool

	var body: some View {
		PlainTextEditor(
			documentID: note.id,
			text: model.editorBody,
			isEditable: isEditable,
			shortensLinks: note.space != .cut,
			appearance: model.appearance,
			reloadNonce: model.editorReloadNonce,
			focusPulse: model.focusPulse,
			onTextChange: { model.updateEditorBody($0) }
		)
	}
}

private struct PhoneTitleField: View {
	let model: AppModel
	let isEditable: Bool

	var body: some View {
		InlineTitleField(
			text: model.editorTitle,
			style: .top,
			isEditable: isEditable,
			focusPulse: model.focusPulse,
			onChange: { model.updateEditorTitle($0) },
			onDropToBody: { model.requestFocus(.bodyStart) }
		)
	}
}

private struct PhoneScrollSnapshot: Equatable {
	let atTop: Bool
	let reachedBottom: Bool
}

private struct PhoneDetailLayer: View {
	@Bindable var model: AppModel
	let onScrollAtTopChanged: (Bool) -> Void

	var body: some View {
		let titleTop: CGFloat = model.topRightIndicator == nil ? 20 : 8
		VStack(spacing: 0) {
			if let indicator = model.topRightIndicator {
				Text(verbatim: indicator)
					.font(.kozo)
					.foregroundStyle(Color(.ink))
					.frame(maxWidth: .infinity, alignment: .trailing)
					.padding(.horizontal, 20)
					.padding(.top, 12)
			}

			// A note's title stays put above its body; a Cut's scrolls away with the article (below).
			if let note = model.activeNote, note.space != .cut {
				PhoneTitleField(model: model, isEditable: !note.isDeleted)
					.padding(.horizontal, 20)
					.padding(.top, titleTop)
					.padding(.bottom, 16)
			}

			ScrollView {
				VStack(alignment: .leading, spacing: 0) {
					if case .note = model.currentRoute, let note = model.activeNote {
						let isReadOnlyCut = note.space == .cut && !model.cutEditing
						let isEditable = !note.isDeleted && !isReadOnlyCut

						if note.isDeleted {
							Button {
								model.restoreNote(id: note.id)
							} label: {
								Text(verbatim: "— restore from trash")
									.font(.kozo)
									.foregroundStyle(Color(.ink))
									.frame(minHeight: LichenMetrics.kozoRowHeight)
							}
							.buttonStyle(.plain)
							.padding(.bottom, LichenMetrics.kozoRowHeight)
						}

						if note.space == .cut {
							PhoneTitleField(model: model, isEditable: isEditable)
								.padding(.bottom, LichenMetrics.kozoParagraphSpacing)
							CutInlineMetadataRow(
								author: note.author,
								sourceURL: note.sourceURL,
								publishedAt: note.publishedAt ?? note.updatedAt
							)
							.padding(.bottom, LichenMetrics.kozoRowHeight)
						}

						if isReadOnlyCut {
							MarkdownReaderView(markdown: model.editorBody)
						} else {
							PhoneNoteBodyEditor(model: model, note: note, isEditable: isEditable)
						}
					}
				}
				.padding(.horizontal, 20)
				.padding(.top, model.activeNote?.space == .cut ? titleTop : 4)
				.padding(.bottom, 72)
			}
			.scrollIndicators(.hidden)
			.onScrollGeometryChange(for: PhoneScrollSnapshot.self) { geo in
				PhoneScrollSnapshot(
					atTop: geo.contentOffset.y <= 4,
					reachedBottom: geo.contentSize.height > 0
						&& (geo.contentOffset.y + geo.containerSize.height >= geo.contentSize.height - 48)
				)
			} action: { _, snap in
				onScrollAtTopChanged(snap.atTop)
				if snap.reachedBottom,
				   let note = model.activeNote,
				   note.space == .cut,
				   !note.isDeleted,
				   !model.cutEditing,
				   !note.isRead
				{
					model.setNoteRead(id: note.id, read: true)
				}
			}
			.scrollDismissesKeyboard(.interactively)
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity)
		.background(Color(.ground))
	}
}

#if DEBUG
#Preview("iOS Notes Index") {
	PhoneRootView(model: makePreviewModel())
}

#Preview("iOS Cut") {
	PhoneRootView(model: makePreviewModel(route: .note("PREV_C1", fromTrash: false)))
}

#Preview("iOS Palette") {
	PhoneRootView(model: makePreviewModel(openPalette: true))
}
#endif
#endif
