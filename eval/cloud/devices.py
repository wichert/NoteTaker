#!/usr/bin/env python3
"""Tries sync between this Mac and an iPhone, through real iCloud (ADR 0012, docs/release/sync-runs.md).

  devices.py SCENARIO…           with the connected iPhone (scripts/ios-device.sh, or IOS_DEVICE)
  devices.py --two-macs SCENARIO…  with a second copy of the Mac app instead
  devices.py list                the scenarios

Both apps are Debug builds signed for iCloud, launched with `-SyncRun YES` (SyncRun.swift): they do
what this script writes in a file and log what they see. Each uses a library of its own and zones of
its own in CloudKit's Development environment, never the person's; both are removed at the end
(--keep: not). On the iPhone the library is in the app's Documents, and the app empties it itself.
What stays: the recording that `delete` deletes is in the Mac's Trash, and the sound file on the iPhone
(Documents/sync-input).

Before: `make ios-device ICLOUD=YES`, and for the Mac `make app-run-icloud ARGS=…` or
build/DerivedData-icloud. The iPhone has to be unlocked when a run starts, and again after
`background`, and allows the local network once. Two copies on one Mac are one device to iCloud,
which doesn't notify the device a change came from: with --two-macs no notification arrives, only the
timer (--arg=-SyncEvery --arg=10) makes them look. Times are by this Mac's clock: how far the
iPhone's is ahead is worked out from the commands it was given.
"""
import argparse, atexit, json, math, os, pathlib, random, shutil, subprocess, sys, tempfile, time, uuid

ROOT = pathlib.Path(__file__).resolve().parents[2]
MAC_APP = ROOT / "build/DerivedData-icloud/Build/Products/Debug/Note Taker.app"
BUNDLE = "biz.simplon.notetaker"
TALK = ROOT / "eval/data/mls-nl/conversation-10m.wav"


def lines(text):
    """The log's lines, without one that was cut off by a kill or a full disk."""
    out = []
    for l in text.split("\n")[:-1]:
        try: out.append(json.loads(l))
        except json.JSONDecodeError: pass
    return out


class Device:
    name = ""

    def __init__(self):
        self.count = 0
        self.seen = []
        # How far this device's clock is ahead of this Mac's: between these two.
        self.ahead = [-math.inf, math.inf]

    def do(self, what, wait=60, **more):
        """Gives a command and waits until it's done; returns when it was."""
        self.count += 1
        before = len(self.log())
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump({"do": what, **more}, f)
        start = time.time()
        self.put(f.name, f"{self.count:04}.json")
        os.unlink(f.name)
        begin = self.until(lambda l: l["event"] == "begin" and l.get("do") == what, wait, f"{what} begun", before)
        # It began somewhere between those two moments.
        self.ahead = [max(self.ahead[0], begin["t"] - time.time()), min(self.ahead[1], begin["t"] - start)]
        line = self.until(lambda l: l["event"] in ("done", "failed") and l.get("do") == what, wait, f"{what} done", before)
        if line["event"] == "failed":
            raise SystemExit(f"{self.name}: {what} failed: {line['error']}")
        return self.time(line)

    def time(self, line):
        """A line's time by this Mac's clock."""
        return line["t"] - (0 if math.isinf(sum(self.ahead)) or isinstance(self, Mac) else sum(self.ahead) / 2)

    def until(self, test, wait, what, after=0):
        """The first line of the log, from `after`, that passes `test`."""
        end = time.time() + wait
        while True:
            lines = self.log()
            for line in lines[after:]:
                if test(line):
                    return line
            if time.time() > end:
                state = next((l["state"] for l in reversed(lines) if l["event"] == "state"), None)
                raise SystemExit(f"{self.name}: not within {wait} s: {what}\nlast: {json.dumps(state, ensure_ascii=False)}")
            time.sleep(self.pace)

    def sees(self, test, wait=60, what="", after=0):
        """When the app first showed a state that passes `test`, and that state."""
        line = self.until(lambda l: l["event"] == "state" and test(l["state"]), wait, what, after)
        return self.time(line), line["state"]

    @property
    def state(self):
        return next(l["state"] for l in reversed(self.log()) if l["event"] == "state")


