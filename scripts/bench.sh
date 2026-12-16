#!/bin/bash
# Times Scuba on the bench page: `scripts/bench.sh reaction` or `scripts/bench.sh perception`.
# Opens the test in your browser, asks Scuba to take it, and prints the page's score and Scuba's own report.
set -euo pipefail
cd "$(dirname "$0")/.."

test="${1:-reaction}"
case "$test" in
  reaction) request="On the Scuba bench page in the browser, press Start, then click each dot the moment it turns green until the page says Done." ;;
  perception) request="On the Scuba bench page in the browser, press Start, watch the numbers as they flash, and after each round type every number you saw into the box and submit, until the page says Done." ;;
  *) echo "scripts/bench.sh reaction|perception" >&2; exit 1 ;;
esac

port=8765
result="$(mktemp -t scuba-bench)"
rm -f "$result"
python3 bench/serve.py "$port" "$result" &
server=$!
trap 'kill $server 2>/dev/null; wait $server 2>/dev/null; rm -f "$result"' EXIT
sleep 0.5

open "http://127.0.0.1:$port/?test=$test"
sleep 2
started=$(date +%s)
scuba do "$request" --timings || true
echo "Scuba took $(( $(date +%s) - started ))s in all."

for _ in $(seq 1 20); do [[ -s "$result" ]] && break; sleep 0.5; done
if [[ -s "$result" ]]; then
  python3 -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1])), indent=2))' "$result"
else
  echo "The page didn't finish, so there's no score."
fi
