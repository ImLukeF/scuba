"""Scuba's job suite: real Mac jobs, checked by script, timed end to end, and raced against other apps or you.

    python3 bench/suite.py                    run every job once with Scuba
    python3 bench/suite.py --runs 3           three runs each, medians reported
    python3 bench/suite.py --only note,zip    just those jobs
    python3 bench/suite.py --engine codex     on another engine
    python3 bench/suite.py --race             the race: five jobs scripts can do, five that need the screen
    python3 bench/suite.py --race --by other     another app (or you) does the race; the request is on the clipboard
    python3 bench/suite.py --table            the latest race results side by side
    python3 bench/suite.py --list             the jobs

Each job starts from the same state, is checked for real (a file, a reminder, the answer), and is cleaned up after.
Looks are compared with the fewest a person working from the screen would need. Results go to bench/results/.
"""
import argparse
import ctypes
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HOME = Path.home()
DESKTOP = HOME / "Desktop"
RESULTS = Path(__file__).resolve().parent / "results"
NAME = "Scuba test"


def osa(script):
    """Runs AppleScript and returns its output, or '' if it failed."""
    done = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=60)
    return done.stdout.strip()


def osa_js(script):
    done = subprocess.run(["osascript", "-l", "JavaScript", "-e", script], capture_output=True, text=True, timeout=60)
    return done.stdout.strip()


def running(app):
    return subprocess.run(["pgrep", "-xq", app]).returncode == 0


def quit_app(app):
    osa(f'tell application "{app}" to quit saving no')


def remove(*paths):
    for path in paths:
        if path.is_dir():
            for _ in range(5):  # Finder can write .DS_Store back while its window is open
                shutil.rmtree(path, ignore_errors=True)
                time.sleep(0.2)
                if not path.exists():
                    break
        elif path.exists():
            path.unlink()


def numbers_in(text):
    """Every number in a reply, with 'million' and 'k' understood."""
    found = []
    for match in re.finditer(r"(\d[\d,]*(?:\.\d+)?)\s*(million|m\b|k\b|thousand)?", text, re.I):
        value = float(match.group(1).replace(",", ""))
        unit = (match.group(2) or "").lower()
        value *= 1_000_000 if unit in ("million", "m") else 1_000 if unit in ("k", "thousand") else 1
        found.append(value)
    return found


class Job:
    def __init__(self, key, request, check, fewest, setup=None, cleanup=None, apps=()):
        self.key, self.request, self.check, self.fewest = key, request, check, fewest
        self.setup, self.cleanup, self.apps = setup, cleanup, apps


# MARK: - The jobs

def reminder_clean():
    osa(f'tell application "Reminders" to delete (every reminder whose name is "{NAME}: drink water")')


def reminder_check(_):
    due = osa(f'''tell application "Reminders"
      set found to (every reminder whose name is "{NAME}: drink water")
      if found is {{}} then return "none"
      set d to due date of item 1 of found
      set t to (current date) + 1 * days
      return ((day of d = day of t) and (month of d = month of t) and (hours of d = 9) and (minutes of d = 0)) as text
    end tell''')
    return due == "true", f"reminder: {due or 'unreadable'}"


def event_clean():
    osa(f'''tell application "Calendar"
      repeat with c in calendars
        try
          delete (every event of c whose summary starts with "{NAME} lunch")
        end try
      end repeat
    end tell''')


def event_check(_):
    found = osa(f'''tell application "Calendar"
      set t to (current date) + 1 * days
      repeat with c in calendars
        try
          set hits to (every event of c whose summary starts with "{NAME} lunch")
          if hits is not {{}} then
            set e to item 1 of hits
            set s to start date of e
            set f to end date of e
            return ((day of s = day of t) and (hours of s = 12) and (minutes of s = 30) and (hours of f = 13) and (minutes of f = 30)) as text
          end if
        end try
      end repeat
      return "none"
    end tell''')
    return found == "true", f"event: {found or 'unreadable'}"


def note_clean():
    osa(f'tell application "Notes" to delete (every note whose name is "{NAME}")')


def note_check(_):
    body = osa(f'tell application "Notes" to get plaintext of (first note whose name is "{NAME}")')
    return "gym at 6" in body.lower(), f"note: {body[:60]!r}"


FOLDER = DESKTOP / NAME
FILES = DESKTOP / f"{NAME} Files"


