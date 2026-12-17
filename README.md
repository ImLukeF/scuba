# Scuba

**The free, open-source Skydive alternative for Mac.** Press **Control+Space**, say what you want, and Scuba reads the
screen and works your apps. It runs on the Claude Code or Codex plan you already pay for. No API key, no account.

<p>
  <a href="https://github.com/ImLukeF/scuba/releases/latest"><img src="https://img.shields.io/badge/Download-Scuba%20for%20Mac-black?style=for-the-badge&logo=apple" alt="Download Scuba for Mac"></a>
</p>

![Scuba finding the three cheapest flights, in real time](docs/demo.gif)

It doesn't talk back. It shows what it's doing beside a small indicator at the top of the screen.

- **Ask or tell.** "What does this error mean?" "Start a new note called Gym."
- **Part of the screen.** Click the viewfinder in the pill and drag over the part you mean.
- **Notes on screen.** Ask it to put something on screen and it stays until you ask for it to go, even after a restart.
  Scuba only adds text of its own when you'd want it, like a choice it can't make for you.
- **Quick.** It starts working out your request while you're still talking, and runs it the moment you finish.
- **Colour-coded.** "Colour in each day on this chart." It puts see-through labelled boxes over what's there.
- **Pictures and recordings.** "Put a picture of this chart in a reply to Leah." It takes just the part you mean.
- **The camera.** "Look at this recipe." Hold it up and Scuba reads it. The photo goes to your chosen brain and isn't kept. Hold up a bank card and its number is blurred.
- **Long jobs.** It can work through 3D, design and editing apps a stage at a time, for up to 20 minutes.
- **Terminals are locked.** Scuba can't open or type in one unless you ask for it by name.
- **Stop any time.** Press Escape twice, start typing, or just move the mouse while it's acting.
- **Your choice of brain.** Claude Code, Codex or Antigravity on your own plan, or the Gemini API with your own key.

## Install

Needs macOS 14 or later. Download `Scuba-<version>.zip` from the
[latest release](https://github.com/ImLukeF/scuba/releases/latest), unzip it and drag `Scuba.app` into Applications.

Or build it yourself with Xcode (or the Swift 6 toolchain):

```sh
scripts/build.sh --install
```

This builds `Scuba.app` into `/Applications` and links the `scuba` command into `~/.local/bin`. Allow Accessibility
and Screen Recording when asked, and the microphone and speech recognition to talk to it. It asks for the camera only
the first time you have it look at something. Set `SCUBA_SIGN` to a codesigning identity so macOS keeps those permissions across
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

`--fresh` runs the newest set of jobs. A new set is written after every update and never run before it, so nothing
is shaped around the tests.

`--hard` runs longer work: 3D modelling, animation and rendering, changing code, marking up a chart, and replying to an
email with a picture or a recording.

`--race` runs ten of them, five that can be scripted and five that need the screen, on a clock that stops when the job
is really done. `--race --by <name>` puts each request on the clipboard for another app, or you, to do the same jobs. `--command 'other do {request}' --name other` has another command-line
agent do them.

## Licence

MIT. See [LICENSE](LICENSE).
