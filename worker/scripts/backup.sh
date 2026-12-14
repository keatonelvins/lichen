#!/bin/sh
# Copies the whole Lichen database (notes, history, trash) off Cloudflare, one file a day.
# Runs nightly on tock from com.keatonelvins.lichen.backup.plist; safe to run by hand.
set -eu

dir="${LICHEN_BACKUP_DIR:-$HOME/Backups/lichen}"
keep=7
out="$dir/lichen-$(date +%F).sqlite"

mkdir -p "$dir"
cf durable-objects export --worker lichen --class LichenStore --name primary -o "$out.part" >/dev/null

# Keep the export only if it opens as a sound database with notes in it (opened immutable, so
# checking it leaves no journal files behind).
[ "$(sqlite3 "file:$out.part?immutable=1" 'PRAGMA quick_check')" = ok ]
[ "$(sqlite3 "file:$out.part?immutable=1" 'SELECT count(*) FROM notes')" -gt 0 ]
mv "$out.part" "$out"

# Drop all but the newest daily files; never the one just written, whatever the clock says.
ls -1 "$dir"/lichen-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].sqlite | sort -r | tail -n "+$((keep + 1))" |
	while read -r old; do [ "$old" = "$out" ] || rm -f "$old"; done
