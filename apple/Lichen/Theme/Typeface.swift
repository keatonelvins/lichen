import CoreText
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The one bundled face, keyed by PostScript name.
enum Typeface: String, CaseIterable {
	case kozo = "Kozo-Regular"

	#if os(macOS)
	/// Immutable CoreFoundation `CTFontDescriptor` wrapper (CoreText descriptors are immutable and thread-safe).
	private nonisolated struct ImmutableDescriptor: @unchecked Sendable {
		let value: CTFontDescriptor?
	}

	private nonisolated static let kozoDescriptor = ImmutableDescriptor(value: loadBundledDescriptor(named: "Kozo-Regular"))

	private nonisolated static func loadBundledDescriptor(named name: String) -> CTFontDescriptor? {
		guard let url = Bundle.main.url(forResource: name, withExtension: "ttf"),
			  let data = try? Data(contentsOf: url)
		else {
			return nil
		}
		return CTFontManagerCreateFontDescriptorFromData(data as CFData)
	}

	private nonisolated var bundledDescriptor: CTFontDescriptor? {
		switch self {
		case .kozo: Self.kozoDescriptor.value
		}
	}
	#endif

	/// Sizes are fixed by design: the type system does not scale with Dynamic Type.
	func font(size: CGFloat) -> Font {
		#if os(macOS)
		Font(platformFont(size: size))
		#else
		.custom(rawValue, fixedSize: size)
		#endif
	}

	#if os(macOS)
	func platformFont(size: CGFloat) -> NSFont {
		if let descriptor = bundledDescriptor {
			return CTFontCreateWithFontDescriptor(descriptor, size, nil) as NSFont
		}
		return NSFont(name: rawValue, size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
	}
	#else
	func platformFont(size: CGFloat) -> UIFont {
		UIFont(name: rawValue, size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
	}
	#endif
}

extension Font {
	/// The one Kozo size, used for everything.
	static let kozo = Typeface.kozo.font(size: LichenMetrics.kozoSize)
}