class Mac(Device):
    pace = 0.2

    def __init__(self, name, folder, zones, args=()):
        super().__init__()
        self.name, self.folder = name, folder
        self.args = ["-LibraryFolder", str(folder), "-ICloudZones", zones, "-SyncRun", "YES", "-DeviceName", name, *args]

    def launch(self, *more):
        before = len(self.log())
        (self.folder / "run").mkdir(parents=True, exist_ok=True)
        # Right after a kill macOS sometimes says that the app isn't running (-600).
        for left in (4, 3, 2, 1, 0):
            if not subprocess.run(["open", "-n", "-g", str(MAC_APP), "--args", *self.args, *more], capture_output=left > 0).returncode: break
            time.sleep(0.5)
        # Without a window it wouldn't open its library: brought to the front once.
        end = time.time() + 30
        while not self.pid():
            if time.time() > end: raise SystemExit("the Mac app didn't start")
            time.sleep(0.2)
        subprocess.run(["osascript", "-e", f'tell application "System Events" to set frontmost of (first process whose unix id is {self.pid()}) to true'],
                       capture_output=True)
        self.until(lambda l: l["event"] == "state", 60, "a library", before)

    def pid(self):
        out = subprocess.run(["pgrep", "-f", f"LibraryFolder {self.folder} "], capture_output=True, text=True).stdout.split()
        return int(out[0]) if out else None

    def kill(self):
        if pid := self.pid():
            os.kill(pid, 9)
            while self.pid(): time.sleep(0.05)

    quit = kill

    def put(self, file, name):
        part = self.folder / "run" / (name + ".part")
        shutil.copy(file, part)
        part.rename(self.folder / "run" / name)

    def log(self):
        try:
            text = (self.folder / "run/log.jsonl").read_text()
        except FileNotFoundError:
            return []
        return lines(text)

    def clean(self):
        self.kill()
        shutil.rmtree(self.folder, ignore_errors=True)


