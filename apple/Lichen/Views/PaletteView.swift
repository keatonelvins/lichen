import LichenCore
import LichenShared
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Unified palette (`⌘K` on Mac; Spotlight-like swipe-down sheet on iOS).
/// Uses a muted `>` in the left track, search-or-create autocomplete, strict three-colour selection,
/// and zero underline on non-link buttons.
struct PaletteView: View {
	@Bindable var model: AppModel
	let isMac: Bool
	let isCompact: Bool
	let showBalancingRightTrack: Bool

	@State private var queryFocusTrigger = 0
	@State private var promptFocusTrigger = 0
	@FocusState private var tokenFocused: Bool

	var body: some View {
		if isMac {
			macPalette
		} else {
			phonePalette
		}
	}

	// MARK: - macOS Hard-Cut Spine Palette

	private var macPalette: some View {
		ScrollView {
			VStack(alignment: .leading, spacing: 0) {
				switch model.paletteSubmode {
				case .root:
					macRootContent
				case .promptClipURL:
					macClipPrompt
				case .promptConnectServer:
					macConnectPrompt
				}
			}
			.padding(.top, LichenMetrics.topSilence)
			.padding(.bottom, LichenMetrics.bottomSilence)
			.padding(.horizontal, LichenMetrics.spineMargin)
		}
		.scrollIndicators(.hidden)
		.frame(maxWidth: .infinity, maxHeight: .infinity)
		.background(Color(.ground))
		.tint(Color(.ink))
		.onAppear {
			model.recomputePaletteRows(isMac: true)
			if model.paletteSubmode == .root {
				queryFocusTrigger += 1
			} else if model.paletteSubmode == .promptClipURL {
				promptFocusTrigger += 1
			} else {
				tokenFocused = true
			}
		}
		.onChange(of: model.paletteQuery) { _, _ in
			model.recomputePaletteRows(isMac: true)
		}
		.onChange(of: model.paletteSubmode) { _, submode in
			switch submode {
			case .root:
				queryFocusTrigger += 1
			case .promptClipURL:
				promptFocusTrigger += 1
			case .promptConnectServer:
				tokenFocused = true
			}
		}
	}

	private var macRootContent: some View {
		VStack(alignment: .leading, spacing: 0) {
			SpineRow(
				isCompact: isCompact,
				showBalancingRightTrack: showBalancingRightTrack,
				compactMeta: .before,
				metaAlignment: .top
			) {
				Text(verbatim: ">")
					.foregroundStyle(Color(.muted))
					.padding(.top, 2)
			} body: {
				LichenInputField(
					text: model.paletteQuery,
					placeholder: "...",
					ghostSuffix: model.paletteAutocompleteSuffix,
					alignment: .leading,
					isMultiline: false,
					focusTrigger: queryFocusTrigger,
					onChange: { model.paletteQuery = $0 },
					onSubmit: {
						if model.paletteRows.indices.contains(model.paletteCursorIndex) {
							model.runPaletteRow(model.paletteRows[model.paletteCursorIndex])
						}
					},
					onTab: {
						let suffix = model.paletteAutocompleteSuffix
						guard !suffix.isEmpty else { return false }
						model.paletteQuery += suffix
						return true
					}
				)
			}
			.frame(minHeight: LichenMetrics.kozoRowHeight)
			.padding(.bottom, LichenMetrics.kozoRowHeight)

			let activeRowID: String? = model.paletteRows.indices.contains(model.paletteCursorIndex)
				? model.paletteRows[model.paletteCursorIndex].id
				: nil
			LazyVStack(alignment: .leading, spacing: 0) {
				ForEach(model.paletteRows) { row in
					SpineRow(
						isCompact: isCompact,
						showBalancingRightTrack: showBalancingRightTrack,
						hasCursor: row.id == activeRowID,
						compactMeta: .after
					) {
						Text(verbatim: row.meta)
							.monospacedDigit()
							.foregroundStyle(Color(.muted))
					} body: {
						Button {
							model.runPaletteRow(row)
						} label: {
							VStack(alignment: .leading, spacing: 0) {
								Text(verbatim: row.title)
									.font(.kozo)
									.foregroundStyle(Color(.ink))
									.lineLimit(1)
									.frame(minHeight: LichenMetrics.kozoRowHeight, alignment: .leading)
								if let sub = row.subtitle, !sub.isEmpty {
									Text(verbatim: sub)
										.font(.kozo)
										.foregroundStyle(Color(.muted))
										.lineLimit(1)
										.frame(minHeight: LichenMetrics.kozoRowHeight, alignment: .leading)
								}
							}
							.frame(maxWidth: .infinity, alignment: .leading)
						}
						.buttonStyle(.plain)
					}
					.frame(minHeight: LichenMetrics.kozoRowHeight)
				}
			}
		}
	}