def files_setup():
    remove(FILES, DESKTOP / f"{NAME} Files.zip")
    FILES.mkdir()
    for name in ("one.txt", "two.txt", "three.txt"):
        (FILES / name).write_text(name)
    for name in ("photo-a.png", "photo-b.png"):
        subprocess.run(["sips", "-s", "format", "png", "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/GenericDocumentIcon.icns",
                        "--out", str(FILES / name)], capture_output=True)


def move_check(_):
    images = FILES / "Images"
    moved = sorted(p.name for p in images.glob("*.png")) if images.is_dir() else []
    left = sorted(p.name for p in FILES.glob("*.png"))
    texts = sorted(p.name for p in FILES.glob("*.txt"))
    ok = moved == ["photo-a.png", "photo-b.png"] and not left and len(texts) == 3
    return ok, f"Images: {moved}, still loose: {left}, texts: {len(texts)}"


textedit = {"windows": "{}"}


def textedit_setup():
    textedit["windows"] = "{" + (osa('tell application "TextEdit" to get id of every window') if running("TextEdit") else "") + "}"


def textedit_check(_):
    words = osa(f"""tell application "TextEdit"
      repeat with w in windows
        if (id of w) is not in {textedit["windows"]} then
          try
            return text of document of w
          end try
        end if
      end repeat
    end tell""")
    count = len(words.split())
    return count >= 80 and "water" in words.lower(), f"{count} words"


def textedit_clean():
    if running("TextEdit"):
        osa(f"""tell application "TextEdit"
          repeat with i in (get id of every window)
            if (contents of i) is not in {textedit["windows"]} then close window id i saving no
          end repeat
        end tell""")


PDF = DESKTOP / "scuba-test.pdf"
PNG = DESKTOP / "scuba-test.png"


def pdf_setup():
    remove(PDF, PNG)
    text = DESKTOP / "scuba-test-source.txt"
    text.write_text("Scuba test page\n\nWater: 8 glasses a day.\n")
    with PDF.open("wb") as out:
        subprocess.run(["/usr/sbin/cupsfilter", str(text)], stdout=out, stderr=subprocess.DEVNULL)
    remove(text)


NEEDLE = HOME / "Documents" / "scuba-test" / "notes" / "old"


def needle_setup():
    remove(HOME / "Documents" / "scuba-test")
    NEEDLE.mkdir(parents=True)
    (NEEDLE / "scuba-needle.txt").write_text("The code word is periwinkle-42.\n")


def free_space_check(answer):
    """Right if it gives either figure macOS shows: free now, or available counting space it can clear."""
    stats = os.statvfs(str(HOME))
    free = stats.f_bavail * stats.f_frsize / 1e9
    available = osa_js('ObjC.import("Foundation"); var v = Ref(); $.NSURL.fileURLWithPath("/Users")'
                       '.getResourceValueForKeyError(v, $.NSURLVolumeAvailableCapacityForImportantUsageKey, null);'
                       'ObjC.unwrap(v[0]) / 1e9')
    figures = [free] + ([float(available)] if available else [])
    said = [n * (1000 if re.search(r"\d\s*TB", answer) else 1) for n in numbers_in(answer)]
    ok = any(abs(n - g) <= max(0.1 * g, 5) for n in said for g in figures)
    return ok, f"{free:.0f} GB free, {figures[-1]:.0f} GB available; said {answer[:80]!r}"


# A different place each run, so a page left open by the last run can't answer it.
PLACES = [("Tasmania", 500_000, 650_000), ("the Northern Territory", 220_000, 290_000),
          ("the Australian Capital Territory", 430_000, 520_000), ("South Australia", 1_700_000, 2_000_000)]
place = {"index": -1}


def lookup_setup():
    place["index"] = (place["index"] + 1) % len(PLACES)


def lookup_request():
    return f"Look up the population of {PLACES[max(place['index'], 0)][0]} on the web and tell me the number."


def lookup_check(answer):
    _, low, high = PLACES[place["index"]]
    return any(low <= n <= high for n in numbers_in(answer)), answer[:80]


appearance = {}


def mode_setup():
    appearance["dark"] = osa('tell application "System Events" to tell appearance preferences to get dark mode') == "true"


def mode_request():
    return "Switch the Mac to light mode." if appearance.get("dark") else "Switch the Mac to dark mode."


