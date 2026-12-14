import LichenCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension NSTextLayoutManager {
	/// Frames of the glyphs in `range` (UTF-16), in text container coordinates.
	func segmentRects(for range: NSRange) -> [CGRect] {
		guard let content = textContentManager,
			  let start = content.location(content.documentRange.location, offsetBy: range.location),
			  let end = content.location(start, offsetBy: range.length),
			  let textRange = NSTextRange(location: start, end: end)
		else { return [] }
		var rects: [CGRect] = []
		enumerateTextSegments(in: textRange, type: .standard, options: []) { _, frame, _, _ in
			rects.append(frame)
			return true
		}
		return rects
	}
}

/// The server refuses a body past this size, and the app would then drop the edit. So an edit that
/// would grow a note past it is refused where it is typed or pasted.
enum NoteBodyLimit {
	static let maxUTF8Bytes = 1_500_000

	static func allows(_ text: String, replacing range: NSRange, with replacement: String) -> Bool {
		let old = text as NSString
		// A UTF-16 unit is at most 3 UTF-8 bytes, so ordinary notes pass without being measured.
		guard (old.length - range.length + (replacement as NSString).length) * 3 > maxUTF8Bytes else { return true }
		let bytes = old.replacingCharacters(in: range, with: replacement).utf8.count
		return bytes <= maxUTF8Bytes || bytes <= text.utf8.count
	}
}

/// Computes the minimal UTF-16 replacement range `(range, replacement)` to transform `old` into `new`
/// so in-place remote sync updates can be applied through the native `UndoManager` without resetting
/// undo history or jumping the caret.
enum MinimalTextDiff {
	static func diffUTF16(from old: String, to new: String) -> (range: NSRange, replacement: String)? {
		guard old != new else { return nil }
		let oldUnits = Array(old.utf16)
		let newUnits = Array(new.utf16)
		var prefix = 0
		let minLen = min(oldUnits.count, newUnits.count)
		while prefix < minLen && oldUnits[prefix] == newUnits[prefix] {
			prefix += 1
		}
		var suffix = 0
		while suffix < (minLen - prefix)
			&& oldUnits[oldUnits.count - 1 - suffix] == newUnits[newUnits.count - 1 - suffix]
		{
			suffix += 1
		}
		let replaceLen = oldUnits.count - prefix - suffix
		let insertedUnits = Array(newUnits[prefix..<(newUnits.count - suffix)])
		let replacement = String(decoding: insertedUnits, as: UTF16.self)
		return (NSRange(location: prefix, length: replaceLen), replacement)
	}

	static func adjustedCaret(
		previousLocation: Int,
		editRange: NSRange,
		replacementUTF16Length: Int,
		newTotalLength: Int
	) -> Int {
		let editEnd = editRange.location + editRange.length
		let adjusted: Int
		if previousLocation <= editRange.location {
			adjusted = previousLocation
		} else if previousLocation >= editEnd {
			adjusted = previousLocation + (replacementUTF16Length - editRange.length)
		} else {
			adjusted = editRange.location + replacementUTF16Length
		}
		return max(0, min(adjusted, newTotalLength))
	}
}

#if os(macOS)
import AppKit

/// Thin native TextKit 2 `NSTextView` wrapper: pure plain text, rock-solid native `UndoManager`,
/// exact Kozo line rhythm, Tab/Shift-Tab indentation, `↑` at index 0 climbing to title,
/// IME-safe minimal-diff reloads, and untouched native macOS Emacs bindings (`⌃A/E/K/N/P`).
struct PlainTextEditor: NSViewRepresentable {
	let documentID: String
	let text: String
	let isEditable: Bool
	var shortensLinks = true
	let reloadNonce: Int
	let focusPulse: EditorFocusPulse?
	let onTextChange: (String) -> Void
	let onClimbToTitle: () -> Void
	let onBlur: () -> Void

	func makeCoordinator() -> Coordinator {
		Coordinator(
			onTextChange: onTextChange,
			onClimbToTitle: onClimbToTitle,
			onBlur: onBlur
		)
	}

	func makeNSView(context: Context) -> LichenNSTextView {
		let textView = LichenNSTextView(usingTextLayoutManager: true)
		textView.delegate = context.coordinator
		context.coordinator.textView = textView
		textView.onFocus = context.environment.focusRequestHandled
		textView.isRichText = false
		textView.importsGraphics = false
		textView.allowsUndo = true
		textView.isAutomaticQuoteSubstitutionEnabled = false
		textView.isAutomaticDashSubstitutionEnabled = false
		textView.isAutomaticTextReplacementEnabled = false
		textView.isAutomaticSpellingCorrectionEnabled = false
		textView.isAutomaticLinkDetectionEnabled = false
		textView.writingToolsBehavior = .none
		textView.drawsBackground = false
		textView.backgroundColor = .clear
		textView.textContainerInset = .zero
		textView.textContainer?.lineFragmentPadding = 0
		textView.textContainer?.widthTracksTextView = true
		textView.textContainer?.heightTracksTextView = false
		textView.isHorizontallyResizable = false
		// SwiftUI owns the view's frame height via `sizeThatFits`; letting NSTextView auto-resize
		// vertically shrinks the frame to 1 line at the bottom of the non-flipped hosting container.
		textView.isVerticallyResizable = false
		textView.autoresizingMask = [.width]
		textView.insertionPointColor = NSColor(resource: .ink)
		textView.shortensLinks = shortensLinks
		textView.string = text
		applyTypography(to: textView)
		context.coordinator.lastDocumentID = documentID
		context.coordinator.lastReloadNonce = reloadNonce
		return textView
	}

