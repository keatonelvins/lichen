import { bindings, defineConfig, exports } from "cf/config";
import * as entrypoint from "./src/index.ts" with { type: "cf-worker" };

export default defineConfig({
	worker: {
		name: "lichen",
		compatibilityDate: "2026-12-03",
		entrypoint,
		domains: ["lichen.keatonelvins.com"],
		exports: {
			LichenStore: exports.durableObject({ storage: "sqlite" }),
		},
		env: {
			AUTH_TOKEN: bindings.secret(),
		},
		observability: {
			enabled: true,
			logs: {
				enabled: true,
				headSamplingRate: 1,
			},
			traces: {
				enabled: true,
				headSamplingRate: 1,
			},
		},
	},
});
