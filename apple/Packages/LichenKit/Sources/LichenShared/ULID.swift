import Foundation

/// Cryptographically random Crockford Base32 ULID generator, slugifier, and ISO-8601 date utilities.
public enum ULID {
	private static let alphabet: [UInt8] = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)

	public static func generate(date: Date = Date()) -> String {
		var time = UInt64(max(0, Int64((date.timeIntervalSince1970 * 1000.0).rounded(.down))))
		var chars = [UInt8](repeating: 48, count: 26)

		for i in stride(from: 9, through: 0, by: -1) {
			chars[i] = alphabet[Int(time & 31)]
			time >>= 5
		}

		var rng = SystemRandomNumberGenerator()
		var randomBytes = [UInt8](repeating: 0, count: 10)
		for i in 0..<10 {
			randomBytes[i] = UInt8.random(in: 0...255, using: &rng)
		}

		var bitBuffer: UInt32 = 0
		var bitCount = 0
		var outIdx = 10
		for byte in randomBytes {
			bitBuffer = (bitBuffer << 8) | UInt32(byte)
			bitCount += 8
			while bitCount >= 5 && outIdx < 26 {
				bitCount -= 5
				chars[outIdx] = alphabet[Int((bitBuffer >> bitCount) & 31)]
				outIdx += 1
			}
		}

		return String(decoding: chars, as: UTF8.self)
	}
}

public enum Slugifier {
	public static func slugify(_ input: String, fallbackPrefix: String = "note") -> String {
		slug(from: input) ?? "\(fallbackPrefix)-\(ULID.generate().suffix(6).lowercased())"
	}

	/// `nil` when `input` has no ASCII letters or digits.
	public static func slug(from input: String) -> String? {
		let folded = input
			.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
			.lowercased()

		var result = ""
		var lastWasDash = true
		for scalar in folded.unicodeScalars {
			if (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57) {
				result.unicodeScalars.append(scalar)
				lastWasDash = false
			} else if !lastWasDash {
				result.append("-")
				lastWasDash = true
			}
		}
		while result.hasSuffix("-") {
			result.removeLast()
		}
		if result.count > 80 {
			result = String(result.prefix(80))
			while result.hasSuffix("-") {
				result.removeLast()
			}
		}
		return result.isEmpty ? nil : result
	}

	public static func isISODate(_ value: String) -> Bool {
		let parts = value.split(separator: "-")
		guard parts.count == 3,
			  parts[0].count == 4,
			  parts[1].count == 2,
			  parts[2].count == 2,
			  let year = Int(parts[0]),
			  let month = Int(parts[1]),
			  let day = Int(parts[2])
		else {
			return false
		}
		var cal = Calendar(identifier: .gregorian)
		cal.timeZone = TimeZone(secondsFromGMT: 0)!
		let comps = DateComponents(year: year, month: month, day: day)
		guard let date = cal.date(from: comps) else { return false }
		let resolved = cal.dateComponents([.year, .month, .day], from: date)
		return resolved.year == year && resolved.month == month && resolved.day == day
	}
}

public enum LichenDate {
	public static func iso8601Now(_ date: Date = Date()) -> String {
		Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
	}

