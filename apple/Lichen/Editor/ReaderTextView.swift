import SwiftUI

extension NSAttributedString {
	/// A stretch of reader prose as plain text for the clipboard. A gap that shows as a blank row is copied as a
	/// blank line, so paragraphs stay apart wherever they are pasted; list items stay on adjacent lines.
	var textWithParagraphGaps: String {
		let text = string as NSString
		let copied = NSMutableString()
		var from = 0
		while from < text.length {
			let newline = text.range(of: "\n", range: NSRange(location: from, length: text.length - from))
			guard newline.location != NSNotFound else { break }
			copied.append(text.substring(with: NSRange(location: from, length: NSMaxRange(newline) - from)))
			let style = attribute(.paragraphStyle, at: newline.location, effectiveRange: nil) as? NSParagraphStyle
			// A newline that ends the selection is copied as it is.
			if NSMaxRange(newline) < text.length, (style?.paragraphSpacing ?? 0) >= LichenMetrics.kozoRowHeight {
				copied.append("\n")
			}
			from = NSMaxRange(newline)
		}
		copied.append(text.substring(from: from))
		return (copied as String).replacingOccurrences(of: "\u{2028}", with: "\n")
	}
}

#if os(macOS)
import AppKit

/// A run of a Cut's prose in one read-only TextKit 2 view, so a selection can cross paragraphs.
/// Like the note editor it never scrolls and is laid out in full: the page's scroll view needs its real height.
struct ReaderTextView: NSViewRepresentable {
	let text: NSAttributedString

	func makeCoordinator() -> Coordinator {
		Coordinator()
	}

	func makeNSView(context: Context) -> ReaderNSTextView {
		let textView = ReaderNSTextView(usingTextLayoutManager: true)
		textView.isEditable = false
		textView.isRichText = false // drags and Services carry plain text, like copies
		textView.drawsBackground = false
		textView.textContainerInset = .zero
		textView.textContainer?.lineFragmentPadding = 0
		textView.textContainer?.widthTracksTextView = true
		textView.isHorizontallyResizable = false
		// SwiftUI owns the height through `sizeThatFits` (see `PlainTextEditor`).
		textView.isVerticallyResizable = false
		textView.autoresizingMask = [.width]
		textView.displaysLinkToolTips = false
		textView.writingToolsBehavior = .none
		textView.linkTextAttributes = [
			.foregroundColor: NSColor(resource: .ink),
			.underlineStyle: NSUnderlineStyle.single.rawValue,
			.cursor: NSCursor.pointingHand,
		]
		return textView
	}

	func updateNSView(_ textView: ReaderNSTextView, context: Context) {
		guard context.coordinator.text !== text else { return }
		context.coordinator.text = text
		textView.show(text)
		textView.invalidateIntrinsicContentSize()
	}

	func sizeThatFits(_ proposal: ProposedViewSize, nsView: ReaderNSTextView, context: Context) -> CGSize? {
		let width = proposal.width ?? LichenMetrics.measureWidth
		return CGSize(width: width, height: nsView.contentHeight(forWidth: width))
	}

	final class Coordinator {
		var text: NSAttributedString?
	}
}

final class ReaderNSTextView: LichenTextView {
	/// Heights already measured, by width. SwiftUI asks at two widths, twice each, on every layout
	/// pass, and switching widths lays the whole run out again.
	private var heights: [CGFloat: CGFloat] = [:]

	func show(_ text: NSAttributedString) {
		textStorage?.setAttributedString(text)
		heights = [:]
	}

	/// Nothing to undo here, and `⌘Z` must not reach the window's undo manager through a blurred reader.
	override var undoManager: UndoManager? { nil }

	override func copy(_ sender: Any?) {
		guard let textStorage, selectedRange().length > 0 else { return }
		let copied = selectedRanges.map { textStorage.attributedSubstring(from: $0.rangeValue).textWithParagraphGaps }
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(copied.joined(separator: "\n"), forType: .string)
	}

	/// See `LichenNSTextView.preparedContentRect`: without this, text draws late at the edges while scrolling.
	override var preparedContentRect: NSRect {
		get {
			let visible = visibleRect
			guard !visible.isEmpty else { return super.preparedContentRect }
			let pad = min(visible.height, 400)
			return visible.insetBy(dx: 0, dy: -pad).intersection(bounds)
		}
		set {
			super.preparedContentRect = newValue
		}
	}

	override func setFrameSize(_ newSize: NSSize) {
		super.setFrameSize(newSize)
		if let container = textContainer, container.containerSize.width != newSize.width {
			container.containerSize = NSSize(width: newSize.width, height: .greatestFiniteMagnitude)
		}
	}

	func contentHeight(forWidth width: CGFloat) -> CGFloat {
		if let height = heights[width] { return height }
		guard let textLayoutManager, let contentManager = textLayoutManager.textContentManager else { return 0 }
		// Layout wraps to the view's own width, whatever the container says.
		if frame.width != width { setFrameSize(NSSize(width: width, height: frame.height)) }
		textLayoutManager.ensureLayout(for: contentManager.documentRange)
		let height = ceil(textLayoutManager.usageBoundsForTextContainer.height)
		heights[width] = height
		return height
	}
}

#else
import UIKit

/// A run of a Cut's prose in one read-only TextKit 2 view, so a selection can cross paragraphs.
/// Like the note editor it never scrolls and is laid out in full: the page's scroll view needs its real height.
struct ReaderTextView: UIViewRepresentable {
	let text: NSAttributedString

	func makeCoordinator() -> Coordinator {
		Coordinator()
	}

	func makeUIView(context: Context) -> ReaderUITextView {
		let textView = ReaderUITextView(frame: .zero, textContainer: nil)
		textView.isEditable = false
		textView.isScrollEnabled = false
		textView.backgroundColor = .clear
		textView.textContainerInset = .zero
		textView.textContainer.lineFragmentPadding = 0
		textView.tintColor = UIColor(resource: .ink)
		textView.writingToolsBehavior = .none
		textView.linkTextAttributes = [
			.foregroundColor: UIColor(resource: .ink),
			.underlineStyle: NSUnderlineStyle.single.rawValue,
		]
		textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		return textView
	}

	func updateUIView(_ textView: ReaderUITextView, context: Context) {
		guard context.coordinator.text !== text else { return }
		context.coordinator.text = text
		textView.attributedText = text
		textView.invalidateIntrinsicContentSize()
	}

	func sizeThatFits(_ proposal: ProposedViewSize, uiView: ReaderUITextView, context: Context) -> CGSize? {
		guard let width = proposal.width else { return nil }
		return CGSize(width: width, height: uiView.contentHeight(forWidth: width))
	}

	final class Coordinator {
		var text: NSAttributedString?
	}
}

final class ReaderUITextView: UITextView {
	/// Heights already measured, by width: `sizeThatFits` lays the whole run out again on every call.
	private var heights: [CGFloat: CGFloat] = [:]

	override var attributedText: NSAttributedString! {
		didSet { heights = [:] }
	}

	func contentHeight(forWidth width: CGFloat) -> CGFloat {
		if let height = heights[width] { return height }
		let height = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
		heights[width] = height
		return height
	}

	override func copy(_ sender: Any?) {
		guard selectedRange.length > 0 else { return }
		UIPasteboard.general.string = attributedText.attributedSubstring(from: selectedRange).textWithParagraphGaps
	}
}
#endif
