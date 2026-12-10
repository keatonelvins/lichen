import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum InlineTitleStyle {
	case leftTrack
	case top
}

/// Editable muted Kozo title field for every note, journal day, and Cut: a flush-right wrapping side head in
/// the left 13ch spine (Mac), level with body line 1, or top-left (wrapping on compact Mac; one line that scrolls
/// sideways while editing on iPhone). Never truncated, never auto-selects text when opened.
/// Strictly three colours (inverse ink background + ground text on selection).
struct InlineTitleField: View {
	let text: String
	let style: InlineTitleStyle
	let isEditable: Bool
	let focusPulse: EditorFocusPulse?
	let onChange: (String) -> Void
	let onDropToBody: () -> Void

	@State private var focusTrigger = 0

	var body: some View {
		if isEditable {
			LichenInputField(
				text: text,
				placeholder: "untitled",
				alignment: alignment,
				// A vertical SwiftUI `TextField` takes Return as a typed newline, so the iPhone field stays one line.
				isMultiline: Self.wraps,
				isMutedWhenUnfocused: true,
				focusTrigger: focusTrigger,
				onChange: { newValue in
					let cleaned = newValue.replacingOccurrences(of: "\n", with: "")
					if cleaned != text {
						onChange(cleaned)
					}
				},
				onSubmit: onDropToBody,
				onDownArrow: onDropToBody
			)
			.onAppear {
				if let pulse = focusPulse, case .title = pulse.target {
					focusTrigger += 1
				}
			}
			.onChange(of: focusPulse) { _, pulse in
				guard let pulse, case .title = pulse.target else { return }
				focusTrigger += 1
			}
		} else {
			Text(verbatim: text.isEmpty ? "untitled" : text)
				.font(.kozo)
				#if os(macOS)
				// Baselines where the editable field's text view (and the body beside it) puts them.
				.gridLines(.kozo)
				#else
				.lines(.kozo)
				#endif
				.foregroundStyle(Color(.muted))
				.multilineTextAlignment(alignment)
				.frame(maxWidth: .infinity, alignment: frameAlignment)
				// A Cut's title stays mounted from read mode to edit mode, so a focus request counted while it
				// was last editable must not replay into the next field.
				.onAppear { focusTrigger = 0 }
		}
	}

	#if os(macOS)
	private static let wraps = true
	#else
	private static let wraps = false
	#endif

	private var alignment: TextAlignment {
		style == .leftTrack ? .trailing : .leading
	}

	private var frameAlignment: Alignment {
		style == .leftTrack ? .trailing : .leading
	}
}

// MARK: - Strict Three-Colour Native Input Field

#if os(macOS)

/// macOS `NSTextView`-backed input field guaranteeing:
/// - Strict three-colour inverse selection (`Ink` background + `Ground` text), never system highlight.
/// - Zero automatic select-all when focused (places caret cleanly at end).
/// - Exact `24pt` Kozo line height so left-track side-head titles share line 1's baseline with `PlainTextEditor`.
struct LichenInputField: NSViewRepresentable {
	let text: String
	let placeholder: String
	var ghostSuffix: String = ""
	var alignment: TextAlignment = .leading
	var isMultiline: Bool = false
	var isMutedWhenUnfocused: Bool = false
	var isEnabled: Bool = true
	var focusTrigger: Int = 0
	let onChange: (String) -> Void
	var onSubmit: () -> Void = {}
	var onDownArrow: (() -> Void)? = nil
	var onTab: (() -> Bool)? = nil

	final class Coordinator: NSObject, NSTextViewDelegate {
		var parent: LichenInputField
		var isProgrammaticUpdate = false
		var lastFocusTrigger = 0
		var isFocused = false
		let undoManager = UndoManager()
		weak var textView: LichenFieldTextView?

		init(_ parent: LichenInputField) {
			self.parent = parent
			super.init()
			// TextKit 2 sends no `textDidChange` for undo and redo (see `PlainTextEditor.Coordinator`).
			for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
				NotificationCenter.default.addObserver(self, selector: #selector(undoDidChangeText), name: name, object: undoManager)
			}
		}

		@objc private func undoDidChangeText() {
			if let textView, !textView.hasMarkedText() {
				parent.onChange(textView.string)
			}
		}

		func undoManager(for view: NSTextView) -> UndoManager? {
			undoManager
		}

		func textDidBeginEditing(_ notification: Notification) {
			isFocused = true
			if let tv = notification.object as? LichenFieldTextView {
				applyStyle(to: tv)
			}
		}

