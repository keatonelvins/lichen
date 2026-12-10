/**
 * Constant-time Bearer token verification using SHA-256 + Web Crypto timingSafeEqual.
 * Hashing first normalizes length so timing cannot leak secret length.
 */
export async function verifyBearerToken(
	authHeader: string | null,
	expectedToken: string | undefined,
): Promise<boolean> {
	if (!authHeader || !expectedToken || expectedToken.length === 0) {
		return false;
	}
	const match = /^Bearer\s+(.+)$/i.exec(authHeader.trim());
	if (!match?.[1]) {
		return false;
	}
	const provided = match[1];
	const encoder = new TextEncoder();
	const [providedHash, expectedHash] = await Promise.all([
		crypto.subtle.digest("SHA-256", encoder.encode(provided)),
		crypto.subtle.digest("SHA-256", encoder.encode(expectedToken)),
	]);
	return crypto.subtle.timingSafeEqual(providedHash, expectedHash);
}
