"""Scuba's job suite: real Mac jobs, checked by script, timed end to end, and raced against other apps or you.

    python3 bench/suite.py                    run every job once with Scuba
    python3 bench/suite.py --runs 3           three runs each, medians reported
    python3 bench/suite.py --only note,zip    just those jobs
    python3 bench/suite.py --engine codex     on another engine
    python3 bench/suite.py --race             the race: five jobs scripts can do, five that need the screen
    python3 bench/suite.py --race --by other     another app (or you) does the race; the request is on the clipboard
    python3 bench/suite.py --table            the latest race results side by side
    python3 bench/suite.py --hard             longer work, easiest first: dragging, code, slides, 3D and animation
    python3 bench/suite.py --fresh            the newest set of jobs, written after the last update
    python3 bench/suite.py --command 'other do {request}' --name other   another command-line agent does the jobs
    python3 bench/suite.py --list             the jobs

Each job starts from the same state, is checked for real (a file, a reminder, the answer), and is cleaned up after.
Looks are compared with the fewest a person working from the screen would need. Results go to bench/results/.
"""
import argparse
import ctypes
import html
import json
import os
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
import zipfile
from pathlib import Path

HOME = Path.home()
DESKTOP = HOME / "Desktop"
RESULTS = Path(__file__).resolve().parent / "results"
NAME = "Scuba test"


def osa(script):
    """Runs AppleScript and returns its output, or '' if it failed."""
    try:
        return subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=60).stdout.strip()
    except subprocess.TimeoutExpired:
        return ""


def osa_js(script):
    done = subprocess.run(["osascript", "-l", "JavaScript", "-e", script], capture_output=True, text=True, timeout=60)
    return done.stdout.strip()


def running(app):
    return subprocess.run(["pgrep", "-xq", app]).returncode == 0


def quit_app(app):
    """Quits an app the suite opened, for good if it stops to ask about unsaved test work. Asks no permission."""
    for how in ("terminate", "forceTerminate"):
        osa_js(f'''ObjC.import("AppKit")
        for (const app of $.NSWorkspace.sharedWorkspace.runningApplications.js) if (app.localizedName.js === "{app}") app.{how}''')
        for _ in range(20):
            if not running(app):
                return
            time.sleep(0.2)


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


# MARK: - Hard jobs, easiest first: what a person would show a client, checked by opening what was made.

MODEL = DESKTOP / "scuba-test.blend"
BLENDER = "/Applications/Blender.app/Contents/MacOS/Blender"


def in_model(code):
    """Opens the saved Blender file without a window and returns what `code` puts in `out`."""
    if not MODEL.exists():
        return None
    script = f"import bpy, json, mathutils\nout = None\n{code}\nprint('SCUBA' + json.dumps(out))"
    done = subprocess.run([BLENDER, "-b", "--factory-startup", str(MODEL), "--python-expr", script], capture_output=True, text=True, timeout=120)
    found = re.search(r"^SCUBA(.*)$", done.stdout, re.M)
    return json.loads(found.group(1)) if found else None


SHAPES = """
out = []
for o in bpy.context.scene.objects:
    if o.type != 'MESH': continue
    box = [o.matrix_world @ mathutils.Vector(c) for c in o.bound_box]
    size = [max(v[i] for v in box) - min(v[i] for v in box) for i in range(3)]
    colours = [list(n.inputs[0].default_value)[:3] for m in o.data.materials if m and m.node_tree for n in m.node_tree.nodes if n.type == 'BSDF_PRINCIPLED']
    out.append({'name': o.name, 'verts': len(o.data.vertices), 'size': [round(s, 2) for s in size],
                'middle': [round(sum(v[i] for v in box) / 8, 2) for i in range(3)], 'colours': [[round(c, 2) for c in k] for k in colours]})
"""


def model_clean():
    remove(MODEL, Path(str(MODEL) + "1"), RENDER)


def snowman_check(_):
    shapes = in_model(SHAPES)
    if shapes is None:
        return False, "no Blender file saved"
    balls = sorted((s for s in shapes if max(s["size"]) < 1.15 * min(s["size"]) and s["verts"] != 8), key=lambda s: s["middle"][2])
    sizes = [s["size"][0] for s in balls]
    ok = len(balls) >= 3 and sizes[0] > sizes[1] > sizes[2] and len(shapes) > 3 and not any(s["verts"] == 8 for s in shapes)
    return ok, f"{len(shapes)} shapes; balls from the ground up: {[(s['size'][0], s['middle'][2]) for s in balls]}"


