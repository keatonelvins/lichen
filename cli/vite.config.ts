import { defineConfig } from "vite-plus";

export default defineConfig({
	pack: {
		entry: ["src/bin.ts"],
		format: ["esm"],
		platform: "node",
		target: "node26",
		clean: true,
		banner: {
			js: "#!/usr/bin/env node",
		},
	},
	fmt: { useTabs: true },
	lint: {
		options: { typeAware: true, typeCheck: true },
	},
});
