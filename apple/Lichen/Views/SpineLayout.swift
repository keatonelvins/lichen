import SwiftUI

/// Symmetric macOS 3-track spine (`13ch | 70ch | 13ch` with `40pt` column gaps and `48pt` top silence).
/// - `>= 1024pt` (the whole spine fits): 3 tracks, the body centred at full measure.
/// - `< 1024pt`: one column as on iPhone, the meta placed by `compactMeta`. At the switch the body is
///   already where the stacked layout centres it, so the text neither moves sideways nor re-wraps.
///
/// Both arrangements are one `Layout` over the same two subviews, so crossing the switch moves the
/// meta and body without remounting them: an editor keeps its caret, focus, and undo history.
struct SpineRow<Meta: View, BodyContent: View>: View {
	enum CompactMeta { case above, before, after }

	let isCompact: Bool
	let showBalancingRightTrack: Bool
	let hasCursor: Bool
	let compactMeta: CompactMeta
	let metaAlignment: VerticalAlignment
	@ViewBuilder let meta: Meta
	@ViewBuilder let bodyContent: BodyContent

	init(
		isCompact: Bool = false,
		showBalancingRightTrack: Bool = true,
		hasCursor: Bool = false,
		compactMeta: CompactMeta = .above,
		metaAlignment: VerticalAlignment = .firstTextBaseline,
		@ViewBuilder meta: () -> Meta,
		@ViewBuilder body: () -> BodyContent
	) {
		self.isCompact = isCompact
		self.showBalancingRightTrack = showBalancingRightTrack
		self.hasCursor = hasCursor
		self.compactMeta = compactMeta
		self.metaAlignment = metaAlignment
		self.meta = meta()
		self.bodyContent = body()
	}

	var body: some View {
		SpineTracks(arrangement: arrangement, metaAlignment: metaAlignment) {
			meta
				.font(.kozo)
				.multilineTextAlignment(isCompact ? .leading : .trailing)
				// `.primary` is the style already in force, so only the compact meta is forced muted.
				.foregroundStyle(isCompact ? AnyShapeStyle(Color(.muted)) : AnyShapeStyle(.primary))

			bodyContent
				.frame(maxWidth: .infinity, alignment: .leading)

			if hasCursor {
				GutterDash()
			}
		}
	}

	private var arrangement: SpineTracks.Arrangement {
		guard isCompact else { return .tracks(balanced: showBalancingRightTrack) }
		return switch compactMeta {
		case .above: .stacked
		case .before: .metaLeading
		case .after: .metaTrailing
		}
	}
}

/// Places a spine row's meta, body, and optional cursor dash (in that order) for every arrangement.
struct SpineTracks: Layout {
	enum Arrangement: Equatable {
		/// `13ch | 70ch | 13ch`; the balancing right track gives way before the body narrows.
		case tracks(balanced: Bool)
		/// Meta above the body, one column of at most `70ch`.
		case stacked
		/// Meta at its own width before or after the body on one row.
		case metaLeading, metaTrailing
	}

	let arrangement: Arrangement
	let metaAlignment: VerticalAlignment

	private static let compactGap: CGFloat = 16
	/// The dash sits this far left of the text column and this far down its first line.
	private static let dashOffset = CGPoint(x: -20, y: LichenMetrics.kozoRowHeight / 2)

	private struct Slot {
		var origin: CGPoint = .zero
		var proposal: ProposedViewSize = .unspecified
	}

	private struct Plan {
		var meta = Slot()
		var body = Slot()
		var dash = CGPoint.zero
		var height: CGFloat = 0
	}