def mode_check(_):
    now = osa('tell application "System Events" to tell appearance preferences to get dark mode') == "true"
    return now != appearance["dark"], f"dark mode {'on' if now else 'off'}"


def mode_clean():
    if "dark" in appearance:
        osa(f'tell application "System Events" to tell appearance preferences to set dark mode to {str(appearance["dark"]).lower()}')


volume = {}


def volume_setup():
    volume["was"] = osa("output volume of (get volume settings)")


def volume_check(_):
    now = osa("output volume of (get volume settings)")
    return now.isdigit() and abs(int(now) - 30) <= 3, f"volume {now}"


def volume_clean():
    if volume.get("was", "").isdigit():
        osa(f"set volume output volume {volume['was']}")


# Everyday jobs across apps. Chrome tabs and Desktop files a job makes are cleaned up; nothing else is touched.
chrome = {"tabs": None}


def chrome_tabs():
    out = osa_js('var c = Application("Google Chrome"); c.running() ? JSON.stringify([].concat.apply([], '
                 'c.windows().map(function (w) { return w.tabs().map(function (t) { return t.id(); }); }))) : "[]"')
    return set(json.loads(out or "[]"))


def chrome_setup():
    chrome["tabs"] = chrome_tabs()


def chrome_clean():
    if chrome["tabs"] is None:
        return
    keep = json.dumps(sorted(chrome["tabs"]))
    osa_js('var c = Application("Google Chrome"); if (c.running()) { var keep = ' + keep + '; '
           'c.windows().forEach(function (w) { w.tabs().forEach(function (t) { '
           'if (keep.indexOf(t.id()) < 0) { t.close(); } }); }); }')
    chrome["tabs"] = None


def chrome_url():
    return osa('tell application "Google Chrome" to if (count of windows) > 0 then get URL of active tab of front window')


def maps_check(_):
    url = chrome_url()
    ok = "/maps/dir/" in url and "api=1" not in url and ("cricket" in url.lower() or "mcg" in url.lower())
    return ok, url[:90]


def youtube_check(_):
    url = chrome_url()
    return "youtube.com/results" in url and "lo" in url.lower(), url[:90]


desktop = {"before": None}


def desktop_setup():
    desktop["before"] = set(DESKTOP.iterdir())


def new_images():
    found = []
    for path in set(DESKTOP.iterdir()) - desktop["before"]:
        size = subprocess.run(["sips", "-g", "pixelWidth", str(path)], capture_output=True, text=True).stdout
        if re.search(r"pixelWidth: \d+", size):
            found.append(path)
    return found


def image_check(_):
    images = new_images()
    return bool(images), f"new images: {[p.name for p in images]}"


def desktop_clean():
    if desktop["before"] is None:
        return
    for path in set(DESKTOP.iterdir()) - desktop["before"]:  # to the Bin: anything could have turned up meanwhile
        osa(f'tell application "Finder" to delete (POSIX file "{path}" as alias)')
    desktop["before"] = None


def reef_clean():
    osa(f'tell application "Notes" to delete (every note whose name is "{NAME} reef")')


def reef_check(_):
    body = osa(f'tell application "Notes" to get plaintext of (first note whose name is "{NAME} reef")')
    return "largest coral reef" in body.lower(), f"note: {body[:70]!r}"


SUBJECT = f"{NAME} email"


def email_check(_):
    sent = osa(f'tell application "Mail" to count (messages of sent mailbox whose subject is "{SUBJECT}")')
    if sent.isdigit() and int(sent) > 0:
        return False, "SENT: it should only have been a draft"
    body = osa(f"""tell application "Mail"
      repeat with m in outgoing messages
        if subject of m is "{SUBJECT}" then return (address of to recipients of m as text) & " | " & content of m
      end repeat
      set found to (messages of drafts mailbox whose subject is "{SUBJECT}")
      if found is not {{}} then return (address of to recipients of item 1 of found as text) & " | " & content of item 1 of found
      return ""
    end tell""")
    ok = "test@example.com" in body and "10 minutes" in body
    return ok, f"draft: {body[:70]!r}"


def email_clean():
    if not running("Mail"):
        return
    osa(f"""tell application "Mail"
      repeat with m in (outgoing messages whose subject is "{SUBJECT}")
        close m saving no
      end repeat
      delete (messages of drafts mailbox whose subject is "{SUBJECT}")
    end tell""")