class Phone(Device):
    pace = 0.5
    name = "iPhone"

    def __init__(self, library, zones, args=()):
        super().__init__()
        # The connection over wifi sleeps when it isn't used, and then counts as none: a question wakes it.
        for _ in range(3):
            if known := os.environ.get("IOS_DEVICE"):
                subprocess.run(["xcrun", "devicectl", "device", "info", "details", "--device", known, "--timeout", "40"], capture_output=True)
            self.id = subprocess.run([ROOT / "scripts/ios-device.sh"], capture_output=True, text=True).stdout.strip()
            if self.id: break
        if not self.id: raise SystemExit("no iPhone: see scripts/ios-device.sh")
        self.library, self.process = library, None
        self.args = ["-LibraryFolder", library, "-ICloudZones", zones, "-SyncRun", "YES", *args]
        self.copy = pathlib.Path(tempfile.mkdtemp()) / "log.jsonl"

    def ctl(self, *args, check=True, timeout=60):
        # Right after the command's three words: what follows the app's name is for the app.
        r = subprocess.run(["xcrun", "devicectl", *args[:3], "--device", self.id, "-q", *args[3:]], capture_output=True, text=True, timeout=timeout)
        if check and r.returncode: raise SystemExit(f"devicectl {' '.join(args[:3])}: {r.stderr.strip()[-600:]}")
        return r.returncode == 0

    def files(self, *args, **more):
        return self.ctl("device", *args, "--domain-type", "appDataContainer", "--domain-identifier", BUNDLE, **more)

    def is_locked(self):
        with tempfile.NamedTemporaryFile(suffix=".json") as out:
            self.ctl("device", "info", "lockState", "--json-output", out.name, check=False)
            try: return json.load(open(out.name))["result"]["passcodeRequired"]
            except (ValueError, KeyError): return False

    def unlocked(self, minutes=10):
        end = time.time() + minutes * 60
        if self.is_locked(): print(f"  UNLOCK THE IPHONE: waiting for it, {minutes} minutes at most", flush=True)
        while self.is_locked():
            if time.time() > end: raise SystemExit("the iPhone stayed locked")
            time.sleep(3)

    def launch(self, *more, wait=60, screen=True):
        # This script's own app first, or the next check takes it for the person's.
        self.kill()
        self.unlocked()
        # Never over a recording the person is making.
        if subprocess.run([ROOT / "eval/ios/idle.sh"], env={**os.environ, "IOS_DEVICE": self.id}).returncode:
            raise SystemExit("the app on the iPhone is busy")
        old = self.log()
        before = len(old)
        if "-EmptyLibrary" in more:
            # Its log is a new one: known by its first line.
            self.copy.unlink(missing_ok=True)
            self.seen = []
        with tempfile.NamedTemporaryFile(suffix=".json") as out:
            self.ctl("device", "process", "launch", "--terminate-existing", "--json-output", out.name, BUNDLE, "--", *self.args, *more)
            self.process = json.load(open(out.name))["result"]["process"]["processIdentifier"]
        if "-EmptyLibrary" in more:
            before, end = 0, time.time() + wait
            while not (l := self.log()) or l[:1] == old[:1]:
                if time.time() > end: raise SystemExit("the iPhone's test library wasn't emptied")
                time.sleep(self.pace)
        self.until(lambda l: l["event"] == "state", wait, "a library", before)
        # Else the phone locks itself; each new process has to be told.
        if screen: self.do("screen", on=True)

    def runs(self):
        with tempfile.NamedTemporaryFile(suffix=".json") as out:
            self.ctl("device", "info", "processes", "--json-output", out.name)
            return any(p.get("processIdentifier") == self.process for p in json.load(open(out.name))["result"]["runningProcesses"])

    def kill(self):
        if not self.process: return
        for _ in range(4):
            self.ctl("device", "process", "signal", "--pid", str(self.process), "--signal", "SIGKILL", check=False)
            if not self.runs():
                self.process = None
                return
            time.sleep(0.5)
        print("the app may still run on the iPhone, with the test's arguments. CLOSE IT THERE before using it: "
              "it would record the test file, not the microphone", file=sys.stderr)

    def away(self):
        """Another app in front."""
        self.ctl("device", "process", "launch", "com.apple.Preferences")

    def put(self, file, name):
        # The app may have taken the file before devicectl looks at it again, which it calls an
        # error. Whether it arrived is seen in the log.
        self.files("copy", "to", "--source", file, "--destination", f"Documents/{self.library}/run/{name}", check=False)

    def log(self):
        # A copy of a file that isn't there fails: then what was seen before.
        self.files("copy", "from", "--source", f"Documents/{self.library}/run/log.jsonl", "--destination", str(self.copy), check=False)
        try:
            # Copied while the app writes it, it can come in empty or short.
            new = lines(self.copy.read_text())
            if len(new) >= len(self.seen): self.seen = new
        except (FileNotFoundError, UnicodeDecodeError):
            pass
        return self.seen

    def clean(self):
        self.kill()
        try:
            self.launch("-EmptyLibrary", "YES", screen=False)
            if self.state["recordings"]: raise SystemExit("not empty")
        except SystemExit as e:
            raise SystemExit(f"the test library may still be on the iPhone (Documents/{self.library}): {e}")
        finally:
            self.kill()


# What a state says

def one(state, id): return next((r for r in state["recordings"] if r["id"] == id), {})


def results(name, **values):
    print(f"  {name}: " + ", ".join(f"{k.replace('_', ' ')} {v:.1f} s" if isinstance(v, float) else f"{k.replace('_', ' ')} {v}" for k, v in values.items()), flush=True)
    RESULTS.append({"name": name, **values})


RESULTS = []


def check(what, ok):
    if not ok: raise SystemExit(f"NOT AS EXPECTED: {what}")


