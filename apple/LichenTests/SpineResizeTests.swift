#if os(macOS)
import AppKit
import LichenCore
import LichenShared
import SwiftUI
import Testing
@testable import Lichen

@MainActor
struct SpineResizeTests {
	/// Dragging the window edge from full width down past the compact switch moves the text column
	/// no faster than the edge itself: it never snaps sideways or re-wraps to a different width.
	@Test
	func `the body column never jumps while the window narrows`() {
		var previous: CGRect?
		var width: CGFloat = 1200
		while width >= 600 {
			let frame = bodyFrame(windowWidth: width)
			if let previous {
				#expect(abs(frame.minX - previous.minX) <= 1, "left edge jumped at \(width)pt")
				#expect(abs(frame.width - previous.width) <= 1, "measure jumped at \(width)pt")
			}
			previous = frame
			width -= 1
		}
	}

	@Test(arguments: [1200, 1024, 1023, 800, 710] as [CGFloat])
	func `the body column is centred at full measure on both sides of the compact switch`(width: CGFloat) {
		let frame = bodyFrame(windowWidth: width)
		#expect(frame.width == LichenMetrics.measureWidth)
		#expect(abs(frame.midX - width / 2) <= 0.5) // odd widths land on a half point
	}

	/// The cursor dash sits 20pt left of the text, so the text keeps a 40pt margin however narrow the window.
	@Test
	func `the body column keeps its side margin in a narrow window`() {
		let frame = bodyFrame(windowWidth: 500)
		#expect(frame.minX == LichenMetrics.spineMargin)
		#expect(frame.maxX == 500 - LichenMetrics.spineMargin)
	}

	/// The editor is an AppKit view: remounting it would drop the caret, focus, and undo history.
	@Test
	func `crossing the compact switch keeps the same body view`() {
		let host = NSHostingView(rootView: row(windowWidth: 1100))
		host.frame = CGRect(x: 0, y: 0, width: 1100, height: 100)
		host.layoutSubtreeIfNeeded()
		let wide = host.firstDescendant(ofType: ProbeView.self)

		host.rootView = row(windowWidth: 900)
		host.frame.size.width = 900
		host.layoutSubtreeIfNeeded()
		let compact = host.firstDescendant(ofType: ProbeView.self)

		#expect(wide != nil)
		#expect(wide === compact)
	}

	/// The real note screen in a real window: resizing across the compact switch keeps the editor (and so
	/// its caret and focus) and holds a scrolled note's text where it was, in both directions.
	@Test
	func `a scrolled note being edited keeps its editor, caret, focus, and line across the compact switch`() async throws {
		let model = AppModel(
			database: try LichenDatabase.inMemory(),
			keychain: KeychainStore(service: "com.keatonelvins.lichen.tests.\(UUID().uuidString)")
		)
		let body = (1...300).map { "line \($0)" }.joined(separator: "\n")
		try await model.database.applyAuthoritativeNote(
			Note(id: "N1", slug: "long", space: .note, title: "a long note with a title", body: body, rev: 1),
			force: true
		)
		model.reloadLocalData()
		model.navigate(to: .note("N1", fromTrash: false))

		let metrics = MacWindowMetrics(width: 1100)
		let window = NSWindow(
			contentRect: CGRect(x: 0, y: 0, width: 1100, height: 700),
			styleMask: [.titled, .resizable],
			backing: .buffered,
			defer: false
		)
		window.isReleasedWhenClosed = false
		window.contentView = NSHostingView(rootView: MacRootView(model: model, metrics: metrics))
		window.orderFront(nil)
		defer { window.close() }
		try await Task.sleep(for: .milliseconds(300))

		let editor = try #require(window.contentView?.firstDescendant(ofType: LichenNSTextView.self))
		window.makeFirstResponder(editor)
		editor.setSelectedRange(NSRange(location: 1000, length: 0))
		model.requestSmoothScroll(deltaY: 2000)
		try await Task.sleep(for: .milliseconds(600))
		let top = { editor.convert(CGPoint.zero, to: nil).y }
		let wideTop = top()

		for width in [900, 1100] as [CGFloat] {
			window.setContentSize(CGSize(width: width, height: 700))
			metrics.update(width: width)
			try await Task.sleep(for: .milliseconds(400))

			#expect(metrics.isCompact == (width < 1024))
			#expect(window.contentView?.firstDescendant(ofType: LichenNSTextView.self) === editor)
			#expect(window.firstResponder === editor)
			#expect(editor.selectedRange() == NSRange(location: 1000, length: 0))
			#expect(abs(top() - wideTop) <= 1, "text moved \(top() - wideTop)pt at \(width)pt")
			#expect(abs(editor.convert(editor.bounds, to: nil).midX - width / 2) <= 0.5)
		}
	}