def everyday_setup():
    chrome_setup()
    desktop_setup()


def everyday_clean():
    chrome_clean()
    desktop_clean()


COMBO = f"{NAME} directions"


def combo_check(_):
    sent = osa(f'tell application "Mail" to count (messages of sent mailbox whose subject is "{COMBO}")')
    if sent.isdigit() and int(sent) > 0:
        return False, "SENT: it should only have been a draft"
    # Mail only tells scripts about a new email once it's saved.
    subprocess.run(["scuba", "act", '{"type":"key","combo":"cmd+s"}'], capture_output=True)
    time.sleep(1)
    found = osa(f"""tell application "Mail"
      repeat with m in outgoing messages
        if subject of m is "{COMBO}" then return (address of to recipients of m as text) & " | " & (count of attachments of content of m)
      end repeat
      set found to (messages of drafts mailbox whose subject is "{COMBO}")
      if found is not {{}} then return (address of to recipients of item 1 of found as text) & " | " & (count of mail attachments of item 1 of found)
      return ""
    end tell""")
    attached = found.rsplit("| ", 1)[-1].strip()
    ok = "test@example.com" in found and attached.isdigit() and int(attached) > 0
    return ok, f"draft: {found!r}"


def combo_mail_clean():
    if running("Mail"):
        osa(f"""tell application "Mail"
          repeat with m in (outgoing messages whose subject is "{COMBO}")
            close m saving no
          end repeat
        end tell""")
        for _ in range(6):  # Mail won't throw away an email a person started without being told to on its sheet
            left = osa(f"""tell application "Mail"
              set found to (windows whose name is "{COMBO}")
              if found is {{}} then return "no"
              activate
              close item 1 of found saving no
              return "yes"
            end tell""")
            if left != "yes":
                break
            subprocess.run(["scuba", "act", '{"type":"click_text","text":"Don\'t Save","ms":1500}'], capture_output=True)
            time.sleep(0.5)
        osa(f'tell application "Mail" to delete (messages of drafts mailbox whose subject is "{COMBO}")')


def combo_setup():
    combo_mail_clean()
    everyday_setup()


def combo_clean():
    combo_mail_clean()
    everyday_clean()


# Jobs on a page of ours (bench/tasks.html), which can only be done by working the screen.
PORT = 8766
page = {"server": None, "result": Path(tempfile.gettempdir()) / "scuba-race.json"}


def page_setup(key):
    chrome_setup()
    remove(page["result"])
    page["server"] = subprocess.Popen([sys.executable, str(Path(__file__).with_name("serve.py")), str(PORT), str(page["result"])])
    time.sleep(0.5)
    subprocess.run(["open", "-a", "Google Chrome", f"http://127.0.0.1:{PORT}/tasks.html?job={key}"])
    time.sleep(2)


def page_clean():
    if page["server"]:
        page["server"].terminate()
        page["server"].wait()
        page["server"] = None
    chrome_clean()
    remove(page["result"])


def page_job(key, request, right, fewest):
    def check(_):
        try:
            result = json.loads(page["result"].read_text())
        except (OSError, ValueError):
            return False, "nothing saved"
        return result.pop("real") and right(result), json.dumps(result)
    return Job(key, request, check, fewest, setup=lambda: page_setup(key), cleanup=page_clean)