	func updateNSView(_ textView: LichenNSTextView, context: Context) {
		let coord = context.coordinator
		coord.onTextChange = onTextChange
		coord.onClimbToTitle = onClimbToTitle
		coord.onBlur = onBlur
		textView.onFocus = context.environment.focusRequestHandled
		if textView.isEditable != isEditable {
			textView.isEditable = isEditable
		}
		textView.insertionPointColor = NSColor(resource: .ink)
		if textView.shortensLinks != shortensLinks {
			textView.shortensLinks = shortensLinks
			textView.updateLinkDisplay()
		}

		// Document switch resets text, focus, and native UndoManager cleanly.
		if coord.lastDocumentID != documentID {
			coord.lastDocumentID = documentID
			coord.lastReloadNonce = reloadNonce
			// Set before blurring: blurring can commit IME text, which must not reach the new note.
			coord.isProgrammaticUpdate = true
			if let window = textView.window, window.firstResponder === textView {
				window.makeFirstResponder(nil)
			}
			textView.string = text
			applyTypography(to: textView)
			textView.undoManager?.removeAllActions()
			textView.setSelectedRange(NSRange(location: 0, length: 0))
			coord.isProgrammaticUpdate = false
			textView.invalidateIntrinsicContentSize()
		} else if coord.lastReloadNonce != reloadNonce {
			// In-place sync update: defer while IME composition is active, then apply a minimal
			// undoable replacement so native UndoManager history and caret stay intact.
			if !textView.hasMarkedText() {
				coord.lastReloadNonce = reloadNonce
				if let diff = MinimalTextDiff.diffUTF16(from: textView.string, to: text) {
					coord.isProgrammaticUpdate = true
					let prevLoc = textView.selectedRange().location
					if textView.shouldChangeText(in: diff.range, replacementString: diff.replacement) {
						textView.replaceCharacters(in: diff.range, with: diff.replacement)
						textView.didChangeText()
					} else {
						textView.string = text
					}
					applyTypography(to: textView)
					let newLoc = MinimalTextDiff.adjustedCaret(
						previousLocation: prevLoc,
						editRange: diff.range,
						replacementUTF16Length: (diff.replacement as NSString).length,
						newTotalLength: (textView.string as NSString).length
					)
					textView.setSelectedRange(NSRange(location: newLoc, length: 0))
					coord.isProgrammaticUpdate = false
					textView.invalidateIntrinsicContentSize()
				}
			}
		}

		if let pulse = focusPulse, coord.lastFocusPulseID != pulse.id {
			switch pulse.target {
			case .bodyStart, .bodyEnd, .bodyNewLine:
				let applyFocus = { [weak textView] in
					guard let textView, let window = textView.window else { return }
					window.makeFirstResponder(textView)
					if pulse.target == .bodyNewLine {
						Self.openLineAtBottom(of: textView)
					}
					let loc = pulse.target == .bodyStart ? 0 : (textView.string as NSString).length
					let targetRange = NSRange(location: loc, length: 0)
					textView.setSelectedRange(targetRange)
					textView.scrollRangeToVisible(targetRange)
				}
				if pulse.target == .bodyNewLine {
					// Inserts text, which reports back to the model: run after this update pass.
					coord.lastFocusPulseID = pulse.id
					Task { @MainActor in applyFocus() }
				} else if textView.window != nil {
					coord.lastFocusPulseID = pulse.id
					applyFocus()
				} else {
					// Window not yet attached on first mount: defer until next main turn.
					coord.lastFocusPulseID = pulse.id
					Task { @MainActor in applyFocus() }
				}
			case .title:
				coord.lastFocusPulseID = pulse.id
			}
		}
	}

	private static func openLineAtBottom(of textView: NSTextView) {
		let length = (textView.string as NSString).length
		guard length > 0, !textView.string.hasSuffix("\n") else { return }
		let end = NSRange(location: length, length: 0)
		if textView.shouldChangeText(in: end, replacementString: "\n") {
			textView.replaceCharacters(in: end, with: "\n")
			textView.didChangeText()
		}
	}

	func sizeThatFits(_ proposal: ProposedViewSize, nsView: LichenNSTextView, context: Context) -> CGSize? {
		let width = proposal.width ?? LichenMetrics.measureWidth
		let contentHeight = nsView.computedContentHeight(forWidth: width)
		return CGSize(width: width, height: max(480, contentHeight + 120))
	}

