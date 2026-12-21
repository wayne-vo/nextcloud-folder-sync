#!/bin/bash
# End-to-end test with the bundled rclone: a folder deleted on the "server" must
# stay deleted although the local copy still holds a .DS_Store.
set -euo pipefail
cd "$(dirname "$0")/.."
RCLONE="${RCLONE:-$(find dist build .build -type f -path '*Contents/Resources/rclone' 2>/dev/null | head -1 || true)}"
[ -x "$RCLONE" ] || { echo "rclone not found"; exit 1; }
T=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$T"' EXIT

cat > "$T/main.swift" <<'SWIFT'
import Foundation
let a = CommandLine.arguments   // log file, root, folder that plays the Trash
let log = try! String(contentsOfFile: a[1], encoding: .utf8)
var n = 0
print(LeftoverFolders.cleanUp(log: log, root: a[2]) { url in
    n += 1
    try FileManager.default.moveItem(at: url, to: URL(fileURLWithPath: a[3] + "/\(n)"))
}, terminator: "")
SWIFT
swiftc -o "$T/cleanup" "$T/main.swift" Sources/NextcloudFolderSync/LeftoverFolders.swift

L="$T/Mein Mac"; S="$T/server"
mkdir -p "$L" "$S/weg/unter ordner" "$S/Büro" "$S/eigene" "$S/bleibt" "$T/trash"
for i in 1 2 3 4 5 6 7 8; do echo x > "$S/voll$i.txt"; done   # below the "too many deletes" limit
echo x > "$S/datei.txt"; echo x > "$S/weg/unter ordner/a.txt"
export RCLONE_CONFIG="$T/rclone.conf"; : > "$RCLONE_CONFIG"
sync() {
  "$RCLONE" bisync "$L" "$S" --workdir "$T/work" --resilient --recover --create-empty-src-dirs \
    --conflict-resolve newer --exclude .DS_Store --exclude '*.lrcat' --color NEVER -v "$@" > "$T/log" 2>&1 \
    || { cat "$T/log"; exit 1; }
}
R=(--track-renames --track-renames-strategy modtime,leaf)
sync --resync
touch "$L/weg/.DS_Store" "$L/weg/unter ordner/.DS_Store" "$L/Büro/.DS_Store" "$L/bleibt/.DS_Store" "$L/eigene/k.lrcat"
rm -r "$S/weg" "$S/Büro" "$S/eigene"
sync "${R[@]}"
[ -d "$L/weg" ] || echo "note: rclone removed the folder itself"
"$T/cleanup" "$T/log" "$L" "$T/trash"
sync "${R[@]}"

fail() { echo "FAIL: $1"; ls -laR "$L" "$S"; exit 1; }
[ ! -e "$L/weg" ] && [ ! -e "$S/weg" ] || fail "nested folder came back"
[ ! -e "$L/Büro" ] && [ ! -e "$S/Büro" ] || fail "folder with umlaut came back"
[ -e "$L/eigene/k.lrcat" ] || fail "user exclusion was touched"
[ -d "$L/bleibt" ] && [ -d "$S/bleibt" ] && [ -e "$S/datei.txt" ] || fail "unrelated item removed"
echo "OK: deleted folders stay deleted"