	func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
		let width = proposal.width ?? idealWidth
		return CGSize(width: width, height: plan(width: width, subviews: subviews).height)
	}

	func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
		guard subviews.count >= 2 else { return }
		let plan = plan(width: bounds.width, subviews: subviews)
		let place = { (subview: LayoutSubview, slot: Slot) in
			subview.place(
				at: CGPoint(x: bounds.minX + slot.origin.x, y: bounds.minY + slot.origin.y),
				proposal: slot.proposal
			)
		}
		place(subviews[0], plan.meta)
		place(subviews[1], plan.body)
		if subviews.count > 2 {
			subviews[2].place(
				at: CGPoint(x: bounds.minX + plan.dash.x, y: bounds.minY + plan.dash.y),
				proposal: .unspecified
			)
		}
	}

	private var idealWidth: CGFloat {
		switch arrangement {
		case .tracks: LichenMetrics.measureWidth + 2 * (LichenMetrics.columnGap + LichenMetrics.metaTrackWidth)
		default: LichenMetrics.measureWidth
		}
	}

	private func plan(width: CGFloat, subviews: Subviews) -> Plan {
		guard subviews.count >= 2 else { return Plan() }
		let meta = subviews[0]
		let content = subviews[1]
		var plan = Plan()

		switch arrangement {
		case .tracks(let balanced):
			let lead = LichenMetrics.metaTrackWidth + LichenMetrics.columnGap
			let bodyWidth = min(LichenMetrics.measureWidth, max(0, width - lead))
			let rightTrack = balanced ? min(lead, max(0, width - lead - bodyWidth)) : 0
			let x0 = max(0, (width - lead - bodyWidth - rightTrack) / 2)

			plan.meta.proposal = ProposedViewSize(width: LichenMetrics.metaTrackWidth, height: nil)
			plan.body.proposal = ProposedViewSize(width: bodyWidth, height: nil)
			let metaSize = meta.sizeThatFits(plan.meta.proposal)
			// Flush right in its track.
			plan.meta.origin.x = x0 + LichenMetrics.metaTrackWidth - metaSize.width
			plan.body.origin.x = x0 + lead
			alignRow(&plan, meta: meta, content: content)
			plan.dash = CGPoint(x: plan.body.origin.x + Self.dashOffset.x, y: plan.body.origin.y + Self.dashOffset.y)

		case .stacked:
			let column = min(width, LichenMetrics.measureWidth)
			let x0 = (width - column) / 2
			plan.meta.proposal = ProposedViewSize(width: column, height: nil)
			plan.body.proposal = plan.meta.proposal
			let metaHeight = meta.sizeThatFits(plan.meta.proposal).height
			plan.meta.origin = CGPoint(x: x0, y: 0)
			plan.body.origin = CGPoint(x: x0, y: metaHeight)
			plan.height = metaHeight + content.sizeThatFits(plan.body.proposal).height
			plan.dash = CGPoint(x: x0 + Self.dashOffset.x, y: Self.dashOffset.y)

		case .metaLeading, .metaTrailing:
			let column = min(width, LichenMetrics.measureWidth)
			let x0 = (width - column) / 2
			let metaWidth = meta.sizeThatFits(.unspecified).width
			let bodyWidth = max(0, column - metaWidth - Self.compactGap)
			plan.body.proposal = ProposedViewSize(width: bodyWidth, height: nil)
			if arrangement == .metaLeading {
				plan.meta.origin.x = x0
				plan.body.origin.x = x0 + metaWidth + Self.compactGap
			} else {
				plan.body.origin.x = x0
				plan.meta.origin.x = x0 + column - metaWidth
			}
			alignRow(&plan, meta: meta, content: content)
			plan.dash = CGPoint(x: x0 + Self.dashOffset.x, y: Self.dashOffset.y)
		}
		return plan
	}

	/// Sets the meta and body side by side on `metaAlignment`, as an `HStack` would.
	private func alignRow(_ plan: inout Plan, meta: LayoutSubview, content: LayoutSubview) {
		let metaDimensions = meta.dimensions(in: plan.meta.proposal)
		let bodyDimensions = content.dimensions(in: plan.body.proposal)
		let line = max(metaDimensions[metaAlignment], bodyDimensions[metaAlignment])
		plan.meta.origin.y = line - metaDimensions[metaAlignment]
		plan.body.origin.y = line - bodyDimensions[metaAlignment]
		plan.height = max(plan.meta.origin.y + metaDimensions.height, plan.body.origin.y + bodyDimensions.height)
	}
}

/// The one cursor across lists, palette, and history: a crisp `10×1pt` horizontal dash in the gutter.
struct GutterDash: View {
	var body: some View {
		Rectangle()
			.fill(Color(.ink))
			.frame(width: 10, height: 1)
	}
}

/// Quiet top-right status text ("(unsynced)" only after local edits wait several minutes). Absent when nominal.
struct QuietStatusOverlay: View {
	let indicator: String?

	var body: some View {
		if let indicator {
			Text(verbatim: indicator)
				.font(.kozo)
				.foregroundStyle(Color(.ink))
				.padding(.top, 20)
				.padding(.trailing, 20)
		}
	}
}