	private func applyTypography(to textView: LichenNSTextView) {
		let font = Typeface.kozo.platformFont(size: LichenMetrics.kozoSize)
		let paragraph = NSMutableParagraphStyle()
		paragraph.minimumLineHeight = LichenMetrics.kozoLineHeight
		paragraph.maximumLineHeight = LichenMetrics.kozoLineHeight
		paragraph.paragraphSpacing = LichenMetrics.kozoParagraphSpacing
		let attrs: [NSAttributedString.Key: Any] = [
			.font: font,
			.foregroundColor: NSColor(resource: .ink),
			.paragraphStyle: paragraph,
		]
		textView.font = font
		textView.textColor = NSColor(resource: .ink)
		textView.defaultParagraphStyle = paragraph
		textView.typingAttributes = attrs
		textView.baseAttributes = attrs
		if let storage = textView.textStorage, storage.length > 0 {
			storage.setAttributes(attrs, range: NSRange(location: 0, length: storage.length))
		}
		textView.updateLinkDisplay()
	}

	final class Coordinator: NSObject, NSTextViewDelegate {
		var onTextChange: (String) -> Void
		var onClimbToTitle: () -> Void
		var onBlur: () -> Void
		var isProgrammaticUpdate = false
		var lastDocumentID: String = ""
		var lastReloadNonce = -1
		var lastFocusPulseID: UUID?
		/// Not the window's: that one outlives the view, and `⌘Z` there replayed edits into freed text views.
		let undoManager = UndoManager()
		weak var textView: LichenNSTextView?

		init(
			onTextChange: @escaping (String) -> Void,
			onClimbToTitle: @escaping () -> Void,
			onBlur: @escaping () -> Void
		) {
			self.onTextChange = onTextChange
			self.onClimbToTitle = onClimbToTitle
			self.onBlur = onBlur
			super.init()
			// TextKit 2 text views send no `textDidChange` for undo and redo, so without this a ⌘Z
			// changed the screen but never the note.
			for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
				NotificationCenter.default.addObserver(self, selector: #selector(undoDidChangeText), name: name, object: undoManager)
			}
		}

		func undoManager(for view: NSTextView) -> UndoManager? {
			undoManager
		}

		func textDidChange(_ notification: Notification) {
			guard !isProgrammaticUpdate, let textView = notification.object as? LichenNSTextView else {
				return
			}
			report(textView)
		}

		@objc private func undoDidChangeText() {
			guard let textView else { return }
			report(textView)
			// Undone text returns in the style it was removed in, maybe a hidden link's; restyle it all.
			textView.updateLinkDisplay(rebase: true)
		}

		private func report(_ textView: LichenNSTextView) {
			textView.invalidateIntrinsicContentSize()
			onTextChange(textView.string)
		}

		func textDidEndEditing(_ notification: Notification) {
			onBlur()
		}

		func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
			guard !isProgrammaticUpdate, let replacementString,
				  !NoteBodyLimit.allows(textView.string, replacing: range, with: replacementString)
			else { return true }
			NSSound.beep()
			return false
		}

		func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
			if commandSelector == #selector(NSResponder.insertTab(_:)) {
				textView.insertText("  ", replacementRange: textView.selectedRange())
				return true
			}
			if commandSelector == #selector(NSResponder.insertBacktab(_:)) {
				unindentCurrentLine(in: textView)
				return true
			}
			if commandSelector == #selector(NSResponder.moveUp(_:)) {
				let sel = textView.selectedRange()
				if sel.location == 0 && sel.length == 0 {
					onClimbToTitle()
					return true
				}
			}
			return false
		}

		private func unindentCurrentLine(in textView: NSTextView) {
			let ns = textView.string as NSString
			let sel = textView.selectedRange()
			let lineRange = ns.lineRange(for: NSRange(location: sel.location, length: 0))
			let line = ns.substring(with: lineRange)
			let removeCount: Int = if line.hasPrefix("  ") {
				2
			} else if line.hasPrefix(" ") || line.hasPrefix("\t") {
				1
			} else {
				0
			}
			guard removeCount > 0 else { return }
			let delRange = NSRange(location: lineRange.location, length: removeCount)
			if textView.shouldChangeText(in: delRange, replacementString: "") {
				textView.replaceCharacters(in: delRange, with: "")
				textView.didChangeText()
			}
		}
	}
}

/// Inverse selection only while focused in the key window: macOS ignores our background for inactive
/// selections, which left `Ground` text invisible. Blurring drops the selection.
class LichenTextView: NSTextView {
	/// Where `⌘Z` goes once the field is blurred and out of the responder chain.
	static weak var lastFocused: LichenTextView?
	var onFocus: () -> Void = {}

	override func becomeFirstResponder() -> Bool {
		let ok = super.becomeFirstResponder()
		if ok {
			Self.lastFocused = self
			applySelectionStyle(focused: true)
			didChangeFocus(true)
			onFocus()
		}
		return ok
	}

	override func resignFirstResponder() -> Bool {
		let ok = super.resignFirstResponder()
		if ok {
			let selection = selectedRange()
			if selection.length > 0 {
				setSelectedRange(NSRange(location: NSMaxRange(selection), length: 0))
			}
			applySelectionStyle(focused: false)
			didChangeFocus(false)
		}
		return ok
	}