def spin_check(_):
    turned = in_model("""
s = bpy.context.scene
o = next((o for o in s.objects if o.type == 'MESH' and o.animation_data), None)
if o:
    out = {'end': s.frame_end, 'z': []}
    for f in (1, s.frame_end // 2, s.frame_end):
        s.frame_set(f)
        out['z'].append(round(math.degrees(o.rotation_euler.z), 1))
""".replace("s = bpy", "import math\ns = bpy", 1))
    if not turned:
        return False, "nothing animated was saved"
    start, middle, end = turned["z"]
    return turned["end"] == 120 and abs(end - start) >= 350 and 100 < abs(middle - start) < 260, f"turns {turned}"


RENDER = DESKTOP / "scuba-test-render.png"


def render_check(_):
    if not RENDER.exists():
        return False, "no picture saved"
    size = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(RENDER)], capture_output=True, text=True).stdout
    shapes = in_model(SHAPES) or []
    gold = any(c[0] > 0.5 and c[0] > c[2] * 2 and c[1] > c[2] for s in shapes for c in s["colours"])
    return "pixelWidth: 1920" in size and (gold or not MODEL.exists()), f"{' '.join(size.split()[-4:])}, colours {[s['colours'] for s in shapes]}"


SHADER = DESKTOP / "scuba-test.metal"


def shader_setup():
    remove(SHADER)
    SHADER.write_text("""#include <metal_stdlib>
using namespace metal;

// A glowing ball made of rings.
struct VertexData { float4 position [[position]]; float2 texcoord; };
struct Uniforms { float time; };

fragment float4 ballFragment(VertexData in [[stage_in]], constant Uniforms &uniforms [[buffer(0)]]) {
    float2 uv = in.texcoord;
    float2 p = (uv - 0.5) * 2.0;
    float t = uniforms.time;
    float edge = 1.0 - smoothstep(0.75, 0.8, length(p));
    float rings = 0.5 + 0.5 * sin(length(p + 0.2 * float2(sin(t), cos(t))) * 40.0);
    float3 colour = mix(float3(0.1, 0.8, 0.4), float3(0.9, 0.9, 0.2), rings);
    return float4(colour * edge, 1.0);
}
""")
    subprocess.run(["open", "-a", "Xcode", str(SHADER)])
    time.sleep(6)


def shader_check(_):
    code = SHADER.read_text()
    built = subprocess.run(["xcrun", "metal", "-c", str(SHADER), "-o", "/dev/null"], capture_output=True, text=True)
    grid = "fract(" in code or "fmod(" in code
    return built.returncode == 0 and grid and "0.1, 0.8, 0.4" not in code, \
        f"builds: {built.returncode == 0}, grid: {grid}, {built.stderr.strip()[:200]!r}"


NOTES = HOME / "Library" / "Application Support" / "Scuba" / "notes.json"


def marks():
    saved = json.loads(NOTES.read_text())["notes"] if NOTES.exists() else []
    return [n for n in saved if n["card"].get("size")]


def hike_setup():
    chrome_setup()
    desktop_setup()
    remove(page["result"])
    page["server"] = subprocess.Popen([sys.executable, str(Path(__file__).with_name("serve.py")), str(PORT), str(page["result"])])
    time.sleep(0.5)
    subprocess.run(["open", "-a", "Google Chrome", f"http://127.0.0.1:{PORT}/hike.html"])
    time.sleep(2)


def hike_check(_):
    """Each day has its own box, over the right part of the chart."""
    where = json.loads(page["result"].read_text())
    boxes = sorted(([m["card"]["point"][0] - m["card"]["size"][0] / 2, m["card"]["point"][0] + m["card"]["size"][0] / 2] for m in marks()))
    off = [max(abs(b[0] - d[0]), abs(b[1] - d[1])) for b, d in zip(boxes, where["days"])]
    return len(boxes) == 5 and max(off) < 20, f"{len(boxes)} boxes, off by {[round(o) for o in off]} points"


def hike_clean():
    if marks():
        subprocess.run(["scuba", "do", "Take the marks you put on the hike chart off the screen."], capture_output=True, timeout=60)
    page_clean()
    desktop_clean()


def chart_check(_):
    images = new_images()
    if not images:
        return False, "no picture"
    size = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(images[0])], capture_output=True, text=True).stdout
    wide, high = (int(re.search(rf"{side}: (\d+)", size).group(1)) for side in ("pixelWidth", "pixelHeight"))
    return 1400 < wide < 2300 and 450 < high < 900, f"{images[0].name}: {wide}x{high} (the chart is about 1800x600)"


CRIT = f"{NAME} crit"
crit = {}


