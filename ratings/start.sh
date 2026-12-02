#!/bin/busybox sh
set -eu

MODE=${MODE-production}
case "$MODE" in
  production | testing | backup) ;;
  *)
    echo "Invalid MODE: expected production, testing or backup" >&2
    exit 1
    ;;
esac
export MODE

data=${DATA_LOCATION:-/data}
if [ "$MODE" = backup ]; then
  test -d "$data" || {
    echo "Ratings data directory missing in backup mode" >&2
    exit 1
  }
else
  /bin/busybox mkdir -p "$data"
fi
test ! -e "$data/db.sqlite" || {
  echo "Ratings SQLite storage requires the version 1-to-2 migrator" >&2
  exit 1
}

root=$(CDPATH='' cd -- "$(/bin/busybox dirname -- "$0")" && pwd)
data=$(CDPATH='' cd -- "$data" && pwd)
work=$(/bin/busybox mktemp -d)
/bin/busybox ln -s "$root" "$work/app"
/bin/busybox ln -s "$data" "$work/data"
/bin/busybox ln -s "${IO_BINARY:-/opt/io.wasm}" "$work/io.wasm"
/bin/busybox cp "$root/spin.toml" "$work/spin.toml"
cd "$work"
exec /usr/local/bin/spin up --from "$work/spin.toml" --state-dir "$work/state" \
  --direct-mounts --allow-transient-write --follow ratings --listen "${LISTEN:-0.0.0.0:8456}" \
  -e "MODE=$MODE"