	func didChangeFocus(_ focused: Bool) {}

	override func viewWillMove(toWindow newWindow: NSWindow?) {
		super.viewWillMove(toWindow: newWindow)
		for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
			if let window { NotificationCenter.default.removeObserver(self, name: name, object: window) }
			if let newWindow {
				NotificationCenter.default.addObserver(self, selector: #selector(windowKeyChanged), name: name, object: newWindow)
			}
		}
	}

	@objc private func windowKeyChanged() {
		applySelectionStyle(focused: window?.firstResponder === self)
	}

	override func viewDidChangeEffectiveAppearance() {
		super.viewDidChangeEffectiveAppearance()
		insertionPointColor = NSColor(resource: .ink)
		applySelectionStyle(focused: window?.firstResponder === self)
	}

	private func applySelectionStyle(focused: Bool) {
		let ink = NSColor(resource: .ink)
		selectedTextAttributes = focused && window?.isKeyWindow == true
			? [.backgroundColor: ink, .foregroundColor: NSColor(resource: .ground)]
			: [.foregroundColor: ink]
	}
}

final class LichenNSTextView: LichenTextView {
	/// The editor's typography; shortened links are drawn back to it when the note is focused.
	var baseAttributes: [NSAttributedString.Key: Any] = [:]
	/// Off for Cut Markdown editing, which shows its source as written.
	var shortensLinks = true
	var openLink: (URL) -> Void = { NSWorkspace.shared.open($0) }
	/// The event being handled; AppKit focuses a clicked view before calling its `mouseDown`.
	var currentEvent: () -> NSEvent? = { NSApp.currentEvent }
	private(set) var showsShortLinks = false
	private var expandsAfterClick = false
	private var linkCache: (text: String, links: [NoteLink]) = ("", [])

	var links: [NoteLink] {
		let text = string
		if linkCache.text != text {
			linkCache = (text, NoteLinks.find(in: text))
		}
		return linkCache.links
	}

	private var isFocused: Bool {
		window?.firstResponder === self
	}

	override func didChangeFocus(_ focused: Bool) {
		if focused, let event = currentEvent(), event.type == .leftMouseDown,
		   bounds.contains(convert(event.locationInWindow, from: nil))
		{
			// A click is focusing the note: keep the shortened layout until `mouseDown` has handled it.
			expandsAfterClick = true
			return
		}
		updateLinkDisplay(focused: focused)
	}

	/// While blurred, shrinks each long link's scheme, `www.`, and path to nothing, so
	/// `https://www.crowdsupply.com/modos-tech/…` reads `crowdsupply.com`. Only attributes change:
	/// the text, and so the saved note, always keeps the whole URL.
	/// `rebase` restyles the whole text even with nothing to shorten (undo can restore hidden-styled text).
	func updateLinkDisplay(focused: Bool? = nil, rebase: Bool = false) {
		let shorten = shortensLinks && !(focused ?? isFocused) && !baseAttributes.isEmpty
		let hidden = shorten ? links.flatMap(\.hiddenRanges) : []
		guard rebase || !hidden.isEmpty || showsShortLinks, !baseAttributes.isEmpty, let storage = textStorage else { return }
		storage.beginEditing()
		storage.setAttributes(baseAttributes, range: NSRange(location: 0, length: storage.length))
		if let font = baseAttributes[.font] as? NSFont {
			let invisible: [NSAttributedString.Key: Any] = [
				.font: NSFont(descriptor: font.fontDescriptor, size: 0.01) ?? NSFont.systemFont(ofSize: 0.01),
				.foregroundColor: NSColor.clear,
			]
			for range in hidden {
				storage.addAttributes(invisible, range: range)
			}
		}
		storage.endEditing()
		showsShortLinks = !hidden.isEmpty
		invalidateIntrinsicContentSize()
	}

	/// The link drawn under `point`. Hit-tests only the fragment at `point` so pointer moves never
	/// force TextKit 2 to measure links across the whole document (and a click beside a short line still edits it).
	func link(at point: NSPoint) -> NoteLink? {
		guard !links.isEmpty,
			  let textLayoutManager,
			  let contentManager = textLayoutManager.textContentManager
		else { return nil }
		let origin = textContainerOrigin
		let containerPoint = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
		guard let fragment = textLayoutManager.textLayoutFragment(for: containerPoint),
			  fragment.layoutFragmentFrame.contains(containerPoint)
		else { return nil }
		let start = contentManager.offset(from: contentManager.documentRange.location, to: fragment.rangeInElement.location)
		let end = contentManager.offset(from: contentManager.documentRange.location, to: fragment.rangeInElement.endLocation)
		guard start != NSNotFound, end != NSNotFound, end > start else { return nil }
		let fragmentRange = NSRange(location: start, length: end - start)
		return links.first { link in
			let visible = showsShortLinks ? link.shortRange ?? link.range : link.range
			guard NSIntersectionRange(visible, fragmentRange).length > 0 else { return false }
			return rects(for: visible).contains { $0.contains(point) }
		}
	}

