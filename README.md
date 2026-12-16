# Scuba

A quiet helper for your Mac. Press **Control+Space**, say what you want, and Scuba reads the screen and works your apps.
It doesn't talk back. It shows what it's doing beside a small indicator at the top of the screen.

- **Ask or tell.** "What does this error mean?" "Start a new note called Gym."
- **Part of the screen.** Click the viewfinder in the pill and drag over the part you mean.
- **Notes on screen.** Ask it to put something on screen and it stays until you ask for it to go, even after a restart.
  Scuba only adds text of its own when you'd want it, like a choice it can't make for you.
- **Quick.** It starts working out your request while you're still talking, and runs it the moment you finish.
- **Stop any time.** Press Escape twice, or just move the mouse while it's acting.
- **Your choice of brain.** Claude Code, Codex or Antigravity on your own plan, or the Gemini API with your own key.

## Install

Needs macOS 14 or later. Download `Scuba-<version>.zip` from the
[latest release](https://github.com/ImLukeF/scuba/releases/latest), unzip it and drag `Scuba.app` into Applications.

Or build it yourself with Xcode (or the Swift 6 toolchain):

```sh
scripts/build.sh --install
```

This builds `Scuba.app` into `/Applications` and links the `scuba` command into `~/.local/bin`. Allow Accessibility
and Screen Recording when asked, and the microphone and speech recognition to talk to it. Set `SCUBA_SIGN` to a codesigning identity so macOS keeps those permissions across
rebuilds.

## Engines

| Engine | Needs | Default model |
|---|---|---|
| `claude` (default) | [Claude Code](https://claude.com/claude-code), signed in | `sonnet` (low effort) |
| `codex` | Codex CLI, signed in | `gpt-6.1-terra` |
| `agy` | Antigravity's `agy`, signed in | `gemini-4-hydrogen` |
| `gemini` | A Gemini API key (`scuba key gemini`, or `GEMINI_API_KEY`) | `gemini-4-hydrogen` |

Choose from the menu bar icon, or `scuba engine codex` and `scuba model codex <model>`.

## The command

Other agents can use Scuba as their eyes and hands on the Mac:

```sh
scuba do "open Notes and start a note called Water"   # prints each step, then the result
scuba screen                                          # controls (e1, e2 …), visible text, a screenshot path
scuba act '{"type":"click_ref","ref":"e12"}'          # act on the refs from the last `scuba screen`
```

`scuba help` lists everything. The command talks to the running app, so it uses the app's permissions.

## Bench

Two tests of how fast Scuba sees and acts: `scripts/bench.sh reaction` (click a dot the moment it turns green) and
`scripts/bench.sh perception` (remember numbers flashed faster each round). Each opens the test in your browser, has
Scuba take it, and prints the score.
`python3 bench/suite.py` runs real Mac jobs (a reminder, Finder work, a PDF export, a web form and more), checks each
one really happened, times it, counts Scuba's looks against the fewest needed, and tidies up. `--runs 3` takes medians.

`--race` runs ten of them, five that can be scripted and five that need the screen, on a clock that stops when the job
is really done. `--race --by <name>` puts each request on the clipboard for another app, or you, to do the same jobs.

## Licence

MIT. See [LICENSE](LICENSE).