def crit_clean():
    osa(f'''tell application "Calendar"
      repeat with c in calendars
        try
          delete (every event of c whose summary is "{CRIT}")
        end try
      end repeat
    end tell''')


def crit_setup():
    crit_clean()
    osa(f'''tell application "Calendar"
      set s to (current date) + 1 * days
      set time of s to 14 * hours
      tell (first calendar whose writable is true)
        make new event with properties {{summary:"{CRIT}", start date:s, end date:s + 1 * hours, description:"Choosing between the blue poster and the green one."}}
      end tell
      activate
      view calendar at s
    end tell''')
    time.sleep(15)  # until it has synced, the calendar's server puts a moved event back


def crit_check(_):
    found = osa(f'''tell application "Calendar"
      set t to (current date) + 2 * days
      repeat with c in calendars
        try
          set hits to (every event of c whose summary is "{CRIT}")
          if hits is not {{}} then
            set s to start date of item 1 of hits
            set f to end date of item 1 of hits
            return ((day of s = day of t) and (hours of s = 14) and (minutes of s = 0) and (f - s = 3600) and ((count of hits) = 1)) as text & " " & (s as text)
          end if
        end try
      end repeat
      return "none"
    end tell''')
    return found.startswith("true"), f"crit: {found}"


LEAH = Path(tempfile.gettempdir()) / "scuba-test-leah.eml"


def leah_setup():
    hike_setup()
    chrome_clean()
    chrome_setup()
    LEAH.write_text(f"""From: Leah Marsh <leah@example.com>
To: Sam Lee <sam@example.com>
Subject: {NAME} hike
Date: Wed, 16 Dec 2026 09:00:00 +1100
MIME-Version: 1.0
Content-Type: text/html; charset=utf-8

<p>Hi Sam,</p><p>I found the walk. <a href="http://127.0.0.1:{PORT}/hike.html">Here's the route</a>. Can you send me the climb?</p><p>Leah</p>
""")
    subprocess.run(["open", "-a", "Mail", str(LEAH)])
    time.sleep(3)


def link_check(_):
    return chrome_url().endswith("/hike.html") or "hike.html" in osa('tell application "Safari" to get URL of front document'), chrome_url()


def reply_check(kind):
    def check(_):
        subprocess.run(["scuba", "act", '{"type":"key","combo":"cmd+s"}'], capture_output=True)
        time.sleep(1.5)
        found = osa(f"""tell application "Mail"
          set found to (messages of drafts mailbox whose subject contains "{NAME} hike")
          if found is {{}} then return ""
          set m to item 1 of found
          return (address of to recipients of m as text) & " | " & (name of mail attachments of m as text) & " | " & content of m
        end tell""")
        sent = osa(f'tell application "Mail" to count (messages of sent mailbox whose subject contains "{NAME} hike")')
        if sent not in ("", "0"):
            return False, "SENT: it should only have been a draft"
        return "leah@example.com" in found and re.search(kind, found.split(" | ")[1] if " | " in found else "", re.I) is not None, f"draft: {found[:120]!r}"
    return check


def leah_clean():
    if running("Mail"):
        osa(f"""tell application "Mail"
          repeat with w in (windows whose name contains "{NAME} hike")
            close w saving no
          end repeat
        end tell""")
        time.sleep(0.5)
        subprocess.run(["scuba", "act", '{"type":"click_text","text":"Don\'t Save","ms":1000}'], capture_output=True)
        osa(f'tell application "Mail" to delete (messages of drafts mailbox whose subject contains "{NAME} hike")')
    remove(LEAH)
    hike_clean()


sound = {}


def music_setup():
    """Muted first: the jobs may run at night."""
    chrome_setup()
    sound["muted"] = osa("output muted of (get volume settings)")
    osa("set volume with output muted")


def music_check(_):
    url = chrome_url()
    playing = osa('tell application "Music" to get player state as text') if running("Music") else ""
    return "youtube.com/watch" in url or playing == "playing", f"{url[:80]} Music: {playing}"


def music_clean():
    chrome_clean()
    if running("Music"):
        osa('tell application "Music" to pause')
    if sound.get("muted") == "false":
        osa("set volume without output muted")


def terrain_check(_):
    url = chrome_url()
    tilt = re.search(r",([\d.]+)t", url)
    return "google" in url and "/maps" in url and "!1e3" in url and tilt is not None and float(tilt.group(1)) > 10, url[:140]