	func rects(for range: NSRange) -> [CGRect] {
		let origin = textContainerOrigin
		return textLayoutManager?.segmentRects(for: range).map { $0.offsetBy(dx: origin.x, dy: origin.y) } ?? []
	}

	/// Blurred: a click opens a link and the note stays blurred. Editing: ⌘-click does, so a plain
	/// click still places the caret.
	override func mouseDown(with event: NSEvent) {
		let wasBlurred = expandsAfterClick || !isFocused
		if wasBlurred || event.modifierFlags.contains(.command), let link = link(at: convert(event.locationInWindow, from: nil)) {
			openLink(link.url)
			if wasBlurred {
				expandsAfterClick = false
				if isFocused {
					window?.makeFirstResponder(nil)
				}
			}
			return
		}
		guard wasBlurred else {
			super.mouseDown(with: event)
			return
		}
		// Let the click (or drag) land in the shortened layout it started in, then expand the links.
		// Text indices are the same in both, so the caret or selection carries over.
		expandsAfterClick = true
		super.mouseDown(with: event)
		expandsAfterClick = false
		updateLinkDisplay()
	}

	// AppKit resets the I-beam on every move, so over a link skip it instead of fighting it.
	override func mouseMoved(with event: NSEvent) {
		if pointsAtLink(event) {
			NSCursor.pointingHand.set()
		} else {
			super.mouseMoved(with: event)
		}
	}

	override func cursorUpdate(with event: NSEvent) {
		if pointsAtLink(event) {
			NSCursor.pointingHand.set()
		} else {
			super.cursorUpdate(with: event)
		}
	}

	private func pointsAtLink(_ event: NSEvent) -> Bool {
		!isFocused && link(at: convert(event.locationInWindow, from: nil)) != nil
	}

	/// SwiftUI's `HostingScrollView` leaves nested representables with an empty `preparedContentRect`,
	/// giving TextKit 2's viewport controller zero overdraw buffer above/below the visible edge.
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

	func computedContentHeight(forWidth width: CGFloat) -> CGFloat {
		guard let textLayoutManager, let contentManager = textLayoutManager.textContentManager else {
			return 480
		}
		if let container = textContainer, container.containerSize.width != width {
			container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
		}
		// Lay out contiguously up front: measuring only the last fragment leaves earlier paragraphs
		// estimated, causing heights and Y coordinates to shift (and corrupt on link queries) while scrolling.
		textLayoutManager.ensureLayout(for: contentManager.documentRange)
		return max(ceil(textLayoutManager.usageBoundsForTextContainer.height), 48)
	}
}

#else
import UIKit

/// Thin native TextKit 2 `UITextView` wrapper: pure plain text, native `UndoManager`,
/// exact Kozo line rhythm on loaded text, hardware-keyboard Tab 2-space indent,
/// `keyboardAppearance` matched to Light/Dark theme, and IME-safe minimal-diff reloads.
struct PlainTextEditor: UIViewRepresentable {
	let documentID: String
	let text: String
	let isEditable: Bool
	var shortensLinks = true
	let appearance: AppAppearance
	let reloadNonce: Int
	let focusPulse: EditorFocusPulse?
	let onTextChange: (String) -> Void

	func makeCoordinator() -> Coordinator {
		Coordinator(onTextChange: onTextChange)
	}

	func makeUIView(context: Context) -> LichenUITextView {
		// The designated initializer (TextKit 2 by default): `init(usingTextLayoutManager:)` skips
		// Swift's initialization of the subclass's stored properties.
		let textView = LichenUITextView(frame: .zero, textContainer: nil)
		textView.delegate = context.coordinator
		textView.backgroundColor = .clear
		textView.isScrollEnabled = false
		textView.textContainerInset = .zero
		textView.textContainer.lineFragmentPadding = 0
		textView.autocorrectionType = .default
		textView.smartQuotesType = .no
		textView.smartDashesType = .no
		textView.writingToolsBehavior = .none
		textView.tintColor = UIColor(resource: .ink)
		textView.keyboardAppearance = appearance.keyboardAppearance
		textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		textView.linkTextAttributes = [.foregroundColor: UIColor(resource: .ink)]
		textView.allowsEditing = isEditable
		textView.shortensLinks = shortensLinks
		textView.onFocus = context.environment.focusRequestHandled
		textView.text = text
		applyTypography(to: textView)
		context.coordinator.lastDocumentID = documentID
		context.coordinator.lastReloadNonce = reloadNonce
		return textView
	}

