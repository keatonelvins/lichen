# lichen

my notes, journal and reading (cuts). flat, distractionless, offline-first, just for me

- `worker/`: cloudflare worker + one sqlite durable object, live at lichen.keatonelvins.com. free plan, 10 ms cpu. deploy with `cf deploy --secrets-file ~/.config/lichen/worker-secrets.env`
- `cli/`: the `lichen` command. `vp pack` after a change
- `apple/`: mac and iphone app + share extension. install with `ship milo chroma`
- the font comes from `~/ws/kozo/fonts/Kozo-Regular.ttf`
- debug builds have their own id, keychain and database, separate from the real app

design:
- notes and journal are plain text. cuts are markdown in a reader
- three colors: light `#ffffff` `#000000` `#595959`, dark `#000000` `#fbfbfa` `#82827d`
- kozo regular, 15pt everywhere. 21pt lines, 27pt after a line break. lowercase, no punctuation
- mac: `13ch | 70ch | 13ch`, 40px gaps, 48px top. one column below 1024pt
- mac shortcuts use `⌘`. `⌃` stays free for emacs bindings

careful with:
- when two devices edit a note, the later edit wins. history keeps the other for 30 days
- ios kills the share extension if it opens the database
- `defuddle` has to be the same version in `cli/package.json` and `LichenShared/Resources/`
- one cut per url. clipping it again replaces it
- desoup reads `note-sessions.jsonl`

known issues:
- the share extension needs a paid apple account to work on a real iphone
- pages behind a login clip as logged out
- interstitials and some page labels leak into clipped markdown
- a google doc with several tabs is one url, so it's one cut
- redirected urls (`t.co`, `http` to `https`) don't match an earlier `link_only` cut
- a cli write can miss while a slug is moving
- saving an open note overwrites a cli edit made at the same time. the cli edit is kept in history

roadmap: ios widgets and quick capture, rss polling on tock, e-ink client
