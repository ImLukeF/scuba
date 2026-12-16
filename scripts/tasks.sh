#!/bin/bash
# Times Scuba on everyday jobs, end to end, and tidies up after each: `scripts/tasks.sh`.
# Prints each job's time and where it went (looking, waiting for the engine, acting).
set -uo pipefail

running() { pgrep -xq "$1"; }

job() {
  local name="$1" request="$2"
  local started=$(python3 -c 'import time; print(time.time())')
  echo "== $name"
  scuba do "$request" --timings
  python3 -c "import sys, time; print(f'   {time.time() - float(sys.argv[1]):.1f}s in all')" "$started"
}

desktop="$HOME/Desktop/Scuba Bench"
rm -rf "$desktop"
job "New folder" "Make a new folder on the Desktop called Scuba Bench."
[[ -d "$desktop" ]] && echo "   ✓ the folder exists" || echo "   ✗ no folder"
rm -rf "$desktop"

textedit_was_running=false; running TextEdit && textedit_was_running=true
job "Write a note" "Open TextEdit and write a new 100-word note about drinking enough water."
words=$(osascript -e 'tell application "TextEdit" to if (count of documents) > 0 then get text of document 1' 2>/dev/null | wc -w | tr -d ' ')
echo "   ${words:-0} words written"
osascript -e 'tell application "TextEdit" to close (every document whose modified is true) saving no' >/dev/null 2>&1
$textedit_was_running || osascript -e 'tell application "TextEdit" to quit' >/dev/null 2>&1

calculator_was_running=false; running Calculator && calculator_was_running=true
job "Sum" "Use Calculator to work out 1234 times 5678 and tell me the answer."
$calculator_was_running || osascript -e 'tell application "Calculator" to quit' >/dev/null 2>&1

job "Look it up" "Look up the weather in Melbourne in the browser and tell me the temperature."
