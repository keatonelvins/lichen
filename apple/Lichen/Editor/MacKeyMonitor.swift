#if os(macOS)
import AppKit
import LichenCore
import SwiftUI

/// Zero-latency local AppKit keyDown monitor implementing Lichen's macOS keyboard system.
/// Strictly uses `⌘` for command shortcuts (never aliasing `⌃` so native macOS Emacs bindings
/// `⌃A/E/K/N/P` stay intact inside editors). Never steals keys during IME composition (`hasMarkedText`).
@MainActor
final class MacKeyboardController {
	private let model: AppModel
	private var monitor: Any?

	init(model: AppModel) {
		self.model = model
	}

	func install() {
		guard monitor == nil else { return }
		monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
			guard let self else { return event }
			return self.handle(event) ? nil : event
		}
	}

	func uninstall() {
		if let monitor {
			NSEvent.removeMonitor(monitor)
			self.monitor = nil
		}
	}

	private var resolvedColorScheme: ColorScheme {
		let appearance = NSApp.keyWindow?.effectiveAppearance ?? NSApp.effectiveAppearance
		return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
	}

	private func isEditingText() -> Bool {
		guard let responder = NSApp.keyWindow?.firstResponder else { return false }
		return responder is NSTextView || responder is NSTextField
	}

	private func hasActiveIMEComposition() -> Bool {
		guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView else {
			return false
		}
		return textView.hasMarkedText()
	}

	/// The title or body field last edited in this note, falling back to the body editor.
	private func blurredNoteField() -> NSTextView? {
		if let field = LichenTextView.lastFocused, field.window === NSApp.keyWindow { return field }
		return noteEditor()
	}

	private func noteEditor(in view: NSView? = NSApp.keyWindow?.contentView) -> LichenNSTextView? {
		guard let view else { return nil }
		return view as? LichenNSTextView ?? view.subviews.lazy.compactMap { self.noteEditor(in: $0) }.first
	}

	private func blurTextEditor() {
		NSApp.keyWindow?.makeFirstResponder(nil)
	}

	private func isStandardSystemCommand(hasCmd: Bool, hasShift: Bool, chars: String) -> Bool {
		guard hasCmd else { return false }
		return !hasShift && ["q", "w", "m", "h", "c", "a"].contains(chars)
	}

	private func isTextEditingCommand(hasCmd: Bool, chars: String) -> Bool {
		hasCmd && ["q", "w", "m", "c", "v", "x", "a", "z"].contains(chars)
	}

	private func handle(_ event: NSEvent) -> Bool {
		if hasActiveIMEComposition() {
			return false
		}

		let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
		let hasCmd = mods.contains(.command) && !mods.contains(.control) && !mods.contains(.option)
		let hasShift = mods.contains(.shift)
		let hasCtrlOnly = mods == .control
		let noMods = mods.subtracting([.numericPad, .function]).isEmpty
		let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
		let keyCode = event.keyCode

		// 1. Keys sheet
		if model.keysSheetOpen {
			if isStandardSystemCommand(hasCmd: hasCmd, hasShift: hasShift, chars: chars) {
				return false
			}
			if keyCode == 53 || event.characters == "?" {
				model.keysSheetOpen = false
			}
			return true
		}

		// 2. Unified Palette (`⌘K`)
		if model.paletteOpen {
			if keyCode == 53 { // Esc
				if model.paletteSubmode != .root {
					model.paletteSubmode = .root
					model.paletteErrorMessage = nil
				} else {
					model.closePalette()
				}
				return true
			}
			if hasCmd && !hasShift && chars == "k" {
				model.closePalette()
				return true
			}
			if hasCmd {
				return !isTextEditingCommand(hasCmd: hasCmd, chars: chars)
			}
			if model.paletteSubmode == .root {
				if keyCode == 125 || (hasCtrlOnly && chars == "n") {
					model.movePaletteCursor(delta: 1)
					return true
				}
				if keyCode == 126 || (hasCtrlOnly && chars == "p") {
					model.movePaletteCursor(delta: -1)
					return true
				}
				if (noMods && chars == ";") || keyCode == 36 {
					if model.paletteRows.indices.contains(model.paletteCursorIndex) {
						model.runPaletteRow(model.paletteRows[model.paletteCursorIndex], resolvedColorScheme: resolvedColorScheme)
						return true
					}
				}
			}
			return false
		}

		// 3. History drawer (`⌘⇧H`)
		if model.historyOpen {
			if isStandardSystemCommand(hasCmd: hasCmd, hasShift: hasShift, chars: chars) {
				return false
			}
			if keyCode == 53 || (noMods && chars == "h") || keyCode == 123 {
				model.historyOpen = false
				return true
			}
			if hasCmd && hasShift && chars == "h" {
				model.historyOpen = false
				return true
			}
			let count = model.historyRevisions.count
			if count > 0 {
				if keyCode == 125 || (noMods && chars == "j") {
					model.selectedRevisionIndex = (model.selectedRevisionIndex + 1) % count
					return true
				}
				if keyCode == 126 || (noMods && chars == "k") {
					model.selectedRevisionIndex = (model.selectedRevisionIndex - 1 + count) % count
					return true
				}
				if noMods && chars == "r" {
					model.restoreRevision(model.historyRevisions[model.selectedRevisionIndex])
					return true
				}
			}
			return true
		}

		// 4. Global `⌘` shortcuts
		if hasCmd {
			if !hasShift && chars == "k" {
				model.openPalette(isDark: resolvedColorScheme == .dark)
				return true
			}
			if !hasShift && chars == "[" {
				model.navigateBack()
				return true
			}
			if !hasShift && chars == "]" {
				model.navigateForward()
				return true
			}
			if !hasShift && chars == "j" {
				model.openOrCreateTodayJournal()
				return true
			}
			if !hasShift && chars == "n" {
				model.createNewNote()
				return true
			}
			if hasShift && chars == "h", let active = model.activeNote, !active.isDeleted {
				model.openHistory()
				return true
			}
			if hasShift && chars == "e", model.activeNote?.space == .cut {
				model.toggleCutEditing()
				return true
			}
			if !hasShift {
				switch chars {
				case "1": model.navigate(to: .list(.note)); return true
				case "2": model.navigate(to: .list(.journal)); return true
				case "3": model.navigate(to: .list(.cut)); return true
				default: break
				}
			}
			if !hasShift, !isEditingText(), case .list = model.currentRoute {
				if keyCode == 51 {
					model.deleteCursorItem()
					return true
				}
				if chars == "z", model.canUndoDelete {
					model.undoLastDelete()
					return true
				}
			}
			// A blurred field isn't in the responder chain, so route undo to it directly.
			if chars == "z", !isEditingText(), case .note = model.currentRoute, let undo = blurredNoteField()?.undoManager {
				if hasShift {
					if undo.canRedo { undo.redo() }
				} else if undo.canUndo {
					undo.undo()
				}
				return true
			}
			return false
		}

		// 5. Escape: 1st blurs editor, 2nd returns to list
		if keyCode == 53 {
			if isEditingText() {
				blurTextEditor()
				model.flushActiveBufferIfDirty()
				return true
			}
			if case .list(let space) = model.currentRoute {
				if space == .trash {
					model.navigate(to: .list(.note))
				}
				return true
			}
			model.exitToSpaceList()
			return true
		}

		if isEditingText() {
			return false
		}

		if event.characters == "?" {
			model.keysSheetOpen = true
			return true
		}

		guard noMods else { return false }

		// 6. Unmodified global navigation outside text inputs
		switch chars {
		case "a": model.navigate(to: .list(.note)); return true
		case "s": model.navigate(to: .list(.journal)); return true
		case "d": model.navigate(to: .list(.cut)); return true
		case "h": model.navigateBack(); return true
		case "l": model.navigateForward(); return true
		default: break
		}

		if keyCode == 123 { model.navigateBack(); return true }
		if keyCode == 124 { model.navigateForward(); return true }

		// 7. Route-specific unmodified keys
		switch model.currentRoute {
		case .list(let space):
			if chars == "j" || keyCode == 125 {
				model.moveListCursor(delta: 1)
				return true
			}
			if chars == "k" || keyCode == 126 {
				model.moveListCursor(delta: -1)
				return true
			}
			if chars == ";" || keyCode == 36 {
				model.openCursorItem()
				return true
			}
			if chars == "g" {
				model.cycleSort(for: space)
				return true
			}
			if space == .trash && chars == "r" {
				model.restoreCursorTrashedNote()
				return true
			}
			if space == .cut && chars == "u" {
				model.toggleCursorCutRead()
				return true
			}
			return true

		case .note:
			if chars == "j" || keyCode == 125 {
				model.requestSmoothScroll(deltaY: LichenMetrics.readingScrollStep)
				return true
			}
			if chars == "k" || keyCode == 126 {
				model.requestSmoothScroll(deltaY: -LichenMetrics.readingScrollStep)
				return true
			}
			if let note = model.activeNote {
				if note.isDeleted {
					if chars == "r" {
						model.restoreNote(id: note.id)
						return true
					}
				} else if note.space == .cut && !model.cutEditing {
					if chars == "u" {
						model.toggleNoteRead(id: note.id)
						return true
					}
				} else {
					if chars == ";" || keyCode == 36 {
						model.requestFocus(.bodyEnd)
						return true
					}
					if chars == "o" {
						model.requestFocus(.bodyNewLine)
						return true
					}
					if chars == "r" {
						model.requestFocus(.title)
						return true
					}
				}
			}
		}

		return false
	}
}
#endif
