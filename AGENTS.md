# lichen

Personal notes, journal, and reading (Cuts) app — live at https://lichen.keatonelvins.com (Workers Free). Flat, distractionless, offline-first, single-user.

## Layout & tooling

- `worker/` — Cloudflare Worker + single SQLite Durable Object (`cf dev`, `cf build`, `cf deploy --secrets-file ~/.config/lichen/worker-secrets.env`). Storage and sync only: no `nodejs_compat` and no server-side web fetching (Workers Free 10 ms CPU budget). `worker/scripts/backup.sh` copies the whole database to `~/Backups/lichen` nightly on `tock` (launchd job beside it).
- `cli/` — `lichen` CLI (`vp pack && vp install -g ~/ws/lichen/cli`; run `lichen --help` for commands/exit codes; auth lives in `~/.config/lichen/config.json`).
- `apple/` — SwiftUI multiplatform (macOS/iOS 26+) + Share Extension + `Packages/LichenKit` (`GRDB` + TextKit 2). Edit `apple/project.yml` and run `xcodegen generate` rather than editing the generated `.xcodeproj`.
- Bundled font: `Kozo-Regular.ttf` from `~/ws/kozo/fonts/`.
- Debug vs. Release isolation: Debug builds use `.debug` bundle ID, Keychain service, and `Application Support/Lichen-Debug/` so Xcode runs never hijack `hyper+L` or touch `~/Applications/Lichen.app`.

## Design

- **Plain text for writing:** notes and journal days are pure plain text (no inline markdown hiding or checkboxes); Cuts are clean Markdown rendered in a Kozo reader by default and editable via `⌘⇧E`.
- **Three colors only** (no grey washes, cards, borders, hairlines, or shadows): Light (`#ffffff` / `#000000` / `#595959`, e-ink ready) and Dark (`#000000` / `#fbfbfa` / `#82827d`).
- **One typeface & grid:** `Kozo` Regular only (`font-synthesis: none`), `15px/24px` everywhere; lowercase unpunctuated chrome; silent unless broken (`(unsynced)` only after minutes stuck).
- **Mac symmetric spine:** `13ch | 70ch | 13ch` with `40px` gaps and `48px` top margin; below `1024pt` it switches to the iPhone single-column layout without moving text or losing editor focus/undo.
- **Shortcuts:** Mac commands use `⌘` only — never alias `⌃` so native Emacs editor bindings (`⌃A/E/K/N/P`) stay intact.

## Invariants

- **Single apply path:** both `/sync` and REST pass through one DO `transactionSync()` handler; mutations carry client `mutation_id` for idempotency.
- **Lossless LWW:** concurrent edits use later-write-wins and snapshot overwritten content into `note_revisions` (`conflict` snapshots are never pruned). Never clobber an open dirty editor buffer on remote sync.
- **On-device Cut extraction:** clients extract articles with `kepano/defuddle` (`cli/` via Node + `linkedom`, `apple/` via an offscreen non-persistent `WKWebView`); keep both pinned to the same `defuddle` version (`cli/package.json` and `LichenShared/Resources/`).
- **One live Cut per canonical URL:** re-clipping overwrites in place (a `link_only` fallback never replaces an extracted Cut); Google Docs extract via `/mobilebasic`.
- **Share Extension isolation:** never open the GRDB DB from the extension (avoids iOS `0xDEAD10cc` crashes) — talk HTTPS + App Group `inbox/` through `LichenShared` only.
- **Note session log:** both apps append `note-sessions.jsonl` beside the database for desoup: ids, times, and typed counts. The iPhone app sends its last 200 lines after the sync it already does when you leave it, and `lichen sessions` prints them.

## Rough edges & roadmap

- **Share Extension on physical iPhone:** needs a paid Apple Developer account for App Group (`group.com.keatonelvins.lichen`) + shared Keychain (`apple/scripts/enable-paid-team.sh`).
- **Known edges:** logged-in pages clip logged-out; interstitials and some page labels can leak into extracted Markdown; multi-tab Google Docs share one doc URL; redirected URLs (`t.co`, `http`→`https`) don't match an earlier `link_only` Cut; moving slugs can cause a CLI write to miss; an open dirty buffer overwrites concurrent CLI edits (preserved in `conflict` history).
- **Roadmap:** iOS widgets & Quick Capture, RSS polling on `tock`, optional e-ink client (`eink/`).