	func updateUIView(_ textView: LichenUITextView, context: Context) {
		let coord = context.coordinator
		coord.onTextChange = onTextChange
		textView.onFocus = context.environment.focusRequestHandled
		textView.allowsEditing = isEditable
		if textView.shortensLinks != shortensLinks {
			textView.shortensLinks = shortensLinks
			textView.updateLinkDisplay()
		}
		textView.tintColor = UIColor(resource: .ink)
		if textView.keyboardAppearance != appearance.keyboardAppearance {
			textView.keyboardAppearance = appearance.keyboardAppearance
			if textView.isFirstResponder {
				textView.reloadInputViews()
			}
		}

		if coord.lastDocumentID != documentID {
			coord.lastDocumentID = documentID
			coord.lastReloadNonce = reloadNonce
			coord.isProgrammaticUpdate = true
			textView.text = text
			applyTypography(to: textView)
			textView.undoManager?.removeAllActions()
			textView.selectedRange = NSRange(location: 0, length: 0)
			coord.isProgrammaticUpdate = false
			textView.invalidateIntrinsicContentSize()
		} else if coord.lastReloadNonce != reloadNonce {
			if textView.markedTextRange == nil {
				coord.lastReloadNonce = reloadNonce
				if let diff = MinimalTextDiff.diffUTF16(from: textView.text, to: text) {
					coord.isProgrammaticUpdate = true
					let prevLoc = textView.selectedRange.location
					if let startPos = textView.position(from: textView.beginningOfDocument, offset: diff.range.location),
					   let endPos = textView.position(from: startPos, offset: diff.range.length),
					   let uiRange = textView.textRange(from: startPos, to: endPos)
					{
						textView.replace(uiRange, withText: diff.replacement)
					} else {
						textView.text = text
					}
					applyTypography(to: textView)
					let newLoc = MinimalTextDiff.adjustedCaret(
						previousLocation: prevLoc,
						editRange: diff.range,
						replacementUTF16Length: (diff.replacement as NSString).length,
						newTotalLength: (textView.text as NSString).length
					)
					textView.selectedRange = NSRange(location: newLoc, length: 0)
					coord.isProgrammaticUpdate = false
					textView.invalidateIntrinsicContentSize()
				}
			}
		}

		if let pulse = focusPulse, coord.lastFocusPulseID != pulse.id {
			switch pulse.target {
			case .bodyStart, .bodyEnd, .bodyNewLine:
				let applyFocus = { [weak textView] in
					guard let textView, textView.window != nil else { return }
					textView.startEditing()
					let loc = pulse.target == .bodyStart ? 0 : (textView.text as NSString).length
					textView.selectedRange = NSRange(location: loc, length: 0)
				}
				coord.lastFocusPulseID = pulse.id
				if textView.window != nil {
					applyFocus()
				} else {
					Task { @MainActor in applyFocus() }
				}
			case .title:
				coord.lastFocusPulseID = pulse.id
			}
		}
	}

	func sizeThatFits(_ proposal: ProposedViewSize, uiView: LichenUITextView, context: Context) -> CGSize? {
		let fallbackWidth = uiView.window?.bounds.width ?? 393
		let width = proposal.width ?? max(280, fallbackWidth - 40)
		return CGSize(width: width, height: max(360, uiView.computedContentHeight(forWidth: width) + 120))
	}

	private func applyTypography(to textView: LichenUITextView) {
		let font = Typeface.kozo.platformFont(size: LichenMetrics.kozoSize)
		let paragraph = NSMutableParagraphStyle()
		paragraph.minimumLineHeight = LichenMetrics.kozoLineHeight
		paragraph.maximumLineHeight = LichenMetrics.kozoLineHeight
		paragraph.paragraphSpacing = LichenMetrics.kozoParagraphSpacing
		let attrs: [NSAttributedString.Key: Any] = [
			.font: font,
			.foregroundColor: UIColor(resource: .ink),
			.paragraphStyle: paragraph,
		]
		let prevSelection = textView.selectedRange
		textView.font = font
		textView.textColor = UIColor(resource: .ink)
		textView.typingAttributes = attrs
		textView.baseAttributes = attrs
		if textView.textStorage.length > 0 {
			textView.textStorage.beginEditing()
			textView.textStorage.setAttributes(attrs, range: NSRange(location: 0, length: textView.textStorage.length))
			textView.textStorage.endEditing()
			let clamped = min(prevSelection.location, textView.textStorage.length)
			let clampedLen = min(prevSelection.length, textView.textStorage.length - clamped)
			textView.selectedRange = NSRange(location: clamped, length: clampedLen)
		}
		textView.updateLinkDisplay()
	}

	final class Coordinator: NSObject, UITextViewDelegate {
		var onTextChange: (String) -> Void
		var isProgrammaticUpdate = false
		var lastDocumentID: String = ""
		var lastReloadNonce = -1
		var lastFocusPulseID: UUID?

		init(onTextChange: @escaping (String) -> Void) {
			self.onTextChange = onTextChange
		}

		func textViewDidChange(_ textView: UITextView) {
			guard !isProgrammaticUpdate else { return }
			// Clearing a note can drop `paragraphStyle` from UIKit's typingAttributes.
			if textView.text.isEmpty, textView.markedTextRange == nil,
			   let lichen = textView as? LichenUITextView, !lichen.baseAttributes.isEmpty
			{
				lichen.typingAttributes = lichen.baseAttributes
			}
			textView.invalidateIntrinsicContentSize()
			onTextChange(textView.text)
		}

