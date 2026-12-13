import LichenCore
import LichenShared
import SwiftUI

/// File history & word-level snapshot diff screen (`⌘⇧H` on Mac, sheet on iOS).
/// Opens with the note title, labels snapshots by source and word delta (never `rev N`),
/// uses margin marks instead of `+`/`-` beside content, and keeps underline strictly for links.
struct HistoryView: View {
	let note: Note
	let revisions: [NoteRevision]
	let selectedIndex: Int
	let isMac: Bool
	let isCompact: Bool
	let showBalancingRightTrack: Bool
	let onSelectIndex: (Int) -> Void
	let onRestore: (NoteRevision) -> Void
	let onClose: () -> Void

	@State private var sizeLabelsByID: [String: String] = [:]

	private var sizeCacheKey: String {
		"\(note.id)|\(note.body.hashValue)|\(revisions.map(\.id).joined(separator: ","))"
	}

	private var selectedRevision: NoteRevision? {
		revisions.indices.contains(selectedIndex) ? revisions[selectedIndex] : nil
	}

	var body: some View {
		Group {
			if isMac {
				macLayout
			} else {
				phoneLayout
			}
		}
		.task(id: sizeCacheKey) {
			let labels = await Self.sizeLabels(currentBody: note.body, revisions: revisions)
			// A newer history (the server's reply) restarts this task; only its labels may land.
			if !Task.isCancelled { sizeLabelsByID = labels }
		}
	}

	/// One word diff per revision, kept off the main actor so a long history opens without a hitch.
	@concurrent
	private static func sizeLabels(currentBody: String, revisions: [NoteRevision]) async -> [String: String] {
		var labels: [String: String] = Dictionary(minimumCapacity: revisions.count)
		for revision in revisions where !Task.isCancelled {
			labels[revision.id] = TextDiff.revisionSizeLabel(currentBody: currentBody, revision: revision)
		}
		return labels
	}

	private var macLayout: some View {
		ScrollView {
			VStack(alignment: .leading, spacing: 0) {
				SpineRow(isCompact: isCompact, showBalancingRightTrack: showBalancingRightTrack) {
					Text(verbatim: "history")
						.foregroundStyle(Color(.muted))
				} body: {
					Text(verbatim: note.displayTitle)
						.font(.kozo)
						.foregroundStyle(Color(.ink))
				}
				.frame(minHeight: LichenMetrics.kozoRowHeight)
				.padding(.bottom, LichenMetrics.kozoRowHeight)

				if revisions.isEmpty {
					SpineRow(isCompact: isCompact, showBalancingRightTrack: showBalancingRightTrack) {
						Color.clear.frame(height: 1)
					} body: {
						Text(verbatim: "no prior snapshots")
							.font(.kozo)
							.foregroundStyle(Color(.muted))
					}
					.frame(minHeight: LichenMetrics.kozoRowHeight)
				} else {
					VStack(alignment: .leading, spacing: 0) {
						ForEach(revisions.indices, id: \.self) { idx in
							let rev = revisions[idx]
							let sizeLabel = sizeLabelsByID[rev.id] ?? ""
							let dateLabel = LichenDate.compactRelativeLabel(from: rev.createdAt)
							SpineRow(
								isCompact: isCompact,
								showBalancingRightTrack: showBalancingRightTrack,
								hasCursor: idx == selectedIndex,
								compactMeta: .after
							) {
								Text(verbatim: dateLabel)
									.monospacedDigit()
									.foregroundStyle(Color(.muted))
							} body: {
								Button {
									onSelectIndex(idx)
								} label: {
									Text(verbatim: "\(rev.source.rawValue)  \(sizeLabel)")
										.font(.kozo)
										.monospacedDigit()
										.foregroundStyle(idx == selectedIndex ? Color(.ink) : Color(.muted))
										.frame(maxWidth: .infinity, alignment: .leading)
								}
								.buttonStyle(.plain)
							}
							.frame(minHeight: LichenMetrics.kozoRowHeight)
						}
					}
					.padding(.bottom, LichenMetrics.kozoRowHeight)

					if let rev = selectedRevision {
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
								onRestore(rev)
							} label: {
								Text(verbatim: "restore snapshot")
									.font(.kozo)
									.foregroundStyle(Color(.ink))
									.frame(maxWidth: .infinity, alignment: .leading)
							}
							.buttonStyle(.plain)
						}
						.frame(minHeight: LichenMetrics.kozoRowHeight)
						.padding(.bottom, LichenMetrics.kozoRowHeight)

						WordDiffBlock(
							currentBody: note.body,
							revision: rev,
							isMac: true,
							isCompact: isCompact,
							showBalancingRightTrack: showBalancingRightTrack
						)
					}
				}
			}
			.padding(.top, LichenMetrics.topSilence)
			.padding(.bottom, LichenMetrics.bottomSilence)
			.padding(.horizontal, LichenMetrics.spineMargin)
		}
		.scrollIndicators(.hidden)
		.background(Color(.ground))
	}

	private var phoneLayout: some View {
		VStack(spacing: 0) {
			HStack(alignment: .firstTextBaseline) {
				Text(verbatim: note.displayTitle)
					.font(.kozo)
					.foregroundStyle(Color(.ink))
					.lineLimit(1)
				Spacer()
				Button {
					onClose()
				} label: {
					Text(verbatim: "done")
						.font(.kozo)
						.foregroundStyle(Color(.muted))
				}
				.buttonStyle(.plain)
			}
			.padding(.horizontal, 20)
			.padding(.top, 20)
			.padding(.bottom, 24)

			ScrollView {
				VStack(alignment: .leading, spacing: 24) {
					if revisions.isEmpty {
						Text(verbatim: "no prior snapshots")
							.font(.kozo)
							.foregroundStyle(Color(.muted))
					} else {
						VStack(alignment: .leading, spacing: 0) {
							ForEach(revisions.indices, id: \.self) { idx in
								let rev = revisions[idx]
								let sizeLabel = sizeLabelsByID[rev.id] ?? ""
								let dateLabel = LichenDate.compactRelativeLabel(from: rev.createdAt)
								Button {
									onSelectIndex(idx)
								} label: {
									HStack(alignment: .firstTextBaseline, spacing: 12) {
										Text(verbatim: idx == selectedIndex ? "— \(rev.source.rawValue)  \(sizeLabel)" : "  \(rev.source.rawValue)  \(sizeLabel)")
											.monospacedDigit()
											.foregroundStyle(idx == selectedIndex ? Color(.ink) : Color(.muted))
										Spacer()
										Text(verbatim: dateLabel)
											.monospacedDigit()
											.foregroundStyle(Color(.muted))
									}
									.font(.kozo)
									.frame(minHeight: LichenMetrics.kozoRowHeight)
									.padding(.vertical, 4)
								}
								.buttonStyle(.plain)
							}
						}

						if let rev = selectedRevision {
							Button {
								onRestore(rev)
							} label: {
								Text(verbatim: "— restore snapshot")
									.font(.kozo)
									.foregroundStyle(Color(.ink))
									.frame(minHeight: LichenMetrics.kozoRowHeight)
							}
							.buttonStyle(.plain)

							WordDiffBlock(
								currentBody: note.body,
								revision: rev,
								isMac: false,
								isCompact: true,
								showBalancingRightTrack: false
							)
						}
					}
				}
				.padding(.horizontal, 20)
				.padding(.bottom, 72)
			}
			.scrollIndicators(.hidden)
		}
		.background(Color(.ground))
	}
}