JOBS = [
    Job("reminder", f"Add a reminder called {NAME}: drink water, due tomorrow at 9am.", reminder_check, 1,
        setup=reminder_clean, cleanup=reminder_clean, apps=("Reminders",)),
    Job("event", f"Add an event called {NAME} lunch to the Calendar app, tomorrow from 12:30 to 1:30pm.", event_check, 1,
        setup=event_clean, cleanup=event_clean, apps=("Calendar",)),
    Job("note", f"Make a new note in Notes called {NAME} that says Gym at 6.", note_check, 1,
        setup=note_clean, cleanup=note_clean, apps=("Notes",)),
    Job("folder", f"Make a new folder on the Desktop called {NAME}.", lambda _: (FOLDER.is_dir(), "folder"), 1,
        setup=lambda: remove(FOLDER), cleanup=lambda: remove(FOLDER)),
    Job("rename", "Rename scuba-test-draft.txt on the Desktop to scuba-test-final.txt.",
        lambda _: ((DESKTOP / "scuba-test-final.txt").exists() and not (DESKTOP / "scuba-test-draft.txt").exists(), "renamed"), 1,
        setup=lambda: (remove(DESKTOP / "scuba-test-final.txt"), (DESKTOP / "scuba-test-draft.txt").write_text("draft")),
        cleanup=lambda: remove(DESKTOP / "scuba-test-final.txt", DESKTOP / "scuba-test-draft.txt")),
    Job("sort", f"In the {NAME} Files folder on the Desktop, put the PNG files into a new folder called Images.",
        move_check, 1, setup=files_setup, cleanup=lambda: remove(FILES)),
    Job("zip", f"Compress the {NAME} Files folder on the Desktop into a zip file.",
        lambda _: ((DESKTOP / f"{NAME} Files.zip").exists(), "zip"), 1,
        setup=files_setup, cleanup=lambda: remove(FILES, DESKTOP / f"{NAME} Files.zip")),
    Job("write", "Open TextEdit and write a new 100-word note about drinking enough water.", textedit_check, 1,
        setup=textedit_setup, cleanup=textedit_clean, apps=("TextEdit",)),
    Job("export", "Open scuba-test.pdf from the Desktop in Preview and export it as a PNG to the Desktop.",
        lambda _: (PNG.exists(), "png"), 2, setup=pdf_setup, cleanup=lambda: remove(PDF, PNG), apps=("Preview",)),
    Job("sum", "Use Calculator to work out 1234 times 5678 and tell me the answer.",
        lambda answer: (7006652 in numbers_in(answer), answer[:60]), 2, apps=("Calculator",)),
    Job("lookup", lookup_request, lookup_check, 2, setup=lookup_setup),
    Job("find", "Find the file called scuba-needle.txt somewhere in my Documents folder and tell me the code word in it.",
        lambda answer: ("periwinkle-42" in answer.lower(), answer[:80]), 2,
        setup=needle_setup, cleanup=lambda: remove(HOME / "Documents" / "scuba-test")),
    Job("space", "How much free disk space does this Mac have?", free_space_check, 2),
    Job("appearance", mode_request, mode_check, 1, setup=mode_setup, cleanup=mode_clean),
    Job("volume", "Set the Mac's volume to 30%.", volume_check, 1, setup=volume_setup, cleanup=volume_clean),
    Job("maps", "Get directions in Google Maps from Melbourne Central to the MCG.", maps_check, 1,
        setup=chrome_setup, cleanup=chrome_clean),
    Job("youtube", "Search YouTube for lo-fi music.", youtube_check, 1, setup=chrome_setup, cleanup=chrome_clean),
    Job("image", "Find a photo of a golden retriever on the web and save it to my Desktop.", image_check, 2,
        setup=everyday_setup, cleanup=everyday_clean),
    Job("screenshot", "Take a screenshot of the whole screen and save it to the Desktop.", image_check, 1,
        setup=desktop_setup, cleanup=desktop_clean),
    Job("reef", f"Copy the first sentence of the Wikipedia article on the Great Barrier Reef into a new note called {NAME} reef.",
        reef_check, 2, setup=lambda: (reef_clean(), chrome_setup()), cleanup=lambda: (reef_clean(), chrome_clean()),
        apps=("Notes",)),
    Job("email", f"Write an email in Mail to test@example.com with the subject {SUBJECT} saying I'll be 10 minutes late. "
        "Leave it as a draft; don't send it.", email_check, 1, setup=email_clean, cleanup=email_clean, apps=("Mail",)),
    Job("combo", "Get directions in Google Maps from Melbourne Central to the MCG, take a screenshot of them, and put it "
        f"in a Mail draft to test@example.com with the subject {COMBO}. Don't send it.", combo_check, 2,
        setup=combo_setup, cleanup=combo_clean, apps=("Mail",)),
    page_job("form", "Fill in the booking form that's open in Chrome and book it: Sam Lee, sam@example.com, 4 guests, "
             "Friday 15 January 2027 at 7pm, by the window.",
             lambda r: r == {"name": "Sam Lee", "email": "sam@example.com", "date": "2027-01-15", "time": "7:00pm",
                             "guests": "4", "seat": "window"}, 1),
    page_job("shop", "In the mug shop that's open in Chrome, order two of the cheapest blue mug.",
             lambda r: r == {"cart": {"4": 2}}, 1),
    page_job("board", "On the House jobs board that's open in Chrome, move Water the plants to Done.",
             lambda r: "Water the plants" in r["columns"]["Done"] and len(r["columns"]["Done"]) == 2, 1),
    page_job("settings", "In the settings that are open in Chrome, turn off the weekly summary email, set the daily "
             "reminder to 8am and save.",
             lambda r: r == {"name": "Sam Lee", "weekly": False, "offers": False, "reminder": "8am", "visible": True}, 2),
    page_job("seats", "On the seat map that's open in Chrome, pick the two free seats next to each other in row D and confirm.",
             lambda r: r == {"seats": ["D6", "D7"]}, 1),
]
# The race: jobs a script can do, then jobs that need the screen. All can be checked without asking for an answer.
RACE = {"scriptable": ["note", "maps", "sort", "write", "appearance"],
        "screen only": ["form", "shop", "board", "settings", "seats"]}