		func textDidEndEditing(_ notification: Notification) {
			isFocused = false
			if let tv = notification.object as? LichenFieldTextView {
				applyStyle(to: tv)
			}
		}

		func textDidChange(_ notification: Notification) {
			guard !isProgrammaticUpdate, let tv = notification.object as? LichenFieldTextView else { return }
			// Never push partial IME composition or clobber marked-text styling.
			guard !tv.hasMarkedText() else { return }
			let raw = tv.string
			if raw.contains("\n") || raw.contains("\r") {
				let cleaned = raw
					.replacingOccurrences(of: "\r\n", with: " ")
					.replacingOccurrences(of: "\n", with: " ")
					.replacingOccurrences(of: "\r", with: " ")
				isProgrammaticUpdate = true
				tv.string = cleaned
				applyStyle(to: tv)
				isProgrammaticUpdate = false
				parent.onChange(cleaned)
				return
			}
			tv.invalidateIntrinsicContentSize()
			tv.needsDisplay = true
			parent.onChange(raw)
		}

		func applyStyle(to tv: LichenFieldTextView) {
			let ink = NSColor(named: "Ink") ?? .labelColor
			let muted = NSColor(named: "Muted") ?? .secondaryLabelColor
			let textColor = (parent.isMutedWhenUnfocused && !isFocused) ? muted : ink

			let font = LichenFieldTextView.font
			let lineHeight = LichenMetrics.kozoLineHeight

			let nsAlign: NSTextAlignment = switch parent.alignment {
			case .trailing: .right
			case .center: .center
			case .leading: .left
			}

			let para = NSMutableParagraphStyle()
			para.minimumLineHeight = lineHeight
			para.maximumLineHeight = lineHeight
			para.alignment = nsAlign
			para.lineBreakMode = parent.isMultiline ? .byWordWrapping : .byClipping

			let attrs: [NSAttributedString.Key: Any] = [
				.font: font,
				.foregroundColor: textColor,
				.paragraphStyle: para,
			]

			tv.font = font
			tv.textColor = textColor
			tv.alignment = nsAlign
			tv.defaultParagraphStyle = para
			tv.typingAttributes = attrs
			tv.insertionPointColor = ink
			tv.placeholderString = parent.placeholder
			tv.ghostSuffixString = parent.ghostSuffix
			tv.placeholderColor = muted
			tv.configuredAlignment = nsAlign

			if !tv.hasMarkedText(), let storage = tv.textStorage, storage.length > 0 {
				let selected = tv.selectedRanges
				storage.beginEditing()
				storage.setAttributes(attrs, range: NSRange(location: 0, length: storage.length))
				storage.endEditing()
				tv.selectedRanges = selected
			}
			tv.needsDisplay = true
		}
	}

	func makeCoordinator() -> Coordinator {
		Coordinator(self)
	}

	func makeNSView(context: Context) -> LichenFieldTextView {
		let tv = LichenFieldTextView()
		tv.delegate = context.coordinator
		context.coordinator.textView = tv
		tv.isRichText = false
		tv.importsGraphics = false
		tv.allowsUndo = true
		tv.drawsBackground = false
		tv.isAutomaticQuoteSubstitutionEnabled = false
		tv.isAutomaticDashSubstitutionEnabled = false
		tv.isAutomaticSpellingCorrectionEnabled = false
		tv.isAutomaticTextReplacementEnabled = false
		tv.isContinuousSpellCheckingEnabled = false
		tv.isGrammarCheckingEnabled = false
		tv.writingToolsBehavior = .none
		tv.isHorizontallyResizable = false
		// SwiftUI owns the height via `sizeThatFits`; disabling AppKit's vertical auto-resize prevents
		// NSTextView from shrinking to the bottom of its non-flipped hosting container on keystrokes.
		tv.isVerticallyResizable = false
		tv.textContainerInset = .zero
		tv.textContainer?.lineFragmentPadding = 0
		tv.textContainer?.widthTracksTextView = true
		tv.textContainer?.heightTracksTextView = false
		tv.textContainer?.maximumNumberOfLines = isMultiline ? 0 : 1
		tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		tv.setContentHuggingPriority(.required, for: .vertical)

		wireHandlers(on: tv, coordinator: context.coordinator, context: context)
		context.coordinator.isProgrammaticUpdate = true
		tv.string = text
		context.coordinator.applyStyle(to: tv)
		context.coordinator.isProgrammaticUpdate = false
		return tv
	}