private struct DiffKey: Equatable {
	let revisionID: String
	let currentBody: String
	let targetBody: String
}

private struct WordDiffBlock: View {
	let currentBody: String
	let revision: NoteRevision
	let isMac: Bool
	let isCompact: Bool
	let showBalancingRightTrack: Bool

	@State private var lines: [WordDiffLine] = []

	private var diffKey: DiffKey {
		DiffKey(revisionID: revision.id, currentBody: currentBody, targetBody: revision.body)
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			ForEach(lines) { line in
				if isMac && !isCompact {
					SpineRow(isCompact: isCompact, showBalancingRightTrack: showBalancingRightTrack) {
						marginMark(for: line)
					} body: {
						diffLineText(line)
					}
					.frame(minHeight: LichenMetrics.kozoLineHeight)
					.padding(.bottom, LichenMetrics.kozoParagraphSpacing)
				} else {
					HStack(alignment: .top, spacing: 10) {
						marginMark(for: line)
							.frame(width: 6, alignment: .center)
							.padding(.top, 4)
						diffLineText(line)
					}
					.frame(minHeight: LichenMetrics.kozoLineHeight)
					.padding(.bottom, LichenMetrics.kozoParagraphSpacing)
				}
			}
		}
		.task(id: diffKey) {
			lines = TextDiff.historyWordDiff(currentBody: currentBody, revision: revision)
		}
	}

	@ViewBuilder
	private func marginMark(for line: WordDiffLine) -> some View {
		if line.hasAdditions {
			Rectangle()
				.fill(Color(.ink))
				.frame(width: 2, height: 14)
		} else if line.hasDeletions {
			Text(verbatim: "·")
				.font(.kozo)
				.foregroundStyle(Color(.muted))
		} else {
			Color.clear.frame(width: 2, height: 1)
		}
	}

	private func diffLineText(_ line: WordDiffLine) -> some View {
		let attributed = buildAttributedLine(line)
		return Text(attributed)
			.font(.kozo)
			.lines(.kozo)
			.frame(maxWidth: .infinity, alignment: .leading)
	}

	private func buildAttributedLine(_ line: WordDiffLine) -> AttributedString {
		if line.spans.isEmpty || (line.spans.count == 1 && line.spans[0].text.isEmpty) {
			return AttributedString("\u{00A0}")
		}
		var combined = AttributedString()
		for span in line.spans {
			let text = span.text.isEmpty ? "\u{00A0}" : span.text
			var part = AttributedString(text)
			switch span.kind {
			case .same:
				part.foregroundColor = Color(.muted)
			case .add:
				part.foregroundColor = Color(.ink)
			case .del:
				part.foregroundColor = Color(.muted)
				part.strikethroughStyle = .single
			}
			combined.append(part)
		}
		return combined
	}
}