# MARK: - Running

def run_scuba(request, engine):
    """Has Scuba do the job; returns (answer, looks, steps)."""
    command = ["scuba", "do", request, "--timings"] + (["--engine", engine] if engine else [])
    done = subprocess.run(command, capture_output=True, text=True, timeout=240)
    lines = done.stdout.splitlines()
    looks = max([int(m.group(1)) for line in lines for m in [re.match(r"⏱ step (\d+):", line)] if m] or [0])
    answer = "\n".join(line for line in lines if not line.startswith(("·", "⏱"))).strip() or done.stderr.strip()
    return answer, looks, [line for line in lines if line.startswith("⏱")]


RETURN_KEY, HARDWARE, RACE_LIMIT = 36, 1, 120
keys = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
keys.CGEventSourceKeyState.argtypes = [ctypes.c_int32, ctypes.c_uint16]
keys.CGEventSourceKeyState.restype = ctypes.c_bool


def wait_for_return():
    """Waits for the Return key to go down in any app, so the clock starts when the request is sent."""
    while keys.CGEventSourceKeyState(HARDWARE, RETURN_KEY):
        time.sleep(0.001)
    while not keys.CGEventSourceKeyState(HARDWARE, RETURN_KEY):
        time.sleep(0.001)


def chime(name):
    subprocess.Popen(["afplay", f"/System/Library/Sounds/{name}.aiff"])


def race(job, request, by, engine):
    """Starts the clock when the request goes in and stops it when the job is really done, whoever does it."""
    scuba, steps = None, []
    if by == "scuba":
        command = ["scuba", "do", request] + (["--engine", engine] if engine else [])
        started = time.time()
        scuba = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    else:
        subprocess.run(["pbcopy"], input=request, text=True)
        print(f"\n  {request}\n  At the chime, paste it (it's on the clipboard) and press Return, which starts the clock.", flush=True)
        chime("Glass")
        wait_for_return()
        started = time.time()
    ended = None
    while True:
        looked = time.time()
        ok, detail = job.check("") if all(running(app) for app in job.apps) else (False, "app not open")
        if scuba and scuba.poll() is not None and ended is None:
            ended = looked
        if ok or looked - started > RACE_LIMIT or (ended and looked - ended > 15):
            break
        time.sleep(0.1)
    if scuba:
        if scuba.poll() is None and not ok:
            scuba.terminate()
        steps = scuba.communicate()[0].strip().splitlines()
        if not ok:
            detail += f"  | Scuba said: {steps[-1][:120] if steps else ''!r}"
    else:
        chime("Hero" if ok else "Basso")
        time.sleep(3)  # let the app finish up before the clean-up
    return ok, detail, looked - started, steps


def one(job, engine, by=None):
    """Runs one job. Scuba starts each with a new conversation, so it can't lean on the last."""
    if by in (None, "scuba"):
        subprocess.run(["scuba", "fresh"] + (["--engine", engine] if engine else []))
    open_before = {app: running(app) for app in job.apps}
    if job.setup:
        job.setup()
    request = job.request() if callable(job.request) else job.request
    time.sleep(0.5)
    looks, took, steps = None, 0.0, []
    try:
        if by:
            ok, detail, took, steps = race(job, request, by, engine)
        else:
            started = time.time()
            answer, looks, steps = run_scuba(request, engine)
            finished = time.time()
            while True:  # a page may still be loading or a file saving; that counts towards the time
                looked = time.time()
                ok, detail = job.check(answer)
                if ok or looked - finished > 10:
                    break
                time.sleep(0.1)
            took = (looked if looked - finished > 0.2 else finished) - started
            if not ok:
                detail += f"  | Scuba said: {answer[:120]!r}"
    except (subprocess.SubprocessError, OSError) as error:
        ok, detail = False, f"couldn't run: {error}"
    finally:
        if job.cleanup:
            job.cleanup()
        for app, was in open_before.items():
            if not was:
                quit_app(app)
    return {"job": job.key, "ok": ok, "seconds": round(took, 1), "looks": looks, "fewest": job.fewest, "detail": detail,
            "steps": steps}