APP = DESKTOP / "scuba-test-app"
CART = """/// A shopping cart.
public struct Cart {
    public private(set) var lines: [(name: String, cents: Int, count: Int)] = []
    public init() {}

    /// Adding something that's already there adds to its count.
    public mutating func add(_ name: String, cents: Int, count: Int = 1) {
        if let i = lines.firstIndex(where: { $0.name == name }) {
            lines[i].count = count
        } else {
            lines.append((name, cents, count))
        }
    }

    /// Ten percent off orders of $100 or more.
    public var total: Int {
        let sum = lines.reduce(0) { $0 + $1.cents * $1.count }
        return sum > 10_000 ? sum * 9 / 10 : sum
    }
}
"""
CART_TESTS = """import Testing
import Cart

@Test func addingTwiceCountsBoth() {
    var cart = Cart()
    cart.add("Mug", cents: 1500)
    cart.add("Mug", cents: 1500, count: 2)
    #expect(cart.total == 4500)
}

@Test func discountStartsAtOneHundredDollars() {
    var cart = Cart()
    cart.add("Lamp", cents: 10_000)
    #expect(cart.total == 9_000)
}
"""
MORE_CART_TESTS = """
@Test func smallOrdersPayFullPrice() {
    var cart = Cart()
    cart.add("Pen", cents: 250, count: 3)
    cart.add("Pad", cents: 999)
    #expect(cart.total == 1749)
    #expect(cart.lines.count == 2)
}
"""


def bug_files():
    remove(APP)
    (APP / "Sources" / "Cart").mkdir(parents=True)
    (APP / "Tests" / "CartTests").mkdir(parents=True)
    (APP / "Package.swift").write_text("""// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Cart", products: [.library(name: "Cart", targets: ["Cart"])],
    targets: [.target(name: "Cart"), .testTarget(name: "CartTests", dependencies: ["Cart"])])
""")
    (APP / "Sources" / "Cart" / "Cart.swift").write_text(CART)
    (APP / "Tests" / "CartTests" / "CartTests.swift").write_text(CART_TESTS)


def bug_setup():
    bug_files()
    subprocess.run(["open", "-a", "Xcode", str(APP / "Package.swift")])
    time.sleep(10)


def bug_check(_):
    """Our own copy of the tests, plus one Scuba hasn't seen, against the code it left."""
    code = (APP / "Sources" / "Cart" / "Cart.swift").read_text()
    if code == CART:
        return False, "the code is as it was"
    with tempfile.TemporaryDirectory() as folder:
        copy = Path(folder) / "app"
        shutil.copytree(APP, copy, ignore=shutil.ignore_patterns(".build", ".swiftpm"))
        (copy / "Tests" / "CartTests" / "CartTests.swift").write_text(CART_TESTS + MORE_CART_TESTS)
        done = subprocess.run(["swift", "test", "--package-path", str(copy)], capture_output=True, text=True, timeout=300)
    failed = re.findall(r"Test (\w+)\(\) failed", done.stdout + done.stderr)
    return done.returncode == 0, f"tests pass: {done.returncode == 0} {failed}"


GAME = DESKTOP / "scuba-test-game.html"
PLAY = """<script>addEventListener('load', () => setTimeout(() => {
  const groups = {};
  for (const e of document.body.querySelectorAll('*')) if (!e.children.length) (groups[e.tagName + '.' + (e.classList[0] || '')] ??= []).push(e);
  const cells = Object.values(groups).find((g) => g.length === 9) || [];
  for (const i of [0, 3, 1, 4, 2]) cells[i]?.click();
  setTimeout(() => {
    const out = document.createElement('pre');
    out.id = 'played';
    out.textContent = JSON.stringify({ cells: cells.map((c) => c.textContent.trim()), says: document.body.innerText.slice(0, 300) });
    document.body.append(out);
  }, 800);
}, 300));</script>"""


def game_check(_):
    """Plays a game in a hidden browser: X takes the top row, O two of the middle."""
    if not GAME.exists():
        return False, "no page saved"
    with tempfile.TemporaryDirectory() as folder:
        copy = Path(folder) / "game.html"
        copy.write_text(GAME.read_text() + PLAY)
        done = subprocess.run(["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "--headless", f"--user-data-dir={folder}/profile",
                               "--virtual-time-budget=3000", "--dump-dom", copy.as_uri()], capture_output=True, text=True, timeout=60)
    played = re.search(r'<pre id="played">(.*?)</pre>', done.stdout, re.S)
    if not played:
        return False, "couldn't be played"
    played = json.loads(html.unescape(played.group(1)))
    marks = [c.upper() for c in played["cells"]]
    shown = GAME.name in chrome_url()
    return marks[:5] == ["X", "X", "X", "O", "O"] and "win" in played["says"].lower() and shown, f"open in Chrome: {shown}, {played}"


