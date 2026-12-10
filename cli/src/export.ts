import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join, relative, resolve } from "node:path";
import type { NoteRecord } from "./client.ts";

const MANIFEST_NAME = ".lichen-export.json";

interface ExportManifest {
	v: 1;
	files: string[];
}

function yamlQuote(value: string): string {
	return JSON.stringify(value);
}

export function renderNoteMarkdown(note: NoteRecord): string {
	const lines = [
		"---",
		`id: ${yamlQuote(note.id)}`,
		`slug: ${yamlQuote(note.slug)}`,
		`space: ${yamlQuote(note.space)}`,
		`title: ${yamlQuote(note.title)}`,
		`created_at: ${yamlQuote(note.created_at)}`,
		`updated_at: ${yamlQuote(note.updated_at)}`,
	];
	if (note.source_url) lines.push(`source_url: ${yamlQuote(note.source_url)}`);
	if (note.author) lines.push(`author: ${yamlQuote(note.author)}`);
	if (note.published_at) lines.push(`published_at: ${yamlQuote(note.published_at)}`);
	if (note.read_at) lines.push(`read_at: ${yamlQuote(note.read_at)}`);
	lines.push("---", "");
	const body = note.body.endsWith("\n") || note.body.length === 0 ? note.body : `${note.body}\n`;
	return `${lines.join("\n")}${body}`;
}

function safeBaseName(slug: string, id: string): string {
	const cleaned = slug.replace(/[^a-zA-Z0-9._-]+/g, "-").replace(/^-+|-+$/g, "");
	return cleaned.length > 0 ? cleaned : id;
}

export interface ExportStats {
	notes: number;
	journal: number;
	cuts: number;
	removed: number;
}

/**
 * Write a deterministic Git-friendly snapshot directory:
 * - `notes/<slug>.md`, `journal/<YYYY-MM-DD>.md`, `cuts/<slug>.md`
 * - Tracks exported files in `.lichen-export.json` so ONLY previously exported
 *   files are ever pruned, and refuses to prune on an empty snapshot unless `forcePruneEmpty` is set.
 */
export function writeExportDirectory(
	targetDir: string,
	notes: NoteRecord[],
	options?: { forcePruneEmpty?: boolean },
): ExportStats {
	const spaceFolders = {
		note: "notes",
		journal: "journal",
		cut: "cuts",
	} as const;

	mkdirSync(targetDir, { recursive: true });
	mkdirSync(join(targetDir, "notes"), { recursive: true });
	mkdirSync(join(targetDir, "journal"), { recursive: true });
	mkdirSync(join(targetDir, "cuts"), { recursive: true });

	const manifestPath = join(targetDir, MANIFEST_NAME);
	let previousManagedFiles: string[] = [];
	if (existsSync(manifestPath)) {
		try {
			const parsed = JSON.parse(readFileSync(manifestPath, "utf8")) as Partial<ExportManifest>;
			if (parsed.v === 1 && Array.isArray(parsed.files)) {
				previousManagedFiles = parsed.files.filter((f): f is string => typeof f === "string");
			}
		} catch {
			previousManagedFiles = [];
		}
	}

	const sortedNotes = [...notes].sort((a, b) => a.id.localeCompare(b.id));
	const usedLowerRelPaths = new Set<string>();
	const writtenRelPaths: string[] = [];
	const counts = { note: 0, journal: 0, cut: 0 };

	for (const note of sortedNotes) {
		const folder = spaceFolders[note.space];
		if (!folder) continue;
		const base = safeBaseName(note.slug, note.id);
		let filename = `${base}.md`;
		let relPath = `${folder}/${filename}`;
		if (usedLowerRelPaths.has(relPath.toLowerCase())) {
			const shortId =
				note.id
					.replace(/[^a-zA-Z0-9]/g, "")
					.slice(-6)
					.toLowerCase() || "dup";
			filename = `${base}-${shortId}.md`;
			relPath = `${folder}/${filename}`;
		}
		usedLowerRelPaths.add(relPath.toLowerCase());
		writtenRelPaths.push(relPath);
		counts[note.space]++;
		writeFileSync(join(targetDir, relPath), renderNoteMarkdown(note), "utf8");
	}

	const allowPrune =
		previousManagedFiles.length > 0 && (notes.length > 0 || options?.forcePruneEmpty === true);

	const resolvedRoot = resolve(targetDir);
	let removed = 0;
	if (allowPrune) {
		for (const prevRel of previousManagedFiles) {
			if (!usedLowerRelPaths.has(prevRel.toLowerCase())) {
				const full = resolve(resolvedRoot, prevRel);
				const relFromRoot = relative(resolvedRoot, full);
				if (
					relFromRoot.length === 0 ||
					relFromRoot.startsWith("..") ||
					relFromRoot.includes("..\\")
				) {
					continue;
				}
				if (existsSync(full)) {
					rmSync(full);
					removed++;
				}
			}
		}
	}

	const nextManifest: ExportManifest = {
		v: 1,
		files: allowPrune
			? writtenRelPaths.sort()
			: Array.from(new Set([...previousManagedFiles, ...writtenRelPaths])).sort(),
	};
	writeFileSync(manifestPath, `${JSON.stringify(nextManifest, null, 2)}\n`, "utf8");

	return {
		notes: counts.note,
		journal: counts.journal,
		cuts: counts.cut,
		removed,
	};
}