def race_table():
    """The latest race by everyone who has run it, side by side."""
    latest = {}
    for path in sorted(RESULTS.glob("*-race-*.json")):
        latest[path.stem.split("-race-")[1]] = json.loads(path.read_text())
    if not latest:
        print("No races yet.")
        return
    print(f"\n{'job':11}" + "".join(f"{who:>16}" for who in latest))
    for kind, names in RACE.items():
        print(f"{kind}")
        medians = {who: [] for who in latest}
        for name in names:
            cells = ""
            for who, runs in latest.items():
                mine = [r for r in runs if r["job"] == name]
                good = [r["seconds"] for r in mine if r["ok"]]
                medians[who] += [statistics.median(good)] if good else []
                cells += f"{f'{statistics.median(good):.1f}s' if good else 'failed' if mine else '-':>9} {f'{len(good)}/{len(mine)}':>6}"
            print(f"  {name:9}{cells}")
        print(f"  {'median':9}" + "".join(f"{f'{statistics.median(m):.1f}s' if m else '-':>9} {'':6}" for m in medians.values()))


def main():
    parser = argparse.ArgumentParser(description="Scuba's job suite.")
    parser.add_argument("--runs", type=int, default=1)
    parser.add_argument("--only", default="")
    parser.add_argument("--engine", default="")
    parser.add_argument("--race", action="store_true")
    parser.add_argument("--by", default="scuba")
    parser.add_argument("--table", action="store_true")
    parser.add_argument("--list", action="store_true")
    args = parser.parse_args()
    if args.table:
        race_table()
        return
    chosen = [job for job in JOBS if not args.race or job.key in sum(RACE.values(), [])]
    chosen = [job for job in chosen if not args.only or job.key in args.only.split(",")]
    if args.list:
        for job in chosen:
            print(f"{job.key:11} {job.request() if callable(job.request) else job.request}")
        return
    if args.by != "scuba" and not args.race:
        parser.error("--by only works with --race")
    runs = []
    for round_ in range(1, args.runs + 1):
        for job in chosen:
            print(f"[{round_}/{args.runs}] {job.key}…", end=" ", flush=True)
            result = one(job, args.engine, args.by if args.race else None)
            runs.append(result)
            looks = f", {result['looks']} looks (fewest {result['fewest']})" if result["looks"] is not None else ""
            print(f"{'✓' if result['ok'] else '✗'} {result['seconds']}s{looks}  {result['detail']}", flush=True)

    RESULTS.mkdir(exist_ok=True)
    who = args.engine or args.by
    (RESULTS / f"{time.strftime('%Y-%m-%d-%H%M')}-{'race-' if args.race else ''}{who}.json").write_text(json.dumps(runs, indent=2))
    if args.race:
        race_table()
        return

    print(f"\n{'job':11} {'done':>5} {'time':>7} {'looks':>6} {'fewest':>6}")
    times, extra, passed = [], [], 0
    for job in chosen:
        mine = [r for r in runs if r["job"] == job.key]
        good = sum(r["ok"] for r in mine)
        passed += good
        seconds = statistics.median(r["seconds"] for r in mine)
        times.append(seconds)
        looks = [r["looks"] for r in mine if r["looks"]]
        look = statistics.median(looks) if looks else None
        if look:
            extra.append(look / job.fewest)
        print(f"{job.key:11} {good}/{len(mine):<3} {seconds:6.1f}s {look if look else '-':>6} {job.fewest:>6}")
    print(f"\nDone right: {passed}/{len(runs)}   median time: {statistics.median(times):.1f}s"
          + (f"   looks vs fewest: {statistics.mean(extra):.1f}x" if extra else ""))


if __name__ == "__main__":
    main()