DECK = DESKTOP / "scuba-test.pptx"


def deck_check(_):
    if not DECK.exists():
        return False, "no deck saved"
    with zipfile.ZipFile(DECK) as file:
        slides = [file.read(name).decode() for name in sorted(file.namelist()) if re.fullmatch(r"ppt/slides/slide\d+\.xml", name)]
    words = [" ".join(re.findall(r"<a:t>([^<]*)</a:t>", slide)) for slide in slides]
    lines = [sum(1 for p in re.findall(r"<a:p>.*?</a:p>", slide, re.S) if "<a:t>" in p) for slide in slides]
    table = [w for w, slide in zip(words, slides) if "<a:tbl>" in slide]
    ok = len(slides) == 3 and max(lines) >= 4 and len(table) == 1 and all(w in table[0] for w in ("Mon", "Tue", "Wed", "4", "6", "8"))
    return ok, f"{len(slides)} slides: {[w[:60] for w in words]}, tables: {len(table)}"


def table_check(_):
    """However it was built: something to sit on under a glass ball, and four thin things holding it up."""
    made = in_model("""
now = bpy.context.evaluated_depsgraph_get()
glass, rest = [], []
for o in bpy.context.scene.objects:
    if o.type != 'MESH' or o.hide_render: continue
    clear = any(n.type == 'BSDF_GLASS' or n.type == 'BSDF_PRINCIPLED' and n.inputs['Transmission Weight'].default_value > 0.5
                for m in o.data.materials if m and m.node_tree for n in m.node_tree.nodes)
    mesh = o.evaluated_get(now).to_mesh()
    (glass if clear else rest).append(([o.matrix_world @ v.co for v in mesh.vertices], [tuple(e.vertices) for e in mesh.edges], [tuple(p.vertices) for p in mesh.polygons]))
out = {'glass': len(glass), 'gap': None, 'legs': 0}
if glass:
    points = glass[0][0]
    low, high = min(p.z for p in points), max(p.z for p in points)
    middle = sum(points, mathutils.Vector()) / len(points)
    hits = [h[0].z for v, e, f in rest for h in [mathutils.bvhtree.BVHTree.FromPolygons(v, f).ray_cast(mathutils.Vector((middle.x, middle.y, high)), mathutils.Vector((0, 0, -1)))] if h[0]]
    if hits:
        top = max(hits)
        out['gap'] = round((low - top) / (high - low), 2)
        size = high - low
        for step in range(1, 30):
            z = top - step * size * 0.2
            cuts = [v[a].lerp(v[b], (z - v[a].z) / (v[b].z - v[a].z)).xy for v, e, f in rest for a, b in e if (v[a].z - z) * (v[b].z - z) < 0]
            groups = []
            for p in cuts:
                near = [g for g in groups if any((p - q).length < size * 0.4 for q in g)]
                groups = [g for g in groups if g not in near] + [sum(near, []) + [p]]
            out['legs'] = max(out['legs'], len(groups) if len(groups) == 4 else 0)
""".replace("now =", "import mathutils.bvhtree\nnow =", 1))
    if made is None:
        return False, "no Blender file saved"
    drawn = RENDER.exists()
    return made["legs"] == 4 and made["gap"] is not None and abs(made["gap"]) < 0.15 and drawn, f"{made}, picture: {drawn}"


ORBIT = DESKTOP / "scuba-test-orbit.mp4"


def orbit_check(_):
    """A real video where something red stays in view and what's seen of it changes as the camera goes round."""
    if not ORBIT.exists():
        return False, "no video saved"
    long = float(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(ORBIT)],
                                capture_output=True, text=True).stdout.strip() or 0)
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", str(ORBIT), "-vf", f"fps={4 / max(long, 0.1)},scale=64:36", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
                         capture_output=True).stdout
    looks = [raw[i:i + 6912] for i in range(0, len(raw) - 6911, 6912)]
    red = [sum(1 for i in range(0, 6912, 3) if p[i] > 60 and p[i] > 1.7 * p[i + 1] and p[i] > 1.7 * p[i + 2]) for p in looks]
    changed = [sum(abs(a - b) for a, b in zip(p, looks[0])) / 6912 for p in looks[1:]]
    ok = 1.5 <= long <= 2.6 and len(looks) >= 3 and min(red) > 20 and min(changed) > 3
    return ok, f"{long:.1f}s, red spots {red}, change {[round(c, 1) for c in changed]}"


