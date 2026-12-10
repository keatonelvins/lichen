import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

export const DEFAULT_API_URL = "https://lichen.keatonelvins.com";

export interface LichenConfig {
	url: string;
	token: string;
}

export function defaultConfigPath(env: NodeJS.ProcessEnv = process.env): string {
	const xdg = env.XDG_CONFIG_HOME;
	const base = xdg && xdg.length > 0 ? xdg : join(homedir(), ".config");
	return join(base, "lichen", "config.json");
}

export function loadConfig(env: NodeJS.ProcessEnv = process.env): LichenConfig {
	const path = defaultConfigPath(env);
	let fileUrl = "";
	let fileToken = "";

	if (existsSync(path)) {
		try {
			const parsed = JSON.parse(readFileSync(path, "utf8")) as Partial<LichenConfig>;
			if (typeof parsed.url === "string") fileUrl = parsed.url.trim();
			if (typeof parsed.token === "string") fileToken = parsed.token.trim();
		} catch (error) {
			throw new Error(
				`Failed to parse config at ${path}: ${error instanceof Error ? error.message : String(error)}`,
			);
		}
	}

	const url = (env.LICHEN_URL?.trim() || fileUrl || DEFAULT_API_URL).replace(/\/+$/, "");
	const token = env.LICHEN_TOKEN?.trim() || fileToken;
	return { url, token };
}

export function saveConfig(
	config: Partial<LichenConfig>,
	env: NodeJS.ProcessEnv = process.env,
): { path: string; config: LichenConfig } {
	const path = defaultConfigPath(env);
	const current = loadConfig({ ...env, LICHEN_URL: undefined, LICHEN_TOKEN: undefined });
	const next: LichenConfig = {
		url: (config.url?.trim() || current.url || DEFAULT_API_URL).replace(/\/+$/, ""),
		token: config.token !== undefined ? config.token.trim() : current.token,
	};

	const dir = dirname(path);
	mkdirSync(dir, { recursive: true, mode: 0o700 });
	chmodSync(dir, 0o700);

	// Atomic write with 0600 permissions from creation so token is never written to a 0644 file
	const tmpPath = `${path}.tmp-${process.pid}-${Date.now()}`;
	writeFileSync(tmpPath, `${JSON.stringify(next, null, 2)}\n`, { encoding: "utf8", mode: 0o600 });
	renameSync(tmpPath, path);
	return { path, config: next };
}
