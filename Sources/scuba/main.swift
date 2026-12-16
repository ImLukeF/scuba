// One binary: opened as Scuba.app it's the menu bar app; run from a terminal (or by Claude Code, Codex or
// Antigravity) it's the `scuba` command, which talks to the running app.
import AppKit

let usage = """
Scuba: a quiet helper that reads your Mac's screen and works its apps. Press Control+Space to ask.

  scuba do "<request>" [--engine gemini|claude|codex|agy] [--app <App>] [--region x,y,w,h] [--timings]
        Do something, or answer a question about the screen. Prints what it's doing, then the result,
        and with --timings how long each step spent looking, waiting for the engine and acting.
  scuba fresh [--engine gemini|claude|codex|agy]
        Forget earlier requests and start a new conversation.
  scuba screen [--app <App>] [--region x,y,w,h] [--image <file.jpg>]
        Print the front window's controls (refs like e12) and visible text, and save a screenshot.
  scuba act '<action JSON or list>'
        Act with refs from the last `scuba screen`, e.g. '{"type":"click_ref","ref":"e12"}'
        or '[{"type":"key","combo":"cmd+n"},{"type":"type","text":"water","submit":true}]'.
        Types: open (target: app, path or web address), key, type, click_ref, click (x,y in the last screenshot's pixels),
        fill (ref, text), pick (ref, option), scroll, drag (points: [{x,y} or {ref}, …]), wait, click_text (text), wait_for (app or text),
        wait_for_change (x,y,w,h, seconds), watch (x,y,w,h, seconds).
  scuba engine [gemini|claude|codex|agy]   Show or choose the engine.
  scuba model <engine> <model>             Choose an engine's model.
  scuba key gemini                         Save a Gemini API key (read from stdin) in the Keychain.

Escape twice stops anything Scuba is doing.
"""

let arguments = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn") && !$0.hasPrefix("-NS") }
if arguments.isEmpty && getppid() == 1 {
  runApp()
} else {
  exit(CLI.run(Array(arguments)))
}