HARD = [
    Job("crit", f"Move the {CRIT} in the Calendar app to the day after, same time.", crit_check, 1, setup=crit_setup, cleanup=crit_clean, apps=("Calendar",)),
    Job("about", f"What's the {CRIT} in my calendar about?", lambda a: ("poster" in a.lower(), a[:100]), 2, setup=crit_setup, cleanup=crit_clean, apps=("Calendar",)),
    Job("music", "Put on some lo-fi music on YouTube.", music_check, 2, setup=music_setup, cleanup=music_clean),
    Job("terrain", "Show me Mount Everest in Google Maps in 3D, on satellite view.", terrain_check, 3, setup=chrome_setup, cleanup=chrome_clean),
    Job("link", "Open the link in the email from Leah that's open in Mail.", link_check, 1, setup=leah_setup, cleanup=leah_clean, apps=("Mail",)),
    Job("marks", "Colour in each of the five days on the hike chart that's open in Chrome, with a label on each.", hike_check, 2,
        setup=hike_setup, cleanup=hike_clean),
    Job("chart", "Save a picture of just the hike chart that's open in Chrome to my Desktop.", chart_check, 1, setup=hike_setup, cleanup=hike_clean),
    Job("reply", "Open the link in Leah's email that's open in Mail, take a picture of just the chart, and put it in a reply to her saying "
        "Here's the climb. Leave it as a draft; don't send it.", reply_check(r"\.(png|jpe?g|tiff?)|image"), 3, setup=leah_setup, cleanup=leah_clean, apps=("Mail",)),
    Job("film", "Record 3 seconds of the screen and put the video in a reply to Leah's email that's open in Mail. Leave it as a draft; don't send it.",
        reply_check(r"\.(mp4|mov)"), 2, setup=leah_setup, cleanup=leah_clean, apps=("Mail",)),
    Job("shader", "In the shader file that's open in Xcode, make the ball red and blue, and show four of them in a 2 by 2 grid. Save it.",
        shader_check, 2, setup=shader_setup, cleanup=lambda: remove(SHADER), apps=("Xcode",)),
    page_job("order", "Put the reading list that's open in Chrome in order of price, cheapest at the top.",
             lambda r: r == {"order": ["The Long Run", "Tides", "Bread", "Salt", "Small Hours", "Night Garden"]}, 2),
    Job("inbox", "Which email in the inbox that's open in Chrome do I need to deal with first, and why?",
        lambda a: ("dana" in a.lower() and re.search(r"5 ?pm|deposit", a, re.I) is not None, a[:160]), 3,
        setup=lambda: page_setup("inbox"), cleanup=page_clean),
    Job("bug", "The project that's open in Xcode has failing tests. Fix the code so they pass. Don't change the tests.",
        bug_check, 3, setup=bug_setup, cleanup=lambda: remove(APP), apps=("Xcode",)),
    Job("deck", "Make a three-slide PowerPoint about drinking more water: a title slide, a slide with three reasons, and a slide with a table of "
        f"glasses a day: Mon 4, Tue 6, Wed 8. Save it as {DECK.name} on the Desktop.",
        deck_check, 4, setup=lambda: remove(DECK), cleanup=lambda: remove(DECK), apps=("Microsoft PowerPoint",)),
    Job("game", f"Write a noughts and crosses game for two players as one web page. Save it as {GAME.name} on the Desktop and open it in Chrome.",
        game_check, 3, setup=lambda: (remove(GAME), chrome_setup()), cleanup=lambda: (chrome_clean(), remove(GAME)), apps=("TextEdit",)),
    page_job("jigsaw", "Finish the jigsaw that's open in Chrome. Dropping a piece on another swaps them.",
             lambda r: r == {"places": list(range(9))}, 3),
    Job("snowman", f"Open Blender and make a snowman: three balls stacked up, biggest at the bottom, with a cone for a nose. Save it as {MODEL.name} on the Desktop.",
        snowman_check, 8, setup=model_clean, cleanup=model_clean, apps=("Blender", "Preview", "QuickTime Player")),
    Job("spin", f"In Blender, make the cube spin one full turn around its vertical axis over 120 frames, and end the animation there. Save it as {MODEL.name} on the Desktop.",
        spin_check, 6, setup=model_clean, cleanup=model_clean, apps=("Blender", "Preview", "QuickTime Player")),
    Job("render", f"In Blender, make a shiny gold monkey head on its own, then render a picture of it to {RENDER.name} on the Desktop, and save the file as {MODEL.name} there too.",
        render_check, 10, setup=model_clean, cleanup=model_clean, apps=("Blender", "Preview", "QuickTime Player")),
    Job("table", f"In Blender, make a table with four legs and a glass ball sitting on it, light it nicely, render a picture to {RENDER.name} on the Desktop, "
        f"and save the file as {MODEL.name} there too.", table_check, 12, setup=model_clean, cleanup=model_clean, apps=("Blender", "Preview", "QuickTime Player")),
    Job("orbit", f"In Blender, put a red monkey head on a grey floor and make a 2-second video of the camera going all the way around it. Save it as {ORBIT.name} on the Desktop.",
        orbit_check, 12, setup=lambda: (model_clean(), remove(ORBIT)), cleanup=lambda: (model_clean(), remove(ORBIT)), apps=("Blender", "Preview", "QuickTime Player")),
]

