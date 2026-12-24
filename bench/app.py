"""Builds a commit of the Mac app and drives it through the probe, away from your data."""
import contextlib, fcntl, json, os, shutil, subprocess, tempfile, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent
RETURN, TAB, ESCAPE, UP, DOWN = ("\r", 36), ("\t", 48), ("\x1b", 53), ("\uf700", 126), ("\uf701", 125)


def sh(*args, **kw):
    return subprocess.run([str(a) for a in args], check=True, text=True, capture_output=True, **kw).stdout.strip()


@contextlib.contextmanager
def lock(path):
    """Holds the lock file that other benchmarks on this Mac wait for."""
    if not path:
        yield
        return
    with open(path, "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield


def add_options(p):
    p.add_argument("--before", default="origin/main")
    p.add_argument("--after", default="HEAD")
    p.add_argument("--projects", type=int, default=120)
    p.add_argument("--threads", type=int, default=2000)
    p.add_argument("--open-threads", type=int, default=40, help="how many are open; the rest are settled")
    p.add_argument("--t3-ms", type=float, default=0, help="how long the fake T3 takes to answer a lookup")
    p.add_argument("--send-ms", type=float, default=50, help="how long the fake T3 takes for a send")
    p.add_argument("--rect", default="40,120,800,500", help="where the capture was on screen: x,y,w,h from the top left")
    p.add_argument("--work", type=Path, default=Path(tempfile.gettempdir()) / "shotprompt-bench")
    p.add_argument("--jobs", type=int, default=2, help="for swift build")
    p.add_argument("--lock", help="a lock file shared with other benchmarks on this Mac")


def build(ref, work, jobs, lock_file):
    """A release build of a commit, and of core.swift against it, from its own export, so nothing local leaks in."""
    sha = sh("git", "rev-parse", "--verify", ref + "^{commit}", cwd=REPO)
    source, binary, core = work / f"src-{sha[:12]}", work / f"ShotPromptBench-{sha[:12]}", work / f"CoreBench-{sha[:12]}"

    def product(name, to):
        with lock(lock_file):
            sh("swift", "build", "-c", "release", "--product", name, "-j", jobs, cwd=source)
        shutil.copy(Path(sh("swift", "build", "-c", "release", "--show-bin-path", cwd=source)) / name, to)

    if not source.exists():
        with tempfile.TemporaryDirectory(dir=work) as part:
            archive = subprocess.Popen(["git", "archive", sha], cwd=REPO, stdout=subprocess.PIPE)
            subprocess.run(["tar", "-x", "-C", part], stdin=archive.stdout, check=True)
            shutil.copytree(part, source)
    if not binary.exists():
        product("ShotPrompt", binary)  # its own name gives it its own settings, apart from the installed app's
    if not core.exists() or core.stat().st_mtime < (HERE / "core.swift").stat().st_mtime:
        (source / "CoreBench").mkdir(exist_ok=True)
        shutil.copy(HERE / "core.swift", source / "CoreBench" / "main.swift")
        target = 'package.targets.append(.executableTarget(name: "CoreBench", dependencies: ["ShotPromptCore"], path: "CoreBench"))\n'
        package = source / "Package.swift"
        package.write_text(package.read_text().replace(target, "") + target)
        product("CoreBench", core)
    return sha, binary, core


def prepare(a):
    """The work folder with the probe, the fake dispatcher, the screenshot and both builds."""
    work = a.work.resolve()
    work.mkdir(parents=True, exist_ok=True)
    sh("clang", "-O2", "-fobjc-arc", "-dynamiclib", "-framework", "AppKit", "-framework", "QuartzCore",
       "-o", work / "probe.dylib", HERE / "probe.m")
    sh("clang", "-O2", "-o", work / "t3-dispatch", HERE / "fake-t3-dispatch.c")
    if not (work / "capture.png").exists():
        sh("swift", HERE / "capture.swift", work / "capture.png")
    return work, {"before": build(a.before, work, a.jobs, a.lock), "after": build(a.after, work, a.jobs, a.lock)}


class App:
    """One running build, on the fixture and the fake dispatcher only."""

    def __init__(self, binary, data, work, t3_ms=0, send_ms=50, **settings):
        self.dir = Path(tempfile.mkdtemp(prefix="run-", dir=work))
        self.captures, self.log = self.dir / "captures", self.dir / "dispatch.log"
        self.captures.mkdir()
        self.log.touch()
        self.name, self.data, self.t3_ms, self.count, self.sends = Path(binary).name, data, t3_ms, 0, 0
        env = {k: v for k, v in os.environ.items() if not k.startswith(("SHOT_PROMPT", "DYLD", "XPC_"))}
        env |= {"DYLD_INSERT_LIBRARIES": str(work / "probe.dylib"), "SHOT_PROMPT_CAPTURE_DIR": str(self.captures),
                "SHOT_PROMPT_T3_DB": data["db"], "SHOT_PROMPT_DISPATCH": str(work / "t3-dispatch"),
                "SHOT_PROMPT_CWD": data["default"], "FAKE_T3_LOG": str(self.log), "FAKE_T3_ANSWERS": data["answers"],
                "FAKE_T3_MS": str(t3_ms), "FAKE_T3_SEND_MS": str(send_ms)}
        # Launch arguments override stored settings. The context settings are off, so
        # no window of yours is read, and "location" keeps it off your screenshot folder.
        defaults = {"location": self.captures, "target": "command", "showMenuBarIcon": "NO", "mirrorReplies": "NO",
                    "lastTargetMinutes": 0, "recentFolders": "()", "receiverPort": 0, "typeToOpen": "YES",
                    "pasteIntoT3": "NO", "NSAppSleepDisabled": "YES", "ApplePersistenceIgnoreState": "YES",
                    **{f"context{k}": "NO" for k in ("App", "Title", "URL", "Element", "WindowShot", "AutoProject")}}
        arguments = [str(x) for k, v in (defaults | settings).items() for x in ("-" + k, v)]
        self.process = subprocess.Popen([str(binary)] + arguments, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=open(self.dir / "stderr.log", "w"), text=True)

    def ask(self, **command):
        self.process.stdin.write(json.dumps({k: v for k, v in command.items() if v is not None}) + "\n")
        self.process.stdin.flush()
        line = self.process.stdout.readline()
        if not line:
            raise SystemExit(f"the app exited; see {self.dir}/stderr.log")
        answer = json.loads(line)
        if "error" in answer or "timeout" in answer:
            raise SystemExit(f"{command}\n-> {answer}\nthe app shows {self.ask(cmd='state')}")
        return answer

    def key(self, key, *until, flags=0):
        return self.ask(cmd="key", text=key[0], code=key[1], flags=flags, until=until)

    def type(self, text, *until, gap=60, then=None):
        return self.ask(cmd="type", text=text, gap=gap, until=until, then=then)

    def wait(self, *until):
        return self.ask(cmd="wait", until=until)

    def capture(self, picture, rect, *until):
        self.count += 1
        target = self.captures / f"SCR-{self.count}.png"
        return target, self.ask(cmd="capture", source=str(picture), target=str(target), rect=rect,
                                until=until or [["icon", ""]])

    def requests(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def sent(self):
        """The one send since the last call: when the dispatcher started and ended, and its arguments."""
        deadline = time.time() + 5
        while True:
            sends = [r for r in self.requests() if r["send"]]
            if len(sends) > self.sends or time.time() > deadline:
                break
            time.sleep(0.005)
        if len(sends) != self.sends + 1:
            raise SystemExit(f"expected one send, got {sends[self.sends:]}")
        self.sends += 1
        return sends[-1]

    def close(self):
        self.process.stdin.close()
        try:
            self.process.wait(5)
        except subprocess.TimeoutExpired:
            self.process.kill()
        # The settings this build stored; macOS would keep an emptied file.
        subprocess.run(["defaults", "delete", self.name], capture_output=True)
        (Path.home() / "Library/Preferences" / f"{self.name}.plist").unlink(missing_ok=True)
        shutil.rmtree(self.dir, ignore_errors=True)
