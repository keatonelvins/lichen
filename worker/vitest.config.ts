import { cloudflareTest } from "@cloudflare/vitest-plugin";
import { defineConfig } from "vite-plus";

export default defineConfig({
	plugins: [
		cloudflareTest({
			config: true,
			miniflare: {
				bindings: {
					AUTH_TOKEN: "test-lichen-bearer-token-2026",
				},
			},
		}),
	],
});