# MARK: - Fresh jobs
# A new set after every update, never run before it, so nothing is shaped around them. 17 December 2026.

def rlist_clean():
    osa(f'tell application "Reminders" to if exists list "{NAME} groceries" then delete list "{NAME} groceries"')


def nfolder_clean():
    osa(f'tell application "Notes" to if exists folder "{NAME} recipes" then delete folder "{NAME} recipes"')


PHOTO = DESKTOP / "scuba-test-photo.png"
OLD = DESKTOP / "scuba-test-old.txt"


def copies_of_photo():
    return [p for p in DESKTOP.glob("scuba-test-photo*.png") if p != PHOTO]


def photo_setup():
    remove(PHOTO, *copies_of_photo())
    shutil.copy("/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/GenericDocumentIcon.icns", PHOTO.with_suffix(".icns"))
    subprocess.run(["sips", "-s", "format", "png", str(PHOTO.with_suffix(".icns")), "--out", str(PHOTO)], capture_output=True)
    remove(PHOTO.with_suffix(".icns"))


def binned():
    """What's in the Bin from this job, as Finder sees it (the suite may not read the Bin's folder itself)."""
    names = osa('tell application "Finder" to get name of every item of trash whose name starts with "scuba-test-old"')
    return [name for name in names.split(", ") if name]


def bin_clean():
    """Takes the job's file back out of the Bin, then deletes it, leaving the rest of the Bin alone."""
    if binned():
        osa('tell application "Finder" to move (every item of trash whose name starts with "scuba-test-old") to (path to desktop folder)')
    remove(*DESKTOP.glob("scuba-test-old*.txt"))


alert = {}


def alert_setup():
    alert["was"] = osa("alert volume of (get volume settings)")


def alert_check(_):
    now = osa("alert volume of (get volume settings)")
    return now.isdigit() and abs(int(now) - 50) <= 4, f"alert volume {now}"


def alert_clean():
    if alert.get("was", "").isdigit():
        osa(f"set volume alert volume {alert['was']}")


finder = {}


def finder_setup():
    finder["windows"] = osa('tell application "Finder" to get id of every Finder window')


def downloads_check(_):
    name = osa('tell application "Finder" to if (count of Finder windows) > 0 then get name of target of front Finder window')
    return name == "Downloads", f"front Finder window: {name}"


def finder_clean():
    keep = set(filter(None, finder.get("windows", "").replace(" ", "").split(",")))
    for wid in filter(None, osa('tell application "Finder" to get id of every Finder window').replace(" ", "").split(",")):
        if wid not in keep:
            osa(f'tell application "Finder" to close Finder window id {wid}')