	func updateNSView(_ tv: LichenFieldTextView, context: Context) {
		let coord = context.coordinator
		coord.parent = self
		wireHandlers(on: tv, coordinator: coord, context: context)
		tv.isEditable = isEnabled
		tv.isSelectable = isEnabled
		tv.textContainer?.maximumNumberOfLines = isMultiline ? 0 : 1

		if tv.string != text && !tv.hasMarkedText() {
			coord.isProgrammaticUpdate = true
			tv.string = text
			coord.isProgrammaticUpdate = false
			tv.invalidateIntrinsicContentSize()
		}
		coord.applyStyle(to: tv)

		if focusTrigger != coord.lastFocusTrigger {
			coord.lastFocusTrigger = focusTrigger
			let focus = { [weak tv] in
				guard let tv, let window = tv.window else { return }
				window.makeFirstResponder(tv)
				let end = (tv.string as NSString).length
				tv.setSelectedRange(NSRange(location: end, length: 0))
			}
			if tv.window != nil {
				focus()
			} else {
				Task { @MainActor in focus() }
			}
		}
	}

	func sizeThatFits(_ proposal: ProposedViewSize, nsView: LichenFieldTextView, context: Context) -> CGSize? {
		let width = proposal.width ?? LichenMetrics.measureWidth
		guard width > 0 else { return nil }
		if let container = nsView.textContainer, let layoutManager = nsView.layoutManager {
			// The container tracks the view's width, so it only wraps at `width` while the view is that wide.
			// Measuring at the view's current width instead returned the old layout's height whenever the
			// field kept its identity across a width change (left track to top and back).
			let current = nsView.frame.size
			if current.width != width { nsView.setFrameSize(NSSize(width: width, height: current.height)) }
			defer { if current.width != width { nsView.setFrameSize(current) } }
			layoutManager.ensureLayout(for: container)
			let used = layoutManager.usedRect(for: container)
			return CGSize(width: width, height: max(LichenMetrics.kozoLineHeight, ceil(used.height)))
		}
		return CGSize(width: width, height: LichenMetrics.kozoLineHeight)
	}

	private func wireHandlers(on tv: LichenFieldTextView, coordinator: Coordinator, context: Context) {
		tv.onFocus = context.environment.focusRequestHandled
		tv.onReturnKey = { coordinator.parent.onSubmit() }
		tv.onDownArrowKey = coordinator.parent.onDownArrow
		tv.onTabKey = coordinator.parent.onTab
		tv.onFocusChanged = { [weak coordinator, weak tv] focused in
			guard let coordinator, let tv else { return }
			if coordinator.isFocused != focused {
				coordinator.isFocused = focused
				coordinator.applyStyle(to: tv)
			}
		}
	}
}

final class LichenFieldTextView: LichenTextView {
	static let font = Typeface.kozo.platformFont(size: LichenMetrics.kozoSize)

	var onReturnKey: (() -> Void)?
	var onDownArrowKey: (() -> Void)?
	var onTabKey: (() -> Bool)?
	var onFocusChanged: ((Bool) -> Void)?
	var placeholderString: String = ""
	var ghostSuffixString: String = ""
	var placeholderColor: NSColor = .secondaryLabelColor
	var configuredAlignment: NSTextAlignment = .left

	override func setFrameSize(_ newSize: NSSize) {
		super.setFrameSize(newSize)
		if let container = textContainer, container.containerSize.width != newSize.width {
			container.containerSize = NSSize(width: newSize.width, height: .greatestFiniteMagnitude)
		}
	}

	override func becomeFirstResponder() -> Bool {
		let ok = super.becomeFirstResponder()
		if ok { onFocusChanged?(true) }
		return ok
	}

	override func resignFirstResponder() -> Bool {
		let ok = super.resignFirstResponder()
		if ok { onFocusChanged?(false) }
		return ok
	}

	override var intrinsicContentSize: NSSize {
		guard let container = textContainer, let layoutManager = layoutManager else {
			return NSSize(width: NSView.noIntrinsicMetric, height: LichenMetrics.kozoLineHeight)
		}
		layoutManager.ensureLayout(for: container)
		let used = layoutManager.usedRect(for: container)
		return NSSize(
			width: NSView.noIntrinsicMetric,
			height: max(LichenMetrics.kozoLineHeight, ceil(used.height))
		)
	}

	override func viewDidChangeEffectiveAppearance() {
		super.viewDidChangeEffectiveAppearance()
		insertionPointColor = NSColor(named: "Ink") ?? .labelColor
		needsDisplay = true
	}