class Pair:
    def __init__(self, mac, other): self.mac, self.other = mac, other

    def record(self, on, seconds=40):
        """A recording made on this device: its id, and when Stop was given."""
        n = len(on.log())
        on.do("record")
        t, s = on.sees(lambda s: s.get("active") and not s["active"]["starting"], 300, "a recording", n)
        time.sleep(seconds)
        # Not from when it was ready: on the iPhone, Stop only returns once it was sent.
        n = len(on.log())
        on.do("stop", wait=180)
        stop = on.time(next(l for l in on.log()[n:] if l["event"] == "begin"))
        id = s["active"]["id"]
        on.sees(lambda s: one(s, id).get("state") == "ready" and one(s, id).get("text"), 180, "a finished recording")
        return id, stop

    def shared(self):
        """A recording that syncs and is on both."""
        there = {r["id"] for r in self.other.state["recordings"] if r.get("text")}
        id = next((r["id"] for r in self.mac.state["recordings"] if r["id"] in there and r["copy"] and r.get("sync") is not False), None)
        if not id:
            id, _ = self.record(self.mac, 15)
            self.other.sees(lambda s: one(s, id).get("text"), 400, "its text")
        return id

    def no_errors(self):
        for d in (self.mac, self.other): check(f"no error on {d.name}: {d.state['error']}", not d.state["error"])

    def same(self, id, wait=90):
        """Both have the same version of it, in the end."""
        end = time.time() + wait
        while time.time() < end:
            a, b = one(self.mac.state, id), one(self.other.state, id)
            if a.get("text") and all(a.get(k) == b.get(k) for k in ("text", "title", "speakers")): return a
            time.sleep(1)
        raise SystemExit(f"different: {a}\n{b}")

    # Scenarios

    def start(self):
        """Sync on, on both, with the context they both have."""
        self.mac.do("sync", on=True)
        self.mac.do("context", on=True)
        self.mac.do("now")
        self.other.do("sync", on=True, wait=120)
        self.other.do("merge")
        self.other.do("now")
        s = self.other.state
        check("one context, that syncs", len(s["contexts"]) == 1 and s["contexts"][0]["sync"] and s["key"])
        results("start", nearby_allowed=f"mac {not self.mac.state['nearbyDenied']}, other {not s['nearbyDenied']}")

    def recordings(self):
        """One made on each device: the text on the other, then the sound."""
        for a, b in ((self.mac, self.other), (self.other, self.mac)):
            id, stop = self.record(a)
            text, _ = b.sees(lambda s: one(s, id).get("text"), 400, "its text")
            sound, _ = b.sees(lambda s: one(s, id).get("sound") and one(s, id).get("text"), 400, "its sound")
            x = self.same(id)
            check("the device it was made on", all(one(d.state, id)["device"] == NAMES[a] for d in (self.mac, self.other)))
            results(f"recorded on {a.name}", text_after_stop=text - stop, sound_after_stop=sound - stop, words=x["words"], made_on=x["device"])

    def edits(self):
        """Both change the same recording before they hear of each other."""
        id = self.shared()
        for d in (self.mac, self.other): d.do("sync", on=False)
        self.mac.do("fix", recording=id, number=2, text="Zuidrand")
        self.mac.do("title", recording=id, text="Kwartaaloverleg")
        self.other.do("speaker", recording=id, number=1, text="Anna")
        self.other.do("word", text="Klaprozenweg")
        for d in (self.other, self.mac, self.other): d.do("sync", on=True, wait=120)
        x = self.same(id)
        check("the fix", all(any("Zuidrand" in w for w in one(d.state, id)["edited"]) for d in (self.mac, self.other)))
        check("both edits", x["title"] == "Kwartaaloverleg" and any("Anna" in s for s in x["speakers"]))
        check("the word", all("Klaprozenweg" in d.state["contexts"][0]["words"] for d in (self.mac, self.other)))
        results("edited on both", kept="the fix, the title, the name and the word")

    def speed(self):
        """How long a change takes, when the other app is open."""
        id = self.shared()
        for a, b in ((self.mac, self.other), (self.other, self.mac)):
            took, n = [], len(b.log())
            for i in range(3):
                title = f"{a.name} {i} {uuid.uuid4().hex[:4]}"
                t = a.do("title", recording=id, text=title)
                seen, _ = b.sees(lambda s: one(s, id).get("title") == title, 260, "the title")
                took.append(seen - t)
            results(f"a title from {a.name}", took=" ".join(f"{t:.1f}" for t in took), pushes=sum(l["event"] == "push" for l in b.log()[n:]))

    def refused(self):
        """The one-recorder check, each way."""
        for a, b in ((self.mac, self.other), (self.other, self.mac)):
            a.do("record")
            a.sees(lambda s: s.get("active") and not s["active"]["starting"], 60, "a recording")
            time.sleep(6)
            for i in range(3):
                had, n = len(b.state["recordings"]), len(b.log())
                t = b.do("record")
                seen, s = b.sees(lambda s: s["refusedBy"], 30, "a refusal", n)
                check("refused by the other's name", s["refusedBy"] == NAMES[a])
                b.sees(lambda s: s["refusedBy"] and not s.get("active") and len(s["recordings"]) == had, 30, "nothing left of it", n)
                results(f"{b.name} refused, {a.name} records", after=seen - t, says=s["refusedBy"])
                b.do("ok")
            check("the other goes on", a.state.get("active"))
            a.do("stop", wait=180)
            time.sleep(3)
        self.no_errors()

    def together(self):
        """Both start at once: one goes on."""
        for i in range(3):
            n = [len(self.mac.log()), len(self.other.log())]
            for d in (self.mac, self.other):
                d.count += 1
            with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f: json.dump({"do": "record"}, f)
            # The phone's file takes a second or so to get there; the difference is in the result.
            self.other.put(f.name, f"{self.other.count:04}.json")
            self.mac.put(f.name, f"{self.mac.count:04}.json")
            time.sleep(12)
            logs = [self.mac.log()[n[0]:], self.other.log()[n[1]:]]
            began = [next(d.time(l) for l in log if l["event"] == "begin") for d, log in zip((self.mac, self.other), logs)]
            on = [d for d in (self.mac, self.other) if d.state.get("active")]
            refusals = [d.state["refusedBy"] for d in (self.mac, self.other)]
            results("both start", apart=abs(began[0] - began[1]), goes_on=" and ".join(d.name for d in on), refused_by=" ".join(filter(None, refusals)))
            check("one goes on", len(on) == 1)
            off = next(d for d in (self.mac, self.other) if d is not on[0])
            check("the other was refused, with its name", off.state["refusedBy"] == NAMES[on[0]])
            for d in on: d.do("stop", wait=180)
            for d in (self.mac, self.other): d.do("ok")
            time.sleep(3)
        self.no_errors()

    def delete(self):
        """Deleted on one, gone on the other; private again, it stays there."""
        id, _ = self.record(self.mac, 15)
        self.other.sees(lambda s: one(s, id).get("sound"), 200, "it")
        self.mac.sees(lambda s: one(s, id).get("copy"), 60, "it in iCloud")
        n = len(self.mac.log())
        t = self.mac.do("private", recording=id)
        self.mac.sees(lambda s: one(s, id) and not one(s, id)["copy"], 60, "out of iCloud", n)
        seen, s = self.other.sees(lambda s: one(s, id).get("sync") is False, 260, "it private there too")
        check("its text and sound still there", one(s, id).get("text") and one(s, id)["sound"])
        results("kept on this device again", other_keeps_it=seen - t)
        id, _ = self.record(self.other, 15)
        self.mac.sees(lambda s: one(s, id).get("sound"), 200, "it")
        t = self.other.do("delete", recording=id)
        seen, _ = self.mac.sees(lambda s: not one(s, id) , 260, "it gone", len(self.mac.log()) - 1)
        results("deleted", gone_on_the_other=seen - t)

    def background(self):
        """The iPhone's app isn't in front: does iCloud's notification wake it?"""
        id = self.shared()
        n = len(self.other.log())
        self.other.away()
        self.other.until(lambda l: l["event"] == "back", 20, "the background", n)
        time.sleep(10)
        n, made = len(self.other.log()), []
        # Five changes, a minute apart: iOS decides which notifications it passes on, and when.
        for i in range(5):
            title = f"Terwijl de app dicht is {i} " + uuid.uuid4().hex[:4]
            made.append(self.mac.do("title", recording=id, text=title))
            time.sleep(60)
        t, new = made[0], self.other.log()[n:]
        push = next((self.other.time(l) - t for l in new if l["event"] == "push"), None)
        seen = next((self.other.time(l) - t for l in new if l["event"] == "state" and one(l["state"], id).get("title") == title), None)
        results("in the background", changes=5, pushes=sum(l["event"] == "push" for l in new), first_push="none in 5 minutes" if push is None else push, last_title="not there" if seen is None else seen - (made[-1] - made[0]))
        n = len(self.other.log())
        self.other.launch()
        self.other.sees(lambda s: one(s, id).get("title") == title, 60, "the title once it's open", n)
        results("opened again", title="there")

    def wiped(self):
        """The data in iCloud is deleted: both keep everything, and stop."""
        self.shared()
        for d in (self.mac, self.other): d.do("now", wait=200)
        had = [len(d.state["recordings"]) for d in (self.mac, self.other)]
        private = [{r["id"] for r in d.state["recordings"] if r.get("sync") is False} for d in (self.mac, self.other)]
        before = [len(d.log()) for d in (self.mac, self.other)]
        remove(ZONES)
        for d, n, lines in zip((self.mac, self.other), had, before):
            d.do("now")
            s = d.sees(lambda s: s["phase"] == "off", 60, "sync off", lines)[1]
            check("stopped, with everything", s["stopped"] == "dataDeleted" and len(d.state["recordings"]) == n)
        before = [len(d.log()) for d in (self.mac, self.other)]
        # The Mac first; the iPhone's own round must not take the rest for private.
        self.mac.do("sync", on=True, wait=200)
        self.other.do("sync", on=True, wait=200)
        for d, n, was, lines_ in zip((self.mac, self.other), had, private, before):
            _, s = d.sees(lambda s: all(r["copy"] or r["id"] in was for r in s["recordings"]), 200, "all in iCloud again", lines_)
            time.sleep(1)
            s = d.state
            check(f"all there on {d.name}, nothing made private", len(s["recordings"]) == n and s["contexts"][0]["sync"]
                  and {r["id"] for r in s["recordings"] if r.get("sync") is False} == was)
        results("iCloud's data deleted", kept=f"{had[0]} and {had[1]} recordings, on again")

    def kills(self):
        """Two Macs: 40 kills at random moments, with fixes on both sides."""
        random.seed(12)
        ids = [self.record(self.mac, 12)[0] for _ in range(3)]
        for id in ids: self.other.sees(lambda s: one(s, id).get("sound"), 120, "it")
        at, words = {}, {}
        for i in range(40):
            d = (self.mac, self.other)[i % 2]
            id = random.choice(ids)
            # Each fix a place of its own: all of them have to be there in the end.
            for j, e in enumerate((self.mac, self.other)):
                place = 2 * (len(words.get(id, {}))) + 1
                if place < one(e.state, id)["words"]:
                    words.setdefault(id, {})[place] = f"w{i}{'ab'[j]}"
                    e.do("fix", recording=id, number=place, text=f"w{i}{'ab'[j]}")
            lines = len(d.log())
            # From the start of the round that sends it, or takes it in.
            try: d.until(lambda l: l["event"] == "state" and "busy" in l["state"]["phase"], 12, "a round", lines)
            except SystemExit: pass
            time.sleep(random.random() * 1.5)
            phase = d.state["phase"]
            at[phase] = at.get(phase, 0) + 1
            d.kill()
            d.launch()
        for d in (self.mac, self.other, self.mac, self.other): d.do("now")
        for id in ids:
            self.same(id)
            for d in (self.mac, self.other):
                t = json.loads((d.folder / "Recordings" / id / "transcript.json").read_text())
                there = [w["text"] for s in t["segments"] for x in s["sentences"] for w in x["words"]]
                lost = [w for w in words.get(id, {}).values() if not any(w in t for t in there)]
                check(f"every fix on {d.name}, but {lost} of {len(words.get(id, {}))}", not lost)
        for d in (self.mac, self.other): check("no error", not d.state["error"] and len(d.state["recordings"]) == 3)
        results("kills", times=40, while_=at, fixes=sum(map(len, words.values())), then="the same on both, every fix there")

    def full(self):
        """Two Macs: the disk the other one's library is on fills up (a disk image of 900 MB)."""
        disk = self.other.folder.parent
        def fill(left):
            (disk / "filler").unlink(missing_ok=True)
            time.sleep(1)
            free = shutil.disk_usage(disk).free
            with open(disk / "filler", "wb", buffering=0) as f:
                for _ in range(max(0, (free - (left << 20)) >> 20) if left else 0): f.write(os.urandom(1 << 20))
                # To the last block.
                for size in (1 << 20, 4096, 4096, 4096) if not left else ():
                    try:
                        while f.write(os.urandom(size)) == size: pass
                    except OSError: os.fsync(f.fileno())
            return shutil.disk_usage(disk).free >> 20
        room = fill(300)
        id, _ = self.record(self.mac, 12)
        self.other.sees(lambda s: one(s, id).get("text"), 60, "its text")
        self.other.do("now")
        check("no sound with little room", not one(self.other.state, id)["sound"])
        results("little room", free=f"{room} MB", text="there", sound="not fetched")
        room = fill(0)
        before = one(self.other.state, id)["text"]
        self.mac.do("fix", recording=id, number=3, text="Volgelopen")
        self.mac.do("now")
        more, _ = self.record(self.mac, 12)
        self.mac.do("now")
        time.sleep(15)
        # Its log is on the full disk too: what is there says what it did.
        kept = json.loads((self.other.folder / "Recordings" / id / "transcript.json").read_text())
        words = [w["text"] for s in kept["segments"] for x in s["sentences"] for w in x["words"]]
        check("the old text, whole", len(words) == one(self.mac.state, id)["words"])
        waits = "Volgelopen" not in words
        (disk / "filler").unlink()
        t = time.time()
        self.other.sees(lambda s: one(s, id).get("text") and one(s, id)["text"] != before and one(s, more).get("text"), 60, "both changes")
        self.same(id); self.same(more)
        self.other.sees(lambda s: one(s, id).get("sound") and one(s, more).get("sound"), 60, "both sounds")
        results("full", free=f"{room} MB", the_fix="waited, the old text whole" if waits else "was written", after_making_room=time.time() - t, then="the fix, the new recording and both sounds")

    def killed(self):
        """Killed over and over while it sends and while it takes in: in the end both are the same."""
        ids = [self.record(self.mac, 12)[0] for _ in range(2)]
        delays = [0.3, 0.6, 1, 1.5, 2, 2.5, 3, 4]
        for i, delay in enumerate(delays):
            d = (self.mac, self.other)[i % 2]
            self.mac.do("title", recording=ids[0], text=f"Titel {i}")
            self.mac.do("fix", recording=ids[1], number=i, text=f"woord{i}")
            time.sleep(delay)
            d.kill()
            d.launch()
        for d in (self.mac, self.other, self.mac, self.other): d.do("now")
        for id in ids: self.same(id)
        for d in (self.mac, self.other):
            edited = one(d.state, ids[1])["edited"]
            lost = [i for i in range(len(delays)) if not any(f"woord{i}" in w for w in edited)]
            check(f"every fix on {d.name}, but {lost}", not lost)
        check("the last title", one(self.mac.state, ids[0])["title"] == f"Titel {len(delays) - 1}")
        check("no error", not self.mac.state["error"] and not self.other.state["error"])
        results("killed", times=len(delays), then="the same on both, every fix there")


