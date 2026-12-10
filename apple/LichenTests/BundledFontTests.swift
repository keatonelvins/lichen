import CoreText
import Foundation
import Testing
@testable import Lichen

@MainActor
struct BundledFontTests {
	/// Verify every bundled `.ttf` is packaged in the app bundle and resolves to the exact
	/// requested PostScript face (never silently substituting a system fallback).
	@Test(arguments: Typeface.allCases)
	func `bundled face is packaged and resolves without fallback`(typeface: Typeface) {
		#expect(Bundle.main.url(forResource: typeface.rawValue, withExtension: "ttf") != nil)
		let font = typeface.platformFont(size: 15) as CTFont
		#expect(CTFontCopyPostScriptName(font) as String == typeface.rawValue)
		#if !os(macOS)
		let byName = CTFontCreateWithName(typeface.rawValue as CFString, 15, nil)
		#expect(CTFontCopyPostScriptName(byName) as String == typeface.rawValue)
		#endif
	}
}