	/// A note's title keeps its identity across the switch, so it must re-measure for its new width:
	/// a wrapped left-track title is three lines, the same title above the body is one.
	@Test
	func `a note title being edited takes its own height on each side of the compact switch`() async throws {
		let model = AppModel(
			database: try LichenDatabase.inMemory(),
			keychain: KeychainStore(service: "com.keatonelvins.lichen.tests.\(UUID().uuidString)")
		)
		try await model.database.applyAuthoritativeNote(
			Note(
				id: "N1", slug: "tools", space: .note, title: "Tools That Get Out of the Way", body: "essay", rev: 1
			),
			force: true
		)
		model.reloadLocalData()
		model.navigate(to: .note("N1", fromTrash: false))

		let metrics = MacWindowMetrics(width: 1100)
		let window = NSWindow(
			contentRect: CGRect(x: 0, y: 0, width: 1100, height: 700),
			styleMask: [.titled, .resizable],
			backing: .buffered,
			defer: false
		)
		window.isReleasedWhenClosed = false
		window.contentView = NSHostingView(rootView: MacRootView(model: model, metrics: metrics))
		window.orderFront(nil)
		defer { window.close() }
		try await Task.sleep(for: .milliseconds(300))

		let line = LichenMetrics.kozoLineHeight
		for width in [1100, 900, 1100, 900, 1100] as [CGFloat] {
			window.setContentSize(CGSize(width: width, height: 700))
			metrics.update(width: width)
			try await Task.sleep(for: .milliseconds(50))

			let title = try #require(window.contentView?.firstDescendant(ofType: LichenFieldTextView.self))
			let editor = try #require(window.contentView?.firstDescendant(ofType: LichenNSTextView.self))
			let titleFrame = title.convert(title.bounds, to: nil)
			let editorFrame = editor.convert(editor.bounds, to: nil)
			if width < 1024 {
				#expect(titleFrame.height == line, "stacked title at \(width)pt")
				#expect(titleFrame.minY - editorFrame.maxY == LichenMetrics.kozoRowHeight)
			} else {
				#expect(titleFrame.height == 3 * line, "left-track title at \(width)pt")
				#expect(titleFrame.maxY == editorFrame.maxY)
			}
		}
	}

	/// Cuts keep their headline and inline metadata stacked above the centered 70ch column at every width.
	@Test
	func `a Cut keeps its stacked top header on both sides of the compact switch`() async throws {
		let model = AppModel(
			database: try LichenDatabase.inMemory(),
			keychain: KeychainStore(service: "com.keatonelvins.lichen.tests.\(UUID().uuidString)")
		)
		try await model.database.applyAuthoritativeNote(
			Note(
				id: "C1", slug: "cut", space: .cut, title: "Tools That Get Out of the Way", body: "essay",
				sourceURL: "https://yalereview.org/a", author: "Jane Doe", publishedAt: "2026-11-28T12:00:00.000Z", rev: 1
			),
			force: true
		)
		model.reloadLocalData()
		model.navigate(to: .note("C1", fromTrash: false))
		model.toggleCutEditing()

		let metrics = MacWindowMetrics(width: 1100)
		let window = NSWindow(
			contentRect: CGRect(x: 0, y: 0, width: 1100, height: 700),
			styleMask: [.titled, .resizable],
			backing: .buffered,
			defer: false
		)
		window.isReleasedWhenClosed = false
		window.contentView = NSHostingView(rootView: MacRootView(model: model, metrics: metrics))
		window.orderFront(nil)
		defer { window.close() }
		try await Task.sleep(for: .milliseconds(300))

		let line = LichenMetrics.kozoLineHeight
		for width in [1100, 900, 1100] as [CGFloat] {
			window.setContentSize(CGSize(width: width, height: 700))
			metrics.update(width: width)
			try await Task.sleep(for: .milliseconds(50))

			let title = try #require(window.contentView?.firstDescendant(ofType: LichenFieldTextView.self))
			let editor = try #require(window.contentView?.firstDescendant(ofType: LichenNSTextView.self))
			let titleFrame = title.convert(title.bounds, to: nil)
			let editorFrame = editor.convert(editor.bounds, to: nil)
			#expect(titleFrame.height == line, "Cut title stays single-line across 70ch at \(width)pt")
			#expect(abs(titleFrame.midX - width / 2) <= 0.5)
			#expect(abs(editorFrame.midX - width / 2) <= 0.5)
			#expect(titleFrame.minY > editorFrame.maxY)
		}
	}

	private func row(windowWidth: CGFloat) -> some View {
		let metrics = MacWindowMetrics(width: windowWidth)
		return SpineRow(isCompact: metrics.isCompact, showBalancingRightTrack: metrics.showBalancingRightTrack) {
			Text(verbatim: "title")
		} body: {
			BodyProbe()
		}
		.padding(.horizontal, LichenMetrics.spineMargin)
		.frame(width: windowWidth, height: 100)
	}

	private func bodyFrame(windowWidth: CGFloat) -> CGRect {
		let host = NSHostingView(rootView: row(windowWidth: windowWidth))
		host.frame = CGRect(x: 0, y: 0, width: windowWidth, height: 100)
		host.layoutSubtreeIfNeeded()
		guard let probe = host.firstDescendant(ofType: ProbeView.self) else {
			Issue.record("no body probe at \(windowWidth)pt")
			return .zero
		}
		return probe.convert(probe.bounds, to: host)
	}
}

/// Stands in for a wrapping body: takes whatever width the spine offers.
private struct BodyProbe: NSViewRepresentable {
	func makeNSView(context: Context) -> ProbeView { ProbeView() }
	func updateNSView(_ view: ProbeView, context: Context) {}
	func sizeThatFits(_ proposal: ProposedViewSize, nsView: ProbeView, context: Context) -> CGSize? {
		CGSize(width: proposal.width ?? 0, height: 24)
	}
}

private final class ProbeView: NSView {}

private extension NSView {
	func firstDescendant<T: NSView>(ofType type: T.Type) -> T? {
		for subview in subviews {
			if let match = subview as? T { return match }
			if let match = subview.firstDescendant(ofType: type) { return match }
		}
		return nil
	}
}
#endif