NAMES = {}
ZONES = ""
ALL = ["recordings", "edits", "speed", "refused", "together", "delete", "killed", "wiped", "background"]
# With --two-macs only, and not part of `all`: a long one, and one that needs a disk to fill.
MACS = ["kills", "full"]


def remove(zones):
    r = subprocess.run([ROOT / "eval/cloud/check.sh", "--remove", zones], capture_output=True, text=True)
    if "removed" not in r.stdout + r.stderr: print(f"zones not removed? eval/cloud/check.sh --remove {zones}", (r.stdout + r.stderr)[-300:], file=sys.stderr)


def main():
    global ZONES
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("scenarios", nargs="+")
    p.add_argument("--two-macs", action="store_true")
    p.add_argument("--keep", action="store_true")
    p.add_argument("--microphone", action="store_true", help="the iPhone's own, not a file")
    p.add_argument("--wait", type=int, default=10, help="minutes to wait for the iPhone to be unlocked (10)")
    p.add_argument("--arg", action="append", default=[], help="another launch argument, for both")
    o = p.parse_args()
    if o.scenarios == ["list"]:
        for n in ALL + MACS: print(f"{n:12} {getattr(Pair, n).__doc__}")
        return
    todo = [n for n in ALL if not (o.two_macs and n == "background")] if o.scenarios == ["all"] else o.scenarios
    for n in todo:
        if n not in ALL + MACS: p.error(f"no scenario {n}")
        if n == "background" and o.two_macs: p.error("background needs an iPhone")
        if n in MACS and not o.two_macs: p.error(f"{n} needs --two-macs")
    ZONES = "Run" + uuid.uuid4().hex[:8]
    folder = ROOT / "build/cloud-devices" / time.strftime("%Y%m%d-%H%M%S")
    folder.mkdir(parents=True)
    file = ["-FakeMicrophoneFile", str(TALK)]
    mac = Mac("ada", folder / "ada", ZONES, file + o.arg)
    if o.two_macs:
        there = folder / "tweede"
        if "full" in o.scenarios:
            subprocess.run(["hdiutil", "create", "-size", "900m", "-type", "SPARSE", "-fs", "APFS", "-volname", "nt-sync", folder / "disk", "-quiet"], check=True)
            subprocess.run(["hdiutil", "attach", folder / "disk.sparseimage", "-mountpoint", folder / "disk", "-nobrowse", "-quiet"], check=True)
            there = folder / "disk/tweede"
        other = Mac("tweede", there, ZONES, file + o.arg)
        names = "tweede"
    else:
        other = Phone("sync-run", ZONES, ["-DeviceName", "Proefiphone"] + ([] if o.microphone else ["-FakeMicrophoneFile", "sync-input/talk.wav"]) + o.arg)
        names = "Proefiphone"
        if not o.microphone: other.files("copy", "to", "--source", str(TALK), "--destination", "Documents/sync-input/talk.wav", timeout=300)
        other.unlocked(o.wait)
    NAMES.update({mac: "ada", other: names})

    def end():
        # Each on its own: one that fails must not leave the rest behind.
        def step(what, f):
            try: f()
            except (Exception, SystemExit) as e: print(f"{what}: {e}", file=sys.stderr)
        for d in (mac, other):
            step(f"the log of {d.name}", lambda: (folder / f"{d.name}.jsonl").write_text("".join(json.dumps(l) + "\n" for l in d.log())))
            # Also with --keep: left running, the app would be opened with the test's arguments.
            step(f"ending {d.name}", d.kill)
        step("the results", lambda: (folder / "results.json").write_text(json.dumps(RESULTS, indent=1, ensure_ascii=False)))
        if o.keep:
            print(f"kept: zones {ZONES}, {folder}")
            return
        for d in (mac, other): step(f"cleaning up {d.name}", d.clean)
        if (folder / "disk").exists():
            subprocess.run(["hdiutil", "detach", folder / "disk", "-force", "-quiet"])
            (folder / "disk.sparseimage").unlink(missing_ok=True)
        step("the zones", lambda: remove(ZONES))
    atexit.register(end)
    mac.launch()
    other.launch(*([] if o.two_macs else ["-EmptyLibrary", "YES"]))
    pair = Pair(mac, other)
    pair.start()
    for name in todo:
        print(f"== {name}: {getattr(Pair, name).__doc__}", flush=True)
        getattr(pair, name)()
    if not o.two_macs: print(f"the iPhone's clock is {other.ahead[0]:.2f} to {other.ahead[1]:.2f} s ahead of the Mac's, which the times take into account")
    print("all as expected")


if __name__ == "__main__":
    main()