	private var macClipPrompt: some View {
		VStack(alignment: .leading, spacing: 24) {
			SpineRow(
				isCompact: isCompact,
				showBalancingRightTrack: showBalancingRightTrack,
				metaAlignment: .top
			) {
				Text(verbatim: "clip url")
					.foregroundStyle(Color(.muted))
					.padding(.top, 2)
			} body: {
				LichenInputField(
					text: model.palettePromptValue,
					placeholder: "https://example.com/article",
					alignment: .leading,
					isMultiline: false,
					focusTrigger: promptFocusTrigger,
					onChange: { model.palettePromptValue = $0 },
					onSubmit: {
						model.clipURL(model.palettePromptValue)
					}
				)
			}
			.frame(minHeight: LichenMetrics.kozoRowHeight)

			if let err = model.paletteErrorMessage {
				SpineRow(isCompact: isCompact, showBalancingRightTrack: showBalancingRightTrack) {
					Text(verbatim: "failed")
						.foregroundStyle(Color(.ink))
				} body: {
					Text(verbatim: err)
						.font(.kozo)
						.foregroundStyle(Color(.muted))
				}
				.frame(minHeight: LichenMetrics.kozoRowHeight)
			}
		}
	}

	private var connectionStatus: String {
		guard model.isConnected else { return "not connected" }
		return switch model.syncStatus {
		case .nominal: "synced"
		case .offline: "offline"
		case .unsynced: "unsynced changes"
		case .unauthorized: "token rejected"
		}
	}

	private func saveConnection() {
		model.saveServerConnection(urlString: model.paletteServerURLValue, token: model.paletteServerTokenValue)
	}

	private var tokenPlaceholder: Text {
		model.isConnected
			? Text(verbatim: "••••••••").foregroundStyle(Color(.ink))
			: Text(verbatim: "bearer token").foregroundStyle(Color(.muted))
	}

	private var macConnectPrompt: some View {
		VStack(alignment: .leading, spacing: 24) {
			SpineRow(isCompact: isCompact, showBalancingRightTrack: showBalancingRightTrack) {
				Text(verbatim: "status")
					.foregroundStyle(Color(.muted))
			} body: {
				Text(verbatim: connectionStatus)
					.font(.kozo)
					.foregroundStyle(Color(.ink))
			}
			.frame(minHeight: LichenMetrics.kozoRowHeight)

			SpineRow(
				isCompact: isCompact,
				showBalancingRightTrack: showBalancingRightTrack,
				metaAlignment: .top
			) {
				Text(verbatim: "server url")
					.foregroundStyle(Color(.muted))
					.padding(.top, 2)
			} body: {
				LichenInputField(
					text: model.paletteServerURLValue,
					placeholder: "https://lichen.keatonelvins.com",
					alignment: .leading,
					isMultiline: false,
					onChange: { model.paletteServerURLValue = $0 },
					onSubmit: saveConnection
				)
			}
			.frame(minHeight: LichenMetrics.kozoRowHeight)

			SpineRow(isCompact: isCompact, showBalancingRightTrack: showBalancingRightTrack) {
				Text(verbatim: "token")
					.foregroundStyle(Color(.muted))
			} body: {
				SecureField(
					"",
					text: $model.paletteServerTokenValue,
					prompt: tokenPlaceholder
				)
				.textFieldStyle(.plain)
				.font(.kozo)
				.foregroundStyle(Color(.ink))
				.focused($tokenFocused)
				.onSubmit(saveConnection)
			}
			.frame(minHeight: LichenMetrics.kozoRowHeight)

			if let err = model.paletteErrorMessage {
				SpineRow(isCompact: isCompact, showBalancingRightTrack: showBalancingRightTrack) {
					Text(verbatim: "failed")
						.foregroundStyle(Color(.ink))
				} body: {
					Text(verbatim: err)
						.font(.kozo)
						.foregroundStyle(Color(.muted))
				}
				.frame(minHeight: LichenMetrics.kozoRowHeight)
			}
		}
	}