		/// While typing, a tap places the caret, so long-pressing or selecting inside a link offers to open it.
		func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
			guard let textView = textView as? LichenUITextView,
				  let link = textView.links.first(where: { NSIntersectionRange($0.range, range).length > 0 || NSLocationInRange(range.location, $0.range) })
			else { return nil }
			let open = UIAction(title: "Open Link", image: UIImage(systemName: "safari")) { _ in textView.openLink(link.url) }
			return UIMenu(children: [open] + suggestedActions)
		}

		func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
			if text == "\t" {
				textView.insertText("  ")
				return false
			}
			return NoteBodyLimit.allows(textView.text, replacing: range, with: text)
		}
	}
}

/// Reading (keyboard down) and editing are explicit states, not first-responder status: a read-only
/// text view also becomes first responder while you select text to copy.
/// - Reading: read-only, so the system's own link taps and long-press previews work; long links show
///   shortened (as on Mac) and a tap on plain text starts editing right there.
/// - Editing: links show whole and a tap places the caret, as in any text.
final class LichenUITextView: UITextView {
	/// The model's say (a trashed note can't be edited); links still open either way.
	var allowsEditing = true {
		didSet { isEditable = isEditingNote && allowsEditing }
	}
	/// The editor's typography; reading styles links on top of it and editing restores it.
	var baseAttributes: [NSAttributedString.Key: Any] = [:]
	/// Off for Cut Markdown editing, which shows its source as written.
	var shortensLinks = true
	var openLink: (URL) -> Void = { UIApplication.shared.open($0) }
	var onFocus: () -> Void = {}
	private(set) var isEditingNote = false
	private(set) var decoratesLinks = false
	private var linkCache: (text: String, links: [NoteLink]) = ("", [])
	private let readingTap = UITapGestureRecognizer()
	private let readingTapDelegate = ReadingTapDelegate()

	private var measured: (width: CGFloat, height: CGFloat)?
	/// What has happened to the text since it was last measured.
	private enum Change { case none, typed, other }
	private var change = Change.other

	override init(frame: CGRect, textContainer: NSTextContainer?) {
		super.init(frame: frame, textContainer: textContainer)
		NotificationCenter.default.addObserver(
			self, selector: #selector(textStorageDidEdit), name: NSTextStorage.didProcessEditingNotification, object: textStorage
		)
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) {
		fatalError("init(coder:) is not supported")
	}

	@objc private func textStorageDidEdit() {
		// Typing: a single edit that only adds a little text.
		let added = textStorage.changeInLength
		let onlyAdds = textStorage.editedMask.contains(.editedCharacters) && textStorage.editedRange.length == added
		change = change == .none && onlyAdds && (1...64).contains(added) ? .typed : .other
	}