	override func draw(_ dirtyRect: NSRect) {
		super.draw(dirtyRect)
		let para = NSMutableParagraphStyle()
		para.minimumLineHeight = LichenMetrics.kozoLineHeight
		para.maximumLineHeight = LichenMetrics.kozoLineHeight
		para.alignment = configuredAlignment

		let attrs: [NSAttributedString.Key: Any] = [
			.font: Self.font,
			.foregroundColor: placeholderColor,
			.paragraphStyle: para,
		]

		if string.isEmpty, !placeholderString.isEmpty {
			let ns = placeholderString as NSString
			ns.draw(in: bounds, withAttributes: attrs)
		} else if !ghostSuffixString.isEmpty, !string.isEmpty {
			let currentWidth = (string as NSString).size(withAttributes: [.font: Self.font]).width
			let suffixRect = NSRect(
				x: currentWidth,
				y: 0,
				width: max(0, bounds.width - currentWidth),
				height: bounds.height
			)
			(ghostSuffixString as NSString).draw(in: suffixRect, withAttributes: attrs)
		}
	}

	override func doCommand(by selector: Selector) {
		if selector == #selector(insertNewline(_:)) || selector == #selector(insertLineBreak(_:)) {
			onReturnKey?()
			return
		}
		if selector == #selector(insertTab(_:)) {
			if let onTabKey, onTabKey() {
				return
			}
			window?.selectNextKeyView(self)
			return
		}
		if selector == #selector(insertBacktab(_:)) {
			window?.selectPreviousKeyView(self)
			return
		}
		if selector == #selector(moveDown(_:)), let onDownArrowKey, selectedRange().location >= (string as NSString).length {
			onDownArrowKey()
			return
		}
		super.doCommand(by: selector)
	}
}

#else

/// iOS native input field with strict three-colour tint and focus trigger.
struct LichenInputField: View {
	let text: String
	let placeholder: String
	var ghostSuffix: String = ""
	var alignment: TextAlignment = .leading
	var isMultiline: Bool = false
	var isMutedWhenUnfocused: Bool = false
	var isEnabled: Bool = true
	var focusTrigger: Int = 0
	let onChange: (String) -> Void
	var onSubmit: () -> Void = {}
	var onDownArrow: (() -> Void)? = nil
	var onTab: (() -> Bool)? = nil

	@State private var draft: String = ""
	@FocusState private var isFocused: Bool
	@Environment(\.focusRequestHandled) private var focusRequestHandled

	var body: some View {
		ZStack(alignment: .leading) {
			if !ghostSuffix.isEmpty && !draft.isEmpty {
				HStack(spacing: 0) {
					Text(verbatim: draft).opacity(0)
					Text(verbatim: ghostSuffix).foregroundStyle(Color(.muted))
				}
				.font(.kozo)
				.allowsHitTesting(false)
			}
			TextField(
				"",
				text: $draft,
				prompt: Text(verbatim: placeholder).foregroundStyle(Color(.muted)),
				axis: isMultiline ? .vertical : .horizontal
			)
			.textFieldStyle(.plain)
			.writingToolsBehavior(.disabled)
			.font(.kozo)
			.foregroundStyle((isMutedWhenUnfocused && !isFocused) ? Color(.muted) : Color(.ink))
			.tint(Color(.ink))
			.multilineTextAlignment(alignment)
			.disabled(!isEnabled)
			.focused($isFocused)
			.onSubmit(onSubmit)
			.onAppear {
				if draft != text { draft = text }
				if focusTrigger > 0 { isFocused = true }
			}
			.onChange(of: text) { _, newValue in
				if draft != newValue { draft = newValue }
			}
			.onChange(of: draft) { oldValue, newValue in
				if newValue.contains("\n") {
					let isSingleReturnKey = isMultiline && newValue == oldValue + "\n"
					let cleaned = newValue
						.replacingOccurrences(of: "\r\n", with: " ")
						.replacingOccurrences(of: "\n", with: isSingleReturnKey ? "" : " ")
					draft = cleaned
					if cleaned != text { onChange(cleaned) }
					if isSingleReturnKey { onSubmit() }
					return
				}
				if newValue != text { onChange(newValue) }
			}
			.onChange(of: isFocused) { _, focused in
				if focused { focusRequestHandled() }
			}
			.onChange(of: focusTrigger) { _, count in
				if count > 0 { isFocused = true }
			}
		}
	}
}

#endif