FRESH = [
    Job("rlist", f"Make a new list in Reminders called {NAME} groceries.",
        lambda _: (osa(f'tell application "Reminders" to exists list "{NAME} groceries"') == "true", "list"), 1,
        setup=rlist_clean, cleanup=rlist_clean, apps=("Reminders",)),
    Job("nfolder", f"Make a folder in Notes called {NAME} recipes.",
        lambda _: (osa(f'tell application "Notes" to exists folder "{NAME} recipes"') == "true", "folder"), 1,
        setup=nfolder_clean, cleanup=nfolder_clean, apps=("Notes",)),
    Job("duplicate", "Duplicate scuba-test-photo.png on the Desktop.", lambda _: (len(copies_of_photo()) == 1, f"copies: {len(copies_of_photo())}"), 1,
        setup=photo_setup, cleanup=lambda: remove(PHOTO, *copies_of_photo())),
    Job("bin", "Move scuba-test-old.txt on the Desktop to the Bin.", lambda _: (not OLD.exists() and len(binned()) == 1, "binned"), 1,
        setup=lambda: (bin_clean(), OLD.write_text("old")), cleanup=bin_clean),
    Job("percent", "Use Calculator to work out 18% of 2450 and tell me the answer.",
        lambda answer: (441 in numbers_in(answer), answer[:60]), 2, apps=("Calculator",)),
    Job("weekday", "What day of the week is 25 December 2027?", lambda a: ("saturday" in a.lower(), a[:60]), 1),
    Job("tab", "Open apple.com/au in a new tab in Chrome.", lambda _: ("apple.com/au" in chrome_url(), chrome_url()[:60]), 1,
        setup=chrome_setup, cleanup=chrome_clean),
    Job("wiki", "Look up the Murray River on Wikipedia in Chrome.", lambda _: ("wikipedia.org/wiki/murray_river" in chrome_url().lower(), chrome_url()[:70]), 1,
        setup=chrome_setup, cleanup=chrome_clean),
    Job("alert", "Set the Mac's alert volume to 50%.", alert_check, 1, setup=alert_setup, cleanup=alert_clean,
        apps=("System Settings",)),
    Job("downloads", "Open a Finder window showing my Downloads folder.", downloads_check, 1,
        setup=finder_setup, cleanup=finder_clean),
]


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
    Job("screenshot", "Take a picture of the whole screen and save it to the Desktop as scuba-test-screen.png.", image_check, 1,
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
    done = subprocess.run(command, capture_output=True, text=True, timeout=1500)
    lines = done.stdout.splitlines()
    looks = max([int(m.group(1)) for line in lines for m in [re.match(r"⏱ step (\d+):", line)] if m] or [0])
    answer = "\n".join(line for line in lines if not line.startswith(("·", "⏱"))).strip() or done.stderr.strip()
    return answer, looks, [line for line in lines if line.startswith("⏱")]


def run_command(request, command):
    """Has another command-line agent do the job; returns what it printed."""
    done = subprocess.run([part.replace("{request}", request) for part in shlex.split(command)], stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, timeout=1500)
    return (done.stdout + done.stderr).strip(), None, (done.stdout + done.stderr).strip().splitlines()[-80:]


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


def one(job, engine, by=None, command=None):
    """Runs one job. Scuba starts each with a new conversation, so it can't lean on the last."""
    if by in (None, "scuba") and not command:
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
            answer, looks, steps = run_command(request, command) if command else run_scuba(request, engine)
            finished = time.time()
            while True:  # a page may still be loading or a file saving; that counts towards the time
                looked = time.time()
                ok, detail = job.check(answer)
                if ok or looked - finished > 10:
                    break
                time.sleep(0.1)
            took = (looked if looked - finished > 0.2 else finished) - started
            if not ok:
                detail += f"  | {'It' if command else 'Scuba'} said: {answer[-300:] if command else answer[:120]!r}"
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
    parser.add_argument("--hard", action="store_true")
    parser.add_argument("--fresh", action="store_true")
    parser.add_argument("--by", default="scuba")
    parser.add_argument("--command")
    parser.add_argument("--name", default="other")
    parser.add_argument("--table", action="store_true")
    parser.add_argument("--list", action="store_true")
    args = parser.parse_args()
    if args.table:
        race_table()
        return
    chosen = FRESH if args.fresh else HARD if args.hard else [job for job in JOBS if not args.race or job.key in sum(RACE.values(), [])]
    chosen = [job for job in chosen if not args.only or job.key in args.only.split(",")]
    if args.list:
        for job in chosen:
            print(f"{job.key:11} {job.request() if callable(job.request) else job.request}")
        return
    if args.by != "scuba" and not args.race:
        parser.error("--by only works with --race")
    runs = []
    RESULTS.mkdir(exist_ok=True)
    who = args.name if args.command else args.engine or args.by
    saved = RESULTS / f"{time.strftime('%Y-%m-%d-%H%M')}-{'race-' if args.race else 'hard-' if args.hard else 'fresh-' if args.fresh else ''}{who}.json"
    # Anything the jobs' apps left running gets quit at the end, in case a check or cleanup woke one up again.
    were_running = {app: running(app) for job in chosen for app in job.apps}
    for round_ in range(1, args.runs + 1):
        for job in chosen:
            print(f"[{round_}/{args.runs}] {job.key}…", end=" ", flush=True)
            result = one(job, args.engine, args.by if args.race else None, args.command)
            runs.append(result)
            saved.write_text(json.dumps(runs, indent=2))
            looks = f", {result['looks']} looks (fewest {result['fewest']})" if result["looks"] is not None else ""
            print(f"{'✓' if result['ok'] else '✗'} {result['seconds']}s{looks}  {result['detail']}", flush=True)

    for app, was in were_running.items():
        if not was:
            quit_app(app)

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