	public static func parseISO8601(_ string: String) -> Date? {
		switch parseUTCISO8601Fast(string) {
		case .parsed(let date):
			return date
		case .invalid:
			return nil
		case .fallback:
			if let d = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string) {
				return d
			}
			return try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(string)
		}
	}

	private enum FastISOParse {
		case parsed(Date)
		case invalid
		case fallback
	}

	/// Fast parser for canonical UTC ISO-8601 strings (`YYYY-MM-DDTHH:MM:SS[.fff...]Z`).
	private static func parseUTCISO8601Fast(_ string: String) -> FastISOParse {
		let bytes = Array(string.utf8)
		let count = bytes.count
		guard count >= 20,
			  bytes[4] == 45, bytes[7] == 45, // '-'
			  (bytes[10] == 84 || bytes[10] == 116), // 'T' or 't'
			  bytes[13] == 58, bytes[16] == 58, // ':'
			  (bytes[count - 1] == 90 || bytes[count - 1] == 122) // 'Z' or 'z'
		else {
			return .fallback
		}

		@inline(__always)
		func digits(_ start: Int, _ length: Int) -> Int? {
			var value = 0
			for i in start..<(start + length) {
				let c = bytes[i]
				guard c >= 48 && c <= 57 else { return nil }
				value = value * 10 + Int(c - 48)
			}
			return value
		}

		guard let year = digits(0, 4),
			  let month = digits(5, 2), (1...12).contains(month),
			  let day = digits(8, 2), (1...31).contains(day),
			  let hour = digits(11, 2), (0...23).contains(hour),
			  let minute = digits(14, 2), (0...59).contains(minute),
			  let second = digits(17, 2), (0...59).contains(second)
		else {
			return .invalid
		}

		let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
		let maxDay = switch month {
		case 2: isLeap ? 29 : 28
		case 4, 6, 9, 11: 30
		default: 31
		}
		guard day <= maxDay else { return .invalid }

		var fractional: Double = 0
		if count > 20 {
			guard bytes[19] == 46, count > 21 else { return .invalid } // '.'
			var scale = 0.1
			for i in 20..<(count - 1) {
				let c = bytes[i]
				guard c >= 48 && c <= 57 else { return .invalid }
				fractional += Double(c - 48) * scale
				scale *= 0.1
			}
		}

		// Howard Hinnant's civil-from-days inverse (days since 1970-01-01).
		let y = month <= 2 ? year - 1 : year
		let era = (y >= 0 ? y : y - 399) / 400
		let yoe = y - era * 400
		let mp = month > 2 ? month - 3 : month + 9
		let doy = (153 * mp + 2) / 5 + day - 1
		let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
		let days = era * 146_097 + doe - 719_468

		let seconds = Double(days) * 86_400.0
			+ Double(hour * 3600 + minute * 60 + second)
			+ fractional
		return .parsed(Date(timeIntervalSince1970: seconds))
	}

	/// Device-local `YYYY-MM-DD` for journal entries.
	public static func localDayString(for date: Date = Date(), timeZone: TimeZone = .current) -> String {
		var cal = Calendar(identifier: .gregorian)
		cal.timeZone = timeZone
		let comps = cal.dateComponents([.year, .month, .day], from: date)
		return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
	}

	/// Unified journal day display label (`fri dec  4`, always 10 monospace cells).
	public static func journalDayLabel(forYMD ymd: String, locale: Locale = .current) -> String {
		guard let date = parseLocalYMD(ymd) else { return ymd }
		var cal = Calendar(identifier: .gregorian)
		cal.timeZone = .current
		let day = cal.component(.day, from: date)
		let weekday = date.formatted(Date.FormatStyle(locale: locale).weekday(.abbreviated)).lowercased()
		let month = date.formatted(Date.FormatStyle(locale: locale).month(.abbreviated)).lowercased()
		let dayPadded = day < 10 ? " \(day)" : "\(day)"
		return "\(weekday) \(month) \(dayPadded)"
	}

	private static func parseLocalYMD(_ ymd: String) -> Date? {
		let parts = ymd.split(separator: "-")
		guard parts.count == 3,
			  let y = Int(parts[0]),
			  let m = Int(parts[1]),
			  let d = Int(parts[2])
		else { return nil }
		var cal = Calendar(identifier: .gregorian)
		cal.timeZone = .current
		return cal.date(from: DateComponents(year: y, month: m, day: d, hour: 12))
	}

	/// Unified compact lowercase date format:
	/// `now` / `4m` / `2h` / `3d` up to a week, then `nov 20` within the current year, then `2025-11-20`.
	public static func compactRelativeLabel(from iso: String, now: Date = Date(), timeZone: TimeZone = .current) -> String {
		guard let date = parseISO8601(iso) else { return "" }
		let delta = max(0, now.timeIntervalSince(date))
		if delta < 90 { return "now" }
		if delta < 3600 { return "\(Int(delta / 60))m" }
		if delta < 86_400 { return "\(Int(delta / 3600))h" }
		if delta < 7 * 86_400 { return "\(Int(delta / 86_400))d" }
		var cal = Calendar(identifier: .gregorian)
		cal.timeZone = timeZone
		let nowYear = cal.component(.year, from: now)
		let dateYear = cal.component(.year, from: date)
		if dateYear == nowYear {
			return date.formatted(.dateTime.month(.abbreviated).day()).lowercased()
		}
		let comps = cal.dateComponents([.year, .month, .day], from: date)
		return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
	}

	/// Clean host extraction for Cut editorial metadata (strips leading `www.`, lowercased).
	public static func prettyDomain(from urlString: String?) -> String? {
		guard let urlString, let url = URL(string: urlString), let host = url.host() else {
			return nil
		}
		let lower = host.lowercased()
		return lower.hasPrefix("www.") ? String(lower.dropFirst(4)) : lower
	}
}
