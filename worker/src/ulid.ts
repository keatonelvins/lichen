const CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

/** Not monotonic: that would keep state in the isolate between requests. */
export function newUlid(nowMs: number = Date.now()): string {
	let time = Math.max(0, Math.floor(nowMs));
	const chars = Array.from<string>({ length: 26 });

	for (let i = 9; i >= 0; i--) {
		chars[i] = CROCKFORD[time & 31] ?? "0";
		time = Math.floor(time / 32);
	}

	const randomBytes = new Uint8Array(10);
	crypto.getRandomValues(randomBytes);

	// 80 bits -> 16 base32 chars (5 bits each)
	let bitBuffer = 0;
	let bitCount = 0;
	let outIdx = 10;
	for (const byte of randomBytes) {
		bitBuffer = (bitBuffer << 8) | byte;
		bitCount += 8;
		while (bitCount >= 5 && outIdx < 26) {
			bitCount -= 5;
			chars[outIdx++] = CROCKFORD[(bitBuffer >>> bitCount) & 31] ?? "0";
		}
	}

	return chars.join("");
}

export function slugify(input: string, fallbackPrefix = "note"): string {
	return slugBase(input) || `${fallbackPrefix}-${newUlid().slice(-6).toLowerCase()}`;
}

/** The slug `input` spells, or "" when it has no ASCII letters or digits. */
export function slugBase(input: string): string {
	return input
		.normalize("NFKD")
		.replace(/[\u0300-\u036f]/g, "")
		.toLowerCase()
		.replace(/[^a-z0-9]+/g, "-")
		.replace(/^-/, "")
		.slice(0, 80)
		.replace(/-$/, "");
}

export function isIsoDate(value: string): boolean {
	if (!/^\d{4}-\d{2}-\d{2}$/.test(value)) {
		return false;
	}
	const [yearStr, monthStr, dayStr] = value.split("-");
	const year = Number(yearStr);
	const month = Number(monthStr);
	const day = Number(dayStr);
	const d = new Date(Date.UTC(year, month - 1, day));
	return d.getUTCFullYear() === year && d.getUTCMonth() + 1 === month && d.getUTCDate() === day;
}