	// MARK: - iOS Spotlight-Like Swipe-Down Palette

	private var phonePalette: some View {
		VStack(spacing: 0) {
			switch model.paletteSubmode {
			case .root:
				phoneRootContent
			case .promptClipURL:
				phoneClipPrompt
			case .promptConnectServer:
				phoneConnectPrompt
			}
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity)
		.background(Color(.ground))
		.onChange(of: model.paletteOpen) { _, open in
			if open {
				model.recomputePaletteRows(isMac: false)
				switch model.paletteSubmode {
				case .root:
					queryFocusTrigger += 1
				case .promptClipURL:
					promptFocusTrigger += 1
				case .promptConnectServer:
					tokenFocused = true
				}
			} else {
				// Palette stays mounted off-screen on iOS, so explicitly clear its focus on close
				// or the keyboard stays frozen over the underlying screen (e.g. after delete note).
				queryFocusTrigger = 0
				promptFocusTrigger = 0
				tokenFocused = false
				#if os(iOS)
				if model.focusPulse == nil {
					UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
				}
				#endif
			}
		}
		.onChange(of: model.paletteQuery) { _, _ in
			model.recomputePaletteRows(isMac: false)
		}
		.onChange(of: model.paletteSubmode) { _, submode in
			guard model.paletteOpen else { return }
			switch submode {
			case .root:
				queryFocusTrigger += 1
			case .promptClipURL:
				promptFocusTrigger += 1
			case .promptConnectServer:
				tokenFocused = true
			}
		}
	}

	private var phoneRootContent: some View {
		let isSearching = !model.paletteQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
		let allActions = model.currentPaletteActions()
		let contextActions = allActions.filter { $0.scope == .context }
		let globalActions = allActions.filter { $0.scope == .global }

		return VStack(spacing: 0) {
			ScrollView {
				VStack(alignment: .leading, spacing: 0) {
					if isSearching {
						Spacer(minLength: 24)
						VStack(alignment: .leading, spacing: 0) {
							ForEach(model.paletteRows) { row in
								Button {
									model.runPaletteRow(row)
								} label: {
									HStack(alignment: .firstTextBaseline, spacing: 16) {
										VStack(alignment: .leading, spacing: 0) {
											Text(verbatim: row.title)
												.font(.kozo)
												.foregroundStyle(Color(.ink))
												.lineLimit(1)
												.frame(minHeight: LichenMetrics.kozoRowHeight, alignment: .leading)
											if let sub = row.subtitle, !sub.isEmpty {
												Text(verbatim: sub)
													.font(.kozo)
													.foregroundStyle(Color(.muted))
													.lineLimit(1)
													.frame(minHeight: LichenMetrics.kozoRowHeight, alignment: .leading)
											}
										}
										Spacer()
										if !row.meta.isEmpty {
											Text(verbatim: row.meta)
												.font(.kozo)
												.monospacedDigit()
												.foregroundStyle(Color(.muted))
										}
									}
									.padding(.vertical, 6)
								}
								.buttonStyle(.plain)
							}
						}
					} else {
						VStack(alignment: .leading, spacing: 0) {
							ForEach(model.paletteRows) { row in
								Button {
									model.runPaletteRow(row)
								} label: {
									HStack {
										Text(verbatim: row.title)
											.font(.kozo)
											.foregroundStyle(Color(.ink))
											.lineLimit(1)
										Spacer()
										Text(verbatim: row.meta)
											.font(.kozo)
											.monospacedDigit()
											.foregroundStyle(Color(.muted))
									}
									.frame(minHeight: LichenMetrics.kozoRowHeight)
									.padding(.vertical, 6)
								}
								.buttonStyle(.plain)
							}
						}
					}
				}
				.padding(.horizontal, 20)
				.padding(.top, 24)
				.padding(.bottom, 16)
			}
			.scrollIndicators(.hidden)

			if !isSearching {
				VStack(alignment: .leading, spacing: 24) {
					if !contextActions.isEmpty {
						PhoneActionGrid(actions: contextActions, isInk: true) { action in
							model.executeAction(action)
						}
					}
					PhoneActionGrid(actions: globalActions, isInk: false) { action in
						model.executeAction(action)
					}
				}
				.padding(.horizontal, 20)
				.padding(.bottom, 16)
			}

			HStack(alignment: .firstTextBaseline, spacing: 10) {
				Text(verbatim: ">")
					.font(.kozo)
					.foregroundStyle(Color(.muted))
				LichenInputField(
					text: model.paletteQuery,
					placeholder: "...",
					ghostSuffix: model.paletteAutocompleteSuffix,
					alignment: .leading,
					isMultiline: false,
					focusTrigger: queryFocusTrigger,
					onChange: { model.paletteQuery = $0 },
					onSubmit: {
						if let first = model.paletteRows.first {
							model.runPaletteRow(first)
						}
					}
				)
			}
			.accessibilityLabel("search or action")
			.padding(.horizontal, 20)
			.frame(minHeight: 48)
			.padding(.bottom, 12)
		}
	}