	/// The text's height at `width`. `UITextView.sizeThatFits` lays the whole note out again on every call,
	/// and SwiftUI asks after every save and sync as well as every keystroke. So the last answer is kept
	/// while nothing changes, and typed text is measured from the layout TextKit 2 already holds. Anything
	/// else goes to UIKit: after deletions or several edits in a row TextKit 2's own measure can be wrong.
	func computedContentHeight(forWidth width: CGFloat) -> CGFloat {
		defer { change = .none }
		if let measured, measured.width == width {
			if change == .none { return measured.height }
			if change == .typed, textContainer.size.width == width,
			   let textLayoutManager, let content = textLayoutManager.textContentManager
			{
				textLayoutManager.ensureLayout(for: content.documentRange)
				let height = ceil(textLayoutManager.usageBoundsForTextContainer.height)
				// UIKit keeps the container as tall as the view, and text is laid out only as far as it
				// reaches. Within two rows of its bottom the text may run past it, so ask UIKit.
				if height <= textContainer.size.height - 2 * LichenMetrics.kozoRowHeight {
					self.measured = (width, height)
					return height
				}
			}
		}
		let height = ceil(sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
		measured = (width, height)
		return height
	}

	override func didMoveToWindow() {
		super.didMoveToWindow()
		guard readingTap.view == nil else { return }
		readingTapDelegate.textView = self
		readingTap.delegate = readingTapDelegate
		readingTap.addTarget(self, action: #selector(readingTapped))
		addGestureRecognizer(readingTap)
	}

	var links: [NoteLink] {
		let text = text ?? ""
		if linkCache.text != text {
			linkCache = (text, NoteLinks.find(in: text))
		}
		return linkCache.links
	}

	/// Switches to editing (expanding links) and brings up the keyboard, caret at `location` if given.
	func startEditing(at location: Int? = nil) {
		guard allowsEditing else { return }
		if !isEditingNote {
			isEditingNote = true
			isEditable = true
			updateLinkDisplay()
		}
		_ = becomeFirstResponder()
		if let location {
			selectedRange = NSRange(location: location, length: 0)
		}
	}

	/// A tap on plain text while reading: find the spot in the shortened layout, then start editing there.
	func startEditing(at point: CGPoint) {
		let location = closestPosition(to: point).map { offset(from: beginningOfDocument, to: $0) }
		startEditing(at: location ?? (text as NSString?)?.length ?? 0)
	}

	@objc private func readingTapped() {
		if readingTap.state == .ended {
			startEditing(at: readingTap.location(in: self))
		}
	}

	override func becomeFirstResponder() -> Bool {
		let ok = super.becomeFirstResponder()
		if ok {
			onFocus()
		}
		return ok
	}

	override func resignFirstResponder() -> Bool {
		let ok = super.resignFirstResponder()
		if ok, isEditingNote {
			isEditingNote = false
			isEditable = false
			updateLinkDisplay()
		}
		return ok
	}

	/// Reading: links get the link attribute (on the part shown) and long ones shrink their scheme, `www.`,
	/// and path past two parts to nothing. Editing: plain base style. Only attributes change; the text,
	/// and so the saved note, always keeps the whole URL. `rebase` restyles even with no links.
	func updateLinkDisplay(rebase: Bool = false) {
		let shown = isEditingNote ? [] : links
		guard rebase || !shown.isEmpty || decoratesLinks, !baseAttributes.isEmpty else { return }
		let storage = textStorage
		let selection = selectedRange
		storage.beginEditing()
		storage.setAttributes(baseAttributes, range: NSRange(location: 0, length: storage.length))
		let font = baseAttributes[.font] as? UIFont
		for link in shown {
			storage.addAttribute(.link, value: link.url, range: shortensLinks ? link.shortRange ?? link.range : link.range)
			guard shortensLinks, let font else { continue }
			for range in link.hiddenRanges {
				storage.addAttributes([.font: UIFont(descriptor: font.fontDescriptor, size: 0.01), .foregroundColor: UIColor.clear], range: range)
			}
		}
		storage.endEditing()
		selectedRange = selection
		decoratesLinks = !shown.isEmpty
		// UITextView has no plain-text mode; never let typing pick up a link or hidden style.
		typingAttributes = baseAttributes
		invalidateIntrinsicContentSize()
	}

	/// The link drawn under `point`, hit-testing only the fragment at `point` so taps beside a short line still edit.
	func link(at point: CGPoint) -> NoteLink? {
		guard !links.isEmpty,
			  let textLayoutManager,
			  let contentManager = textLayoutManager.textContentManager
		else { return nil }
		let inset = textContainerInset
		let containerPoint = CGPoint(x: point.x - inset.left, y: point.y - inset.top)
		guard let fragment = textLayoutManager.textLayoutFragment(for: containerPoint),
			  fragment.layoutFragmentFrame.contains(containerPoint)
		else { return nil }
		let start = contentManager.offset(from: contentManager.documentRange.location, to: fragment.rangeInElement.location)
		let end = contentManager.offset(from: contentManager.documentRange.location, to: fragment.rangeInElement.endLocation)
		guard start != NSNotFound, end != NSNotFound, end > start else { return nil }
		let fragmentRange = NSRange(location: start, length: end - start)
		return links.first { link in
			let visible = shortensLinks && !isEditingNote ? link.shortRange ?? link.range : link.range
			guard NSIntersectionRange(visible, fragmentRange).length > 0 else { return false }
			return rects(for: visible).contains { $0.contains(point) }
		}
	}

	func rects(for range: NSRange) -> [CGRect] {
		let inset = textContainerInset
		return textLayoutManager?.segmentRects(for: range).map { $0.offsetBy(dx: inset.left, dy: inset.top) } ?? []
	}

	override var keyCommands: [UIKeyCommand]? {
		let tab = UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(handleIndent))
		tab.wantsPriorityOverSystemBehavior = true
		let backtab = UIKeyCommand(input: "\t", modifierFlags: .shift, action: #selector(handleUnindent))
		backtab.wantsPriorityOverSystemBehavior = true
		return [tab, backtab]
	}

	@objc private func handleIndent() {
		insertText("  ")
	}

	@objc private func handleUnindent() {
		let ns = (text ?? "") as NSString
		let sel = selectedRange
		let lineRange = ns.lineRange(for: NSRange(location: sel.location, length: 0))
		let line = ns.substring(with: lineRange)
		let removeCount = line.hasPrefix("  ") ? 2 : (line.hasPrefix(" ") || line.hasPrefix("\t") ? 1 : 0)
		guard removeCount > 0,
			  let startPos = position(from: beginningOfDocument, offset: lineRange.location),
			  let endPos = position(from: startPos, offset: removeCount),
			  let uiRange = textRange(from: startPos, to: endPos)
		else { return }
		replace(uiRange, withText: "")
	}
}

/// Lets the reading tap begin only on plain text, so the system's link tap handles links, and run
/// alongside the text view's own recognizers.
private final class ReadingTapDelegate: NSObject, UIGestureRecognizerDelegate {
	weak var textView: LichenUITextView?

	func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
		guard let textView, !textView.isEditingNote, textView.allowsEditing else { return false }
		return textView.link(at: gestureRecognizer.location(in: textView)) == nil
	}

	func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
		true
	}
}
#endif
