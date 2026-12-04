#!/usr/bin/env bash
# A live lesson: `vcl serve` and the tutor together; Ctrl-C (or closing the tutor) stops both.
#
#   tools/live.sh [--host 0.0.0.0] [--port 8080] [tutor options: --effort low, --via api, --resume last, …]
#
# Run it inside `nix develop` (or it re-runs itself there) so figures and `data` blocks
# have Python. Then open http://127.0.0.1:8080 (the Tutor button has sessions and notes).
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
if [[ -z "${IN_NIX_SHELL:-}" ]] && command -v nix >/dev/null; then
  exec nix develop "$root" -c "$0" "$@"
fi

host=127.0.0.1 port=8080 tutor_args=()
while (($#)); do
  case $1 in
    --host) host=$2; shift 2 ;;
    --port) port=$2; shift 2 ;;
    *) tutor_args+=("$1"); shift ;;
  esac
done

[[ -x zig-out/bin/vcl ]] || zig build
[[ -d tools/tutor/node_modules ]] || (cd tools/tutor && npm install --silent)

zig-out/bin/vcl serve --host "$host" --port "$port" &
server=$!
trap 'kill $server 2>/dev/null; wait $server 2>/dev/null || true' EXIT
for _ in $(seq 50); do curl -sf -o /dev/null "http://127.0.0.1:$port/scene" && break; sleep 0.1; done

echo "Open http://127.0.0.1:$port$( [[ $host == 0.0.0.0 ]] && echo " (or this machine's address from the headset)")"
node tools/tutor/tutor.mjs --server "http://127.0.0.1:$port" "${tutor_args[@]}"
