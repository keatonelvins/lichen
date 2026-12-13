import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

public enum AppAppearance: String, CaseIterable, Sendable {
	case system
	case light
	case dark

	var colorScheme: ColorScheme? {
		switch self {
		case .system: nil
		case .light: .light
		case .dark: .dark
		}
	}

	var paletteLabel: String {
		switch self {
		case .system: "system"
		case .light: "light"
		case .dark: "dark"
		}
	}

	var next: AppAppearance {
		switch self {
		case .system: .light
		case .light: .dark
		case .dark: .system
		}
	}

	#if os(iOS)
	var keyboardAppearance: UIKeyboardAppearance {
		switch self {
		case .system: .default
		case .light: .light
		case .dark: .dark
		}
	}

	var userInterfaceStyle: UIUserInterfaceStyle {
		switch self {
		case .system: .unspecified
		case .light: .light
		case .dark: .dark
		}
	}
	#endif
}

nonisolated enum LichenMetrics {
	static let kozoSize: CGFloat = 15
	/// Soft-wrapped line pitch (3pt gap over Kozo's 18pt glyph box).
	static let kozoLineHeight: CGFloat = 21
	/// Extra space after hard newlines and between list items (9pt gap = 3:1 ratio to wraps).
	static let kozoParagraphSpacing: CGFloat = 6
	/// Single-item row and newline pitch (`kozoLineHeight + kozoParagraphSpacing`).
	static let kozoRowHeight: CGFloat = kozoLineHeight + kozoParagraphSpacing // 27pt
	static let kozoCellWidth: CGFloat = 9
	static let metaTrackWidth: CGFloat = 13 * kozoCellWidth // 117pt
	static let measureWidth: CGFloat = 70 * kozoCellWidth   // 630pt
	static let compactStackThreshold: CGFloat = 1024
	static let columnGap: CGFloat = 40
	/// Mac side margin at every width: room for the cursor dash (20pt left of the text) to clear the window edge.
	static let spineMargin: CGFloat = 40
	static let topSilence: CGFloat = 48
	static let bottomSilence: CGFloat = 108 // 4 * 27pt
	static let readingScrollStep: CGFloat = 162 // 6 * 27pt
}

/// One text style's line geometry, for SwiftUI `Text` that can wrap.
struct LineSetting {
	let pitch: CGFloat
	let size: CGFloat
	let ascent: CGFloat
	let descent: CGFloat

	init(_ typeface: Typeface, size: CGFloat, pitch: CGFloat) {
		let font = typeface.platformFont(size: size)
		self.pitch = pitch
		self.size = size
		ascent = font.ascender.rounded()
		descent = (-font.descender).rounded()
	}

	static let kozo = LineSetting(.kozo, size: LichenMetrics.kozoSize, pitch: LichenMetrics.kozoLineHeight)
}

extension View {
	/// Sets wrapped lines exactly `pitch` apart and leaves everything else where the font puts it: the first
	/// baseline one ascent below the top, one descent below the last.
	///
	/// `.lineSpacing` can't do this. It adds to the font's own line (1.2em in Kozo), so
	/// `.lineSpacing(24 - 15)` gives 27pt lines, and it can't go below 1.2em at all. `.lineHeight(.exact)`
	/// gives the pitch, but puts the first baseline one font size down, so the padding moves it back.
	func lines(_ setting: LineSetting) -> some View {
		lineHeight(.exact(points: setting.pitch))
			.padding(.top, setting.ascent - setting.size)
			.padding(.bottom, setting.descent - (setting.pitch - setting.size))
	}

	/// `lines(_:)` plus the leading the note editor's text view puts above every line, so a block of `n` lines
	/// is exactly `n` pitches tall and its baselines fall where the editor's (and a side-head title's) do.
	func gridLines(_ setting: LineSetting) -> some View {
		lines(setting)
			.padding(.top, setting.pitch - setting.ascent - setting.descent)
	}
}