	private var phoneClipPrompt: some View {
		VStack(spacing: 0) {
			HStack {
				Text(verbatim: "clip url")
					.font(.kozo)
					.foregroundStyle(Color(.muted))
				Spacer()
				Button {
					model.paletteSubmode = .root
				} label: {
					Text(verbatim: "back")
						.font(.kozo)
						.foregroundStyle(Color(.muted))
				}
				.buttonStyle(.plain)
			}
			.padding(.horizontal, 20)
			.padding(.top, 20)

			Spacer()

			VStack(spacing: 24) {
				LichenInputField(
					text: model.palettePromptValue,
					placeholder: "https://example.com/article",
					alignment: .center,
					isMultiline: true,
					focusTrigger: promptFocusTrigger,
					onChange: { model.palettePromptValue = $0 },
					onSubmit: {
						model.clipURL(model.palettePromptValue)
					}
				)

				if let err = model.paletteErrorMessage {
					Text(verbatim: err)
						.font(.kozo)
						.foregroundStyle(Color(.muted))
						.multilineTextAlignment(.center)
				}
			}
			.padding(.horizontal, 24)
			.padding(.bottom, 72)

			Spacer()
		}
	}

	private var phoneConnectPrompt: some View {
		VStack(alignment: .leading, spacing: 24) {
			HStack {
				Text(verbatim: model.isConnected ? "server settings" : "connect server")
					.font(.kozo)
					.foregroundStyle(Color(.muted))
				Spacer()
				Button {
					model.paletteSubmode = .root
				} label: {
					Text(verbatim: "back")
						.font(.kozo)
						.foregroundStyle(Color(.muted))
				}
				.buttonStyle(.plain)
			}

			Text(verbatim: connectionStatus)
				.font(.kozo)
				.foregroundStyle(Color(.ink))

			LichenInputField(
				text: model.paletteServerURLValue,
				placeholder: "https://lichen.keatonelvins.com",
				alignment: .leading,
				isMultiline: false,
				onChange: { model.paletteServerURLValue = $0 },
				onSubmit: saveConnection
			)

			SecureField(
				"",
				text: $model.paletteServerTokenValue,
				prompt: tokenPlaceholder
			)
			.textFieldStyle(.plain)
			.font(.kozo)
			.foregroundStyle(Color(.ink))
			.focused($tokenFocused)
			.onSubmit(saveConnection)

			if let err = model.paletteErrorMessage {
				Text(verbatim: err)
					.font(.kozo)
					.foregroundStyle(Color(.muted))
			}

			Spacer()
		}
		.padding(20)
	}
}

private struct PhoneActionGrid: View {
	let actions: [PaletteAction]
	let isInk: Bool
	let onRun: (PaletteAction) -> Void

	private let columns = [
		GridItem(.flexible(), alignment: .leading),
		GridItem(.flexible(), alignment: .leading),
	]

	var body: some View {
		LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
			ForEach(actions) { action in
				Button {
					onRun(action)
				} label: {
					Text(verbatim: action.title)
						.font(.kozo)
						.foregroundStyle(isInk ? Color(.ink) : Color(.muted))
						.frame(maxWidth: .infinity, minHeight: LichenMetrics.kozoRowHeight, alignment: .leading)
				}
				.buttonStyle(.plain)
			}
		}
	}
}
