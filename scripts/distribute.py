#!/usr/bin/env python3
"""Local macOS build/install/release tooling. Uses only Python's standard library."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import ctypes
import hashlib
import json
import os
from pathlib import Path
import plistlib
import platform
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parent.parent
REPO = "yixunx/ymux"
TEAM = "4ZD796937Q"
RELEASE_ID = "dev.yixunx.ymux"
DEV_ID = RELEASE_ID + ".dev"
# A fixed third identity for trying long-lived UI branches without touching Dev.
PREVIEW_ID = RELEASE_ID + ".preview"
DATA_DIRECTORIES = {RELEASE_ID: "ymux", DEV_ID: "ymux-dev", PREVIEW_ID: "ymux-preview"}
PROFILE = os.environ.get("YMUX_NOTARY_PROFILE", "xmux-notary")
# notarytool's default store can't be read while the screen is locked, so an unattended
# release failed with "No Keychain password item found". A profile stored in this keychain
# file (`store-credentials ... --keychain <file>`) can be; it's used when it holds the profile.
NOTARY_KEYCHAIN = Path(os.environ.get("YMUX_NOTARY_KEYCHAIN", str(Path.home() / "Library/Keychains/login.keychain-db")))
# A release has two Mac apps (#310), both `ymux.app` with the same bundle ID and data:
# under the name releases always used, ymux without phone access, for a Mac that doesn't
# pair with the iPhone app; and the full app, with phone access, which `release` installs here.
APP_ASSET = "ymux-macos-arm64.zip"
FULL_ASSET = "ymux-full-macos-arm64.zip"
# Its Info.plist says so (`YmuxVariant`; `ymux --version` and About show it).
NOPHONE_VARIANT = "no phone"
# Release builds have their own folder, so `verify` can compile them while the debug build and its
# tests use .build. Both variants share it: only YmuxMain differs, so the second takes seconds.
RELEASE_SCRATCH = ".build/ship"
# Every symbol and type descriptor of the phone module carries its name; `check_variant`
# looks for it in a built binary.
PHONE_MODULE = b"YmuxPhone"
MACHO_UUID = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
# The Linux server (docs/ymuxd.md), a static binary from scripts/build-ymuxd-linux.sh.
YMUXD_ASSET = "ymuxd-linux-x86_64"
# Runs the staged ymuxd to read its version; an amd64 image is emulated on Apple Silicon.
YMUXD_CHECK_IMAGE = "ubuntu:22.04"
# The files a release's "Prepare release" commit changes. A tested commit followed only by
# changes to these still counts as tested (`verified_record`).
VERSION_FILES = {"VERSION", "BUILD_NUMBER", "CHANGELOG.md"}
# The MIT licenses of the color schemes built-in themes are adapted from (#379), in ThirdParty.
THEME_LICENSES = (
    "Ayu-LICENSE", "Catppuccin-LICENSE", "Everforest-LICENSE", "Flexoki-LICENSE", "Gruvbox-Material-LICENSE",
    "Kanagawa-LICENSE", "Melange-LICENSE", "Nord-LICENSE", "Rose-Pine-LICENSE", "VS-Code-Red-LICENSE",
)
# What the app needs of the vendored KaTeX (#317; `add_katex`): fonts are checked by the Swift tests.
KATEX_FILES = ("katex.min.js", "katex.min.css", "LICENSE", "fonts/KaTeX_Main-Regular.woff2")


def run(*args, capture=False, check=True, env=None):
    return subprocess.run([str(a) for a in args], cwd=ROOT, check=check, env=env,
                          text=True, stdout=subprocess.PIPE if capture else None,
                          stderr=subprocess.PIPE if capture else None)


@contextmanager
def timed(stage):
    """Prints how long a stage took, for finding what makes a release slow."""
    started = time.monotonic()
    try:
        yield
    finally:
        print(f"[{time.monotonic() - started:6.1f} s] {stage}", flush=True)


def output(*args, env=None):
    return run(*args, capture=True, env=env).stdout.strip()


def fail(message):
    raise RuntimeError(message)


def versions():
    version = (ROOT / "VERSION").read_text().strip()
    build = (ROOT / "BUILD_NUMBER").read_text().strip()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) or not re.fullmatch(r"[1-9][0-9]*", build):
        fail("VERSION must be x.y.z and BUILD_NUMBER a positive integer")
    return version, build


def identity():
    identities = re.findall(r'([A-Fa-f0-9]{40}) "(Developer ID Application:[^"\n]+)"',
                            output("security", "find-identity", "-v", "-p", "codesigning"))
    candidates = [(key, name) for key, name in identities if name.endswith(f"({TEAM})")]
    requested = os.environ.get("YMUX_SIGNING_IDENTITY")
    if requested:
        candidates = [(key, name) for key, name in candidates if requested in (key, name)]
    if len(candidates) != 1:
        fail(f"Need one valid Developer ID Application identity for team {TEAM}; set YMUX_SIGNING_IDENTITY if ambiguous. Ad-hoc signing is not supported.")
    return candidates[0][0]


def verify(app, bundle_id, *, notarized=False):
    run("codesign", "--verify", "--deep", "--strict", app)
    details = run("codesign", "-dvv", app, capture=True).stderr
    for field, value in [("Identifier", bundle_id), ("TeamIdentifier", TEAM)]:
        if f"{field}={value}\n" not in details:
            fail(f"Wrong {field} for {app}")
    if "Signature=adhoc" in details:
        fail("Refusing an ad-hoc signature")
    if notarized:
        run("xcrun", "stapler", "validate", app)
        run("spctl", "--assess", "--type", "execute", "--verbose=2", app)


def designated_requirement(app):
    result = run("codesign", "-d", "-r-", app, capture=True)
    lines = (result.stdout + "\n" + result.stderr).splitlines()
    requirements = [line.strip() for line in lines if line.startswith("designated => ")]
    if len(requirements) != 1:
        fail(f"Cannot determine designated requirement for {app}")
    return requirements[0]


def add_icon(app, dev):
    """Bundle both choices; Paper is the default. Dev/Preview use orange variants."""
    resources = app / "Contents/Resources"
    resources.mkdir(parents=True, exist_ok=True)
    suffix = "-Dev" if dev else ""
    for design in ("Paper", "Monogram"):
        shutil.copy2(ROOT / "Assets" / f"AppIcon-{design}{suffix}.icns", resources / f"AppIcon-{design}.icns")
    shutil.copy2(resources / "AppIcon-Paper.icns", resources / "AppIcon.icns")


def add_katex(app):
    """KaTeX for math in Markdown pages (#317): Resources/KaTeX as Contents/Resources/KaTeX (the app
    reads it there; no SwiftPM resources), its license also under Licenses. Its README stays behind."""
    source, resources = ROOT / "Resources/KaTeX", app / "Contents/Resources"
    for name in KATEX_FILES:
        if not (source / name).is_file():
            fail(f"Missing {source / name}")
    shutil.copytree(source, resources / "KaTeX", ignore=shutil.ignore_patterns("README.md", ".*"))
    shutil.copy2(source / "LICENSE", resources / "Licenses/KaTeX-LICENSE")


def phone_requested(no_phone=False):
    """Builds have phone access unless --no-phone or YMUX_NO_PHONE=1 leaves it out (#310)."""
    return not no_phone and os.environ.get("YMUX_NO_PHONE", "") in ("", "0")


def swift_variant(phone):
    """The environment for a build with or without phone access (Package.swift)."""
    env = {k: v for k, v in os.environ.items() if k != "YMUX_NO_PHONE"}
    return env if phone else dict(env, YMUX_NO_PHONE="1")


def swift_build(phone, dev=False):
    """Builds the ymux executable and returns its path. Only what changed since the last build compiles."""
    options = ["-c", "debug"] if dev else ["-c", "release", "--scratch-path", RELEASE_SCRATCH]
    env = swift_variant(phone)
    run("swift", "build", *options, "--product", "ymux", env=env)
    return Path(output("swift", "build", *options, "--show-bin-path", env=env)) / "ymux"


def compile_release():
    """Compiles both release variants, unsigned and unpackaged, for a later `build_app` to pick up.

    The version isn't compiled in (Info.plist has it), so this still holds after the "Prepare
    release" commit. The full app is last: a release builds it first.
    """
    for phone in (False, True):
        check_variant(swift_build(phone), phone)


def check_variant(binary, phone):
    """Fails unless the built executable has phone access exactly when it should."""
    linked = PHONE_MODULE in Path(binary).read_bytes()
    if linked != phone:
        fail(f"{binary} {'has' if linked else 'lacks'} the phone module ({PHONE_MODULE.decode()}), but it was built {'with' if phone else 'without'} phone access")


def macho_uuid(path):
    match = re.match(f"UUID: ({MACHO_UUID}) ", output("xcrun", "dwarfdump", "--uuid", path))
    if not match:
        fail(f"Missing Mach-O UUID for {path}")
    return match.group(1)


def strip_release(binary, staging, archive):
    """Keep a flat dSYM by crash-report UUID, then strip only the copy going into the signed app."""
    # Use dsymutil’s flat-file suffix. atos treats .dSYM as a bundle directory.
    symbols = staging / "ymux.dwarf"
    run("xcrun", "dsymutil", "--flat", binary, "-o", symbols)
    uuid = macho_uuid(binary)
    if macho_uuid(symbols) != uuid:
        fail(f"Debug symbols do not match {binary}")
    archive.mkdir(exist_ok=True)
    saved = archive / f"{uuid}.dwarf"
    symbols.replace(saved)
    print(f"Saved debug symbols in {saved}", flush=True)

    run("xcrun", "strip", "-x", binary)
    if macho_uuid(binary) != uuid:
        fail(f"Stripping changed the Mach-O UUID of {binary}")
    # Breakpad looks up this callback with dlsym when a child crashes (#196).
    exports = output("xcrun", "nm", "-m", "-gU", binary)
    if not any(line.endswith(" (__TEXT,__text) external _catch_exception_raise") for line in exports.splitlines()):
        fail(f"{binary} must export _catch_exception_raise")

    # Like ymuxd-debug, keep the newest ten builds, here per variant.
    previous = (f for f in archive.glob("*.dwarf") if f != saved and re.fullmatch(MACHO_UUID, f.stem) and f.is_file())
    for old in sorted(previous, key=lambda f: f.stat().st_mtime_ns, reverse=True)[9:]:
        old.unlink()


def build_app(dev=False, preview=False, phone=True):
    dev = dev or preview
    signing = identity()  # Fail before doing an unsigned build.
    version, build = versions()
    run(ROOT / "scripts/prepare-ghostty.sh")
    binary = swift_build(phone, dev)
    name, bundle_id = ("ymux Preview", PREVIEW_ID) if preview else ("ymux Dev", DEV_ID) if dev else ("ymux", RELEASE_ID)
    # Same name and identity either way, so it replaces the other variant and keeps its data and privacy grants.
    target = ROOT / "dist" / ("" if phone else "nophone") / (name + ".app")
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".ymux-build-", dir=target.parent) as temp:
        app = Path(temp) / (name + ".app")
        (app / "Contents/MacOS").mkdir(parents=True)
        executable = app / "Contents/MacOS/ymux"
        shutil.copy2(binary, executable)
        if not dev:
            strip_release(executable, Path(temp), target.parent / "ymux-debug")
        check_variant(executable, phone)
        commit = output("git", "rev-parse", "--short=12", "HEAD")
        if output("git", "status", "--porcelain"):
            commit += "-dirty"
        info = dict(CFBundleName=name, CFBundleDisplayName=name, CFBundleIdentifier=bundle_id,
                    CFBundleExecutable="ymux", CFBundlePackageType="APPL",
                    CFBundleShortVersionString=version, CFBundleVersion=build,
                    LSMinimumSystemVersion="14.0", NSHighResolutionCapable=True,
                    CFBundleIconFile="AppIcon",
                    NSDocumentsFolderUsageDescription="ymux reads your selected Obsidian project folders to organize coding sessions.",
                    YmuxDataDirectory=DATA_DIRECTORIES[bundle_id],
                    YmuxChannel="preview" if preview else "development" if dev else "release", YmuxCommit=commit)
        # Only the installed release should claim links from other apps. Dev and
        # preview builds must never redirect them to separate workspaces.
        if not dev and not preview:
            info["CFBundleURLTypes"] = [dict(CFBundleURLName=bundle_id + ".goal", CFBundleURLSchemes=["ymux"], CFBundleTypeRole="Viewer")]
        if not phone:
            info["YmuxVariant"] = NOPHONE_VARIANT
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        licenses = app / "Contents/Resources/Licenses"
        licenses.mkdir(parents=True)
        shutil.copy2(ROOT / "ThirdParty/Ghostty-LICENSE", licenses)
        shutil.copy2(ROOT / "ThirdParty/highlight.js-LICENSE", licenses)
        for name in THEME_LICENSES:
            shutil.copy2(ROOT / "ThirdParty" / name, licenses)
        add_katex(app)
        add_icon(app, dev)
        flags = ["--options", "runtime", "--timestamp=none" if dev else "--timestamp"]
        run("codesign", "--force", "--sign", signing, *flags, app)
        verify(app, bundle_id)
        replace_app(app, target, bundle_id)
    print(f"Built {target}" + ("" if phone else " without phone access"), flush=True)
    return target


def replaced_root(bundle_id):
    """Where replaced bundles wait for their process to exit; the app prunes it at launch too."""
    return Path.home() / "Library/Application Support" / DATA_DIRECTORIES[bundle_id] / "replaced-bundles"


def running_executables():
    """Current executable paths of all visible processes. A renamed bundle's process reports its new path."""
    libproc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    count = libproc.proc_listallpids(None, 0)
    pids = (ctypes.c_int * (count + 256))()
    count = libproc.proc_listallpids(pids, ctypes.sizeof(pids))
    if count <= 0:
        fail("Cannot list running processes")
    paths, buffer = set(), ctypes.create_string_buffer(4096)
    for pid in pids[:count]:
        if pid > 0 and libproc.proc_pidpath(pid, buffer, len(buffer)) > 0:
            paths.add(os.fsdecode(buffer.value))
    return paths


def prune_replaced(root, executables=None):
    """Delete replaced bundles that no running process executes from."""
    root = Path(root)
    if not root.is_dir():
        return
    executables = running_executables() if executables is None else executables
    for entry in root.iterdir():
        prefix = str(entry.resolve()) + "/"
        if entry.is_dir() and not any(path.startswith(prefix) for path in executables):
            shutil.rmtree(entry)


def replace_app(source, target, bundle_id, *, notarized=False, replaced=None):
    """Stage and verify before replacing; restore the previous bundle on failure.

    A running process keeps the old bundle's path. Deleting it makes TCC unable to
    identify the app, which then denies Documents access to everything it hosts, so
    the old bundle is kept under `replaced` until no process runs from it.
    """
    target = Path(target)
    replaced = Path(replaced) if replaced else replaced_root(bundle_id)
    if target.is_symlink():
        fail(f"Refusing symlink install target: {target}")
    target.parent.mkdir(parents=True, exist_ok=True)
    verify(source, bundle_id, notarized=notarized)
    if target.exists():
        old_info = plistlib.loads((target / "Contents/Info.plist").read_bytes())
        if old_info.get("CFBundleIdentifier") != bundle_id:
            fail(f"Refusing to replace unrelated app {target}")
        old_signature = run("codesign", "-dvv", target, capture=True, check=False).stderr
        if "Signature=adhoc" not in old_signature:
            verify(target, bundle_id)
            if designated_requirement(source) != designated_requirement(target):
                fail("Designated requirement changed; refusing silent privacy-identity migration")
    prune_replaced(replaced)
    with tempfile.TemporaryDirectory(prefix=".ymux-install-", dir=target.parent) as temp:
        staged = Path(temp) / target.name
        run("ditto", source, staged)
        verify(staged, bundle_id, notarized=notarized)
        backup = None
        if target.exists():
            replaced.mkdir(parents=True, exist_ok=True)
            # Renaming keeps a running process's executable reachable; it needs the same volume.
            backup = Path(tempfile.mkdtemp(prefix=f"build{old_info.get('CFBundleVersion', 'unknown')}-", dir=replaced)) / target.name
            try:
                target.rename(backup)
            except OSError as error:
                backup.parent.rmdir()
                fail(f"Cannot move {target} aside to {replaced}: {error}")
        try:
            staged.rename(target)
            verify(target, bundle_id, notarized=notarized)
        except BaseException:
            if target.exists():
                shutil.rmtree(target)
            if backup:
                backup.rename(target)
                backup.parent.rmdir()
            raise
    prune_replaced(replaced)  # Removes the old bundle now unless its app is still running.
    if backup and backup.exists():
        print(f"Kept the running app's previous bundle at {backup.parent}; restart to use the new version, and the next launch or install removes it.", flush=True)
    # Never signal/relaunch a production process during installation.
    print(f"Installed {target}", flush=True)


def install_preview():
    app = build_app(preview=True)
    target = Path.home() / "Applications/ymux Preview.app"
    replace_app(app, target, PREVIEW_ID)
    return target


def install(source=None, dev=False, phone=True):
    app = Path(source).resolve() if source else build_app(dev, phone=phone)
    target = Path.home() / "Applications/ymux Dev.app" if dev else Path("/Applications/ymux.app")
    replace_app(app, target, DEV_ID if dev else RELEASE_ID)
    return target


def verified_folder():
    return ROOT / "dist/verified"


class Background:
    """A command that runs while others do, with its output in a file, shown only if it fails."""

    def __init__(self, name, *args):
        folder = ROOT / "dist/logs"
        folder.mkdir(parents=True, exist_ok=True)
        self.name, self.log, self.started = name, folder / f"{name}.log", time.monotonic()
        with self.log.open("wb") as log:
            # Its own process group, so `stop` reaches the compilers it starts.
            self.process = subprocess.Popen([str(a) for a in args], cwd=ROOT, stdin=subprocess.DEVNULL, stdout=log,
                                            stderr=subprocess.STDOUT, start_new_session=True)

    def finish(self):
        waited = time.monotonic()
        code = self.process.wait()
        now = time.monotonic()
        print(f"[{now - self.started:6.1f} s] {self.name}, in the background (waited {now - waited:.1f} s for it)", flush=True)
        if code != 0:
            print(self.log.read_text(errors="replace")[-6000:], file=sys.stderr)
            fail(f"{self.name} failed; its output is in {self.log}")

    def stop(self):
        if self.process.poll() is None:
            os.killpg(self.process.pid, signal.SIGTERM)
            self.process.wait()


def release_compiles():
    """Starts compiling what a release publishes, which mostly keeps one core busy for minutes."""
    jobs = [Background("compile-apps", sys.executable, ROOT / "scripts/distribute.py", "compile")]
    if docker_running():
        jobs.append(Background("compile-ymuxd", ROOT / "scripts/build-ymuxd-linux.sh", "--compile-only"))
    else:
        print("Docker isn't running, so ymuxd for Linux isn't compiled ahead; the release will do it.", flush=True)
    return jobs


def test_suites(serial=False, linux=False, record=None):
    env = swift_variant(True)
    with timed("Mac tests"):
        if serial:
            run("swift", "test", env=env)
        else:
            run(sys.executable, ROOT / "scripts/run-tests.py", *(["--record", record] if record else []), env=env)
    # The app and the probe must still build without phone access (#310); a release publishes that too.
    with timed("debug build without phone access"):
        run("swift", "build", env=swift_variant(False))
    with timed("script tests"):
        run(sys.executable, "-m", "unittest", "discover", "-b", "-s", "scripts/tests")
    if linux:
        with timed("Linux tests"):
            run(ROOT / "scripts/linux-test.sh", "--parallel")


def verify_tests(serial=False, linux=False, compiles=True):
    """Runs the test suites on a clean checkout and records the commit they passed on.

    A release of that commit, or of a commit after it that changes only VERSION_FILES (the
    "Prepare release" commit), then skips running the same suites again (#299). Meanwhile it
    compiles that release, which then has only to package, sign and publish it.
    """
    if output("git", "status", "--porcelain"):
        fail("Verify needs a clean checkout: the record names a commit")
    if linux and not docker_running():
        fail("The Linux tests need Docker, which isn't running (open -a Docker)")
    commit = output("git", "rev-parse", "HEAD")
    started = time.time()
    run(ROOT / "scripts/prepare-ghostty.sh")
    jobs = release_compiles() if compiles else []
    try:
        with tempfile.TemporaryDirectory(prefix="ymux-verify-") as temp:
            report = Path(temp) / "tests.json"
            test_suites(serial, linux, report)
            alone = json.loads(report.read_text())["alone"] if report.exists() else []
        for job in jobs:
            job.finish()
    finally:
        for job in jobs:
            job.stop()
    if output("git", "status", "--porcelain") or output("git", "rev-parse", "HEAD") != commit:
        fail("The checkout changed while the tests ran; not recording them")
    folder = verified_folder()
    folder.mkdir(parents=True, exist_ok=True)
    record = {"commit": commit, "verified": time.time(), "seconds": round(time.time() - started), "parallel": not serial, "linux": linux, "alone": alone}
    (folder / f"{commit}.json").write_text(json.dumps(record) + "\n")
    print(f"Tests passed on {commit[:12]} in {record['seconds']} s; a release of it (or of a version-only commit after it) won't run them again.")
    return record


def verified_record(commit):
    """The test record that covers `commit`: its own, or one of an ancestor followed only by VERSION_FILES changes."""
    folder = verified_folder()
    if not folder.is_dir():
        return None
    for path in sorted(folder.glob("*.json"), key=lambda p: p.stat().st_mtime, reverse=True):
        try:
            record = json.loads(path.read_text())
        except (OSError, ValueError):
            continue
        tested = record.get("commit") if isinstance(record, dict) else None
        if not isinstance(tested, str) or not re.fullmatch(r"[0-9a-f]{40}", tested) or path.stem != tested:
            continue
        if tested == commit:
            return record
        if run("git", "merge-base", "--is-ancestor", tested, commit, capture=True, check=False).returncode != 0:
            continue
        changed = set(output("git", "diff", "--name-only", tested, commit).splitlines())
        if changed <= VERSION_FILES:
            return record
    return None


def release_notes(version):
    text = (ROOT / "CHANGELOG.md").read_text()
    match = re.search(r"^## " + re.escape(version) + r"\s*\n(.*?)(?=^## |\Z)", text, re.M | re.S)
    if not match or not match.group(1).strip():
        fail(f"Add substantive CHANGELOG.md notes for {version} before release")
    return match.group(1).strip()


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


STATE_LOCK = threading.Lock()


def save_state(path, state):
    with STATE_LOCK:  # The parts of a release that run at once share one state.
        temp = path.with_suffix(".tmp")
        temp.write_text(json.dumps(dict(state), indent=2) + "\n")
        temp.replace(path)


def notary_args():
    """`--keychain-profile`, plus `--keychain` when NOTARY_KEYCHAIN holds the profile.

    `security` only looks the item up by its account, which names the profile (its service
    depends on the kind of credential, such as `appSpecificPassword`); it never prints the secret."""
    found = NOTARY_KEYCHAIN.exists() and run(
        "security", "find-generic-password",
        "-a", f"com.apple.gke.notary.tool.saved-creds.{PROFILE}", NOTARY_KEYCHAIN,
        capture=True, check=False).returncode == 0
    return ["--keychain-profile", PROFILE] + (["--keychain", NOTARY_KEYCHAIN] if found else [])


def screen_locked():
    """Whether the console session's screen is locked (ioreg's IOConsoleUsers)."""
    try:
        root = plistlib.loads(output("ioreg", "-n", "Root", "-d1", "-a").encode())
    except (subprocess.CalledProcessError, OSError, plistlib.InvalidFileException, ValueError):
        return False
    roots = root if isinstance(root, list) else [root]
    return any(user.get("CGSSessionScreenIsLocked") is True
               for entry in roots for user in (entry.get("IOConsoleUsers") or []))


def notarytool(*args):
    """Runs `xcrun notarytool` with the profile; explains the error a locked screen gives."""
    try:
        return json.loads(output("xcrun", "notarytool", *args, *notary_args(), "--output-format", "json"))
    except subprocess.CalledProcessError as error:
        if "No Keychain password item found" in ((error.stderr or "") + (error.stdout or "")):
            store = (f"xcrun notarytool store-credentials {PROFILE} --apple-id <Apple ID> --team-id {TEAM} --keychain {NOTARY_KEYCHAIN}")
            if screen_locked():
                fail(f"notarytool can't read the notary profile {PROFILE} while the screen is locked. Unlock the Mac and rerun "
                     f"the same release command (nothing was submitted twice). To release with the screen locked, store the profile "
                     f"in the login keychain file, which this script then uses: {store}")
            fail(f"notarytool can't find the notary profile {PROFILE}. Store it (the login keychain file also works with the screen locked): {store}")
        raise


def submit(app, zip_path, state_path, state, key="submission"):
    """Sends `app` to Apple once; its submission ID is kept in `state[key]`, so a resumed release waits for it."""
    if key in state:
        return
    run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, zip_path)
    result = notarytool("submit", zip_path)
    state[key] = result["id"]
    save_state(state_path, state)


def notarize(app, zip_path, state_path, state, timeout, key="submission"):
    submit(app, zip_path, state_path, state, key)
    deadline = time.monotonic() + timeout
    while True:
        result = notarytool("info", state[key])
        status = result["status"]
        print(f"Notarization {state[key]}: {status}", flush=True)
        if status == "Accepted":
            run("xcrun", "stapler", "staple", app)
            verify(app, RELEASE_ID, notarized=True)
            return
        if status != "In Progress":
            fail(f"Apple returned {status}; inspect notarytool log for submission {state[key]}. Nothing published.")
        if time.monotonic() >= deadline:
            fail("Apple is still processing. Rerun the same release command to resume this submission; nothing published.")
        time.sleep(min(5, max(0, deadline - time.monotonic())))


def docker_running():
    try:
        return run("docker", "info", capture=True, check=False).returncode == 0
    except OSError:  # No docker command.
        return False


def require_docker():
    if not docker_running():
        fail("Docker isn't running; a release builds and checks ymuxd for Linux with it. Start Docker Desktop (open -a Docker) and rerun. Nothing published.")


def build_ymuxd():
    """Builds the static Linux ymuxd and returns its path (docs/ymuxd.md, "Build")."""
    run(ROOT / "scripts/build-ymuxd-linux.sh")
    return ROOT / "dist" / YMUXD_ASSET


def ymuxd_version(binary):
    """What `ymuxd version` prints, run in a throwaway Linux x86_64 container."""
    return output("docker", "run", "--rm", "--platform", "linux/amd64", "--network", "none",
                  "--volume", f"{Path(binary).resolve()}:/ymuxd:ro", YMUXD_CHECK_IMAGE, "/ymuxd", "version")


def stage_ymuxd(work, state_path, state, version, commit):
    """Builds ymuxd into the release directory once, then checks it is unchanged and reports this release.

    Runs while the app is built and must succeed before anything goes to Apple; a missing
    Docker stops the release before either. A resumed release reuses the staged binary.
    """
    require_docker()
    binary = work / YMUXD_ASSET
    if not binary.exists():
        built = build_ymuxd()
        state["ymuxd_sha256"] = digest(built)
        save_state(state_path, state)
        part = binary.with_name(binary.name + ".part")
        shutil.copy2(built, part)
        part.replace(binary)
    if digest(binary) != state.get("ymuxd_sha256"):
        fail("Staged ymuxd changed after preparation")
    reported = ymuxd_version(binary)
    # The build embeds VERSION and the short commit, with "+changes" for uncommitted changes.
    match = re.fullmatch(r"ymuxd (\S+) \(([0-9a-f]{7,40})\)", reported)
    if not match or match.group(1) != version or not commit.startswith(match.group(2)):
        fail(f"Staged ymuxd reports {reported!r}, expected version {version} at commit {commit[:12]}")
    return binary


@contextmanager
def release_lock():
    lock = ROOT / "dist/.release.lock"
    lock.parent.mkdir(parents=True, exist_ok=True)
    try:
        lock.mkdir()
    except FileExistsError:
        fail(f"Release lock exists: {lock}. Check its owner before removing a stale lock.")
    try:
        (lock / "owner.json").write_text(json.dumps({"pid": os.getpid(), "started": time.time()}))
        yield
    finally:
        shutil.rmtree(lock)


# The apps a release publishes (#310): (phone access, staged path, state key prefix, asset).
# The first is the full app, which `release` installs on this Mac.
RELEASE_APPS = [(True, "ymux.app", "", FULL_ASSET), (False, "nophone/ymux.app", "nophone_", APP_ASSET)]


def release(tag, timeout):
    if platform.machine() != "arm64":
        fail("The current release target is Apple Silicon (arm64)")
    version, build = versions()
    if tag != "v" + version:
        fail(f"Tag must match VERSION: v{version}")
    if output("git", "status", "--porcelain"):
        fail("Commit all changes before releasing")
    if output("git", "branch", "--show-current") != "main":
        fail("Release from main")
    run("git", "fetch", "origin", "main", "--tags")
    commit = output("git", "rev-parse", "HEAD")
    if commit != output("git", "rev-parse", "origin/main"):
        fail("Push main and verify it matches origin/main before releasing")
    metadata = json.loads(output("gh", "repo", "view", REPO, "--json", "isPrivate,nameWithOwner"))
    if not metadata["isPrivate"] or metadata["nameWithOwner"] != REPO:
        fail("Expected the private yixunx/ymux repository")
    notes = release_notes(version)
    existing = run("gh", "release", "view", tag, "--repo", REPO, "--json", "isDraft", capture=True, check=False)
    if existing.returncode == 0 and not json.loads(existing.stdout)["isDraft"]:
        fail(f"Release {tag} is already published; never overwrite its assets")
    local_tag = run("git", "rev-parse", "--verify", f"refs/tags/{tag}^{{commit}}", capture=True, check=False)
    if local_tag.returncode == 0 and local_tag.stdout.strip() != commit:
        fail("Existing tag points to a different commit")
    work = ROOT / "dist/releases" / tag
    work.mkdir(parents=True, exist_ok=True)
    state_path = work / "state.json"
    state = json.loads(state_path.read_text()) if state_path.exists() else {"commit": commit, "version": version, "build": build}
    if state["commit"] != commit:
        fail("Release staging belongs to a different commit; use a new version")
    require_docker()
    with ThreadPoolExecutor(max_workers=len(RELEASE_APPS)) as pool:
        # ymuxd compiles in Docker while the apps compile here.
        linux = pool.submit(stage_ymuxd, work, state_path, state, version, commit)
        with timed("both apps, built, signed and checked"):
            stage_apps(work, state_path, state, version, build, commit)
        with timed("ymuxd, after the apps"):
            ymuxd = linux.result()
        # Everything is built and checked before Apple sees any of it (#310). Apple then
        # processes the two submissions at the same time; each is waited for and stapled.
        with timed("submitting both apps to Apple"):
            for sent in [pool.submit(submit, work / path, work / f"{key}notary.zip", state_path, state, key + "submission") for _, path, key, _ in RELEASE_APPS]:
                sent.result()
    finish_release(tag, timeout, work, state_path, state, ymuxd, commit, version, build, notes, existing, local_tag)


def stage_apps(work, state_path, state, version, build, commit):
    """Builds both apps into the release directory once, and checks that they are this release's."""
    tested = False
    for phone, path, key, _ in RELEASE_APPS:
        app = work / path
        if not app.exists():
            if key + "submission" in state:
                fail("Submitted app is missing; do not silently rebuild and reuse its notarization")
            if not tested:
                record = verified_record(commit)
                if record:
                    print(f"Tests passed on {record['commit'][:12]} (scripts/verify.sh) and only version files changed since; not running them again.")
                else:
                    test_suites()
                tested = True
            source = build_app(phone=phone)
            app.parent.mkdir(parents=True, exist_ok=True)
            run("ditto", source, app)
            state[key + "binary_sha256"] = digest(app / "Contents/MacOS/ymux")
            save_state(state_path, state)
        verify(app, RELEASE_ID)
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        if (info["CFBundleShortVersionString"] != version or info["CFBundleVersion"] != build or info["YmuxCommit"] != commit[:12]
                or info.get("YmuxVariant") != (None if phone else NOPHONE_VARIANT)):
            fail("Staged app metadata does not match the release commit")
        if digest(app / "Contents/MacOS/ymux") != state[key + "binary_sha256"]:
            fail("Staged executable changed after preparation")
        check_variant(app / "Contents/MacOS/ymux", phone)


def finish_release(tag, timeout, work, state_path, state, ymuxd, commit, version, build, notes, existing, local_tag):
    """Waits for Apple, staples, uploads a draft, checks what GitHub serves, publishes it and installs the full app."""
    archives = {}
    for _, path, key, asset in RELEASE_APPS:
        with timed(f"Apple's answer for {path}"):
            notarize(work / path, work / f"{key}notary.zip", state_path, state, timeout, key + "submission")
        archives[asset] = work / asset
        run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", work / path, archives[asset])
    app = work / RELEASE_APPS[0][1]
    if digest(ymuxd) != state["ymuxd_sha256"]:
        fail("Staged ymuxd changed after preparation")
    checksum = work / "SHA256SUMS"
    checksum.write_text(f"{digest(archives[APP_ASSET])}  {APP_ASSET}\n{state['ymuxd_sha256']}  {ymuxd.name}\n"
                        f"{digest(archives[FULL_ASSET])}  {FULL_ASSET}\n")
    notes_file = work / "release-notes.md"
    notes_file.write_text(notes + f"\n\nApple Silicon, macOS 14+. Developer ID signed, notarized, and stapled.\n\n`{APP_ASSET}`: ymux without phone access, for a Mac that doesn't pair with the iPhone app. `{FULL_ASSET}`: the full app, with Settings → Phone for the iPhone app. Both are `ymux.app` and replace each other in place (docs/development.md, \"Builds without phone access\").\n\n`{ymuxd.name}`: ymuxd, the Linux server (static, x86_64; docs/ymuxd.md).\n\nVersion {version}, build {build}, commit `{commit}`.\nNotarization submissions: `{state['nophone_submission']}`, `{state['submission']}` (full).\n")
    if local_tag.returncode != 0:
        run("git", "tag", "-a", tag, "-m", f"ymux {tag}")
    run("git", "push", "origin", f"refs/tags/{tag}")
    remote = output("git", "ls-remote", "origin", f"refs/tags/{tag}^{{}}", f"refs/tags/{tag}")
    if not any(line.split()[0] == commit for line in remote.splitlines()):
        fail("Remote tag does not resolve to the release commit")
    if existing.returncode != 0:
        run("gh", "release", "create", tag, "--repo", REPO, "--verify-tag", "--draft", "--title", f"ymux {tag}", "--notes-file", notes_file)
    # Recheck immediately before uploading; published assets are immutable.
    if not json.loads(output("gh", "release", "view", tag, "--repo", REPO, "--json", "isDraft"))["isDraft"]:
        fail("Release was published while preparing assets; refusing overwrite")
    with timed("upload"):
        run("gh", "release", "upload", tag, *archives.values(), checksum, ymuxd, "--repo", REPO, "--clobber")
    run("gh", "release", "edit", tag, "--repo", REPO, "--notes-file", notes_file)
    with tempfile.TemporaryDirectory(prefix="ymux-release-audit-") as temp:
        audit = Path(temp)
        patterns = [arg for a in archives.values() for arg in ("--pattern", a.name)]
        with timed("download for checking"):
            run("gh", "release", "download", tag, "--repo", REPO, "--dir", audit, *patterns, "--pattern", checksum.name, "--pattern", ymuxd.name)
        if (any(digest(audit / a.name) != digest(a) for a in archives.values()) or (audit / checksum.name).read_bytes() != checksum.read_bytes()
                or digest(audit / ymuxd.name) != state["ymuxd_sha256"]):
            fail("Downloaded GitHub assets differ from the verified build")
        for a in archives.values():
            run("ditto", "-x", "-k", audit / a.name, audit / a.stem)
            verify(audit / a.stem / "ymux.app", RELEASE_ID, notarized=True)
    run("gh", "release", "edit", tag, "--repo", REPO, "--draft=false", "--latest")
    published = json.loads(output("gh", "release", "view", tag, "--repo", REPO, "--json", "url,isDraft,assets"))
    if published["isDraft"] or {a["name"] for a in published["assets"]} != {*archives, checksum.name, ymuxd.name}:
        fail("Published release metadata failed verification")
    state["published"] = published["url"]
    save_state(state_path, state)
    with timed("install"):
        install(app)
        verify(Path("/Applications/ymux.app"), RELEASE_ID, notarized=True)
    print(published["url"], flush=True)


def bump(value):
    version, build = versions()
    parts = list(map(int, version.split(".")))
    if value in ("major", "minor", "patch"):
        index = ("major", "minor", "patch").index(value)
        parts[index] += 1
        for i in range(index + 1, 3):
            parts[i] = 0
        value = ".".join(map(str, parts))
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", value) or tuple(map(int, value.split("."))) <= tuple(map(int, version.split("."))):
        fail("New version must be x.y.z and greater than the current version")
    (ROOT / "VERSION").write_text(value + "\n")
    (ROOT / "BUILD_NUMBER").write_text(str(int(build) + 1) + "\n")
    print(f"Version {value}, build {int(build) + 1}. Add CHANGELOG.md notes, commit and push before release.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    no_phone = dict(action="store_true", help="leave out phone access (#310); YMUX_NO_PHONE=1 does the same")
    p = sub.add_parser("build"); p.add_argument("--dev", action="store_true"); p.add_argument("--no-phone", **no_phone)
    p = sub.add_parser("dev")
    p.add_argument("--launch", action="store_true")
    p.add_argument("--background", action="store_true", help="launch Dev without taking keyboard focus (requires --launch)")
    p.add_argument("--no-phone", **no_phone)
    p = sub.add_parser("preview")
    p = sub.add_parser("install"); p.add_argument("--app", type=Path)
    p = sub.add_parser("release"); p.add_argument("tag"); p.add_argument("--notarization-timeout", type=int, default=900)
    p = sub.add_parser("bump"); p.add_argument("version", nargs="?", default="minor")
    p = sub.add_parser("compile", help="compile both release apps without packaging them; `verify` runs it in the background")
    p = sub.add_parser("verify")
    p.add_argument("--serial", action="store_true", help="run `swift test`, one test after another, instead of scripts/run-tests.py")
    p.add_argument("--parallel", action="store_true", help="the default; kept for old commands")
    p.add_argument("--linux", action="store_true", help="also run scripts/linux-test.sh --parallel (for core and protocol changes)")
    p.add_argument("--tests-only", action="store_true", help="don't compile the release meanwhile")
    args = parser.parse_args()
    if args.command == "build":
        build_app(args.dev, phone=phone_requested(args.no_phone))
    elif args.command == "dev":
        if args.background and not args.launch:
            parser.error("--background requires --launch")
        target = install(dev=True, phone=phone_requested(args.no_phone))
        print("Development data: ~/Library/Application Support/ymux-dev")
        if args.launch:
            # Opening an already running app does not reload its binary. Fail clearly.
            running = output("ps", "-axo", "comm=")
            if str(target / "Contents/MacOS/ymux") in (line.strip() for line in running.splitlines()):
                fail("ymux Dev is still running. Quit it normally, then rerun --launch to use the new build.")
            if args.background:
                options = ["-g", "--env", "YMUX_STAY_BEHIND=1"]
                if data_dir := os.environ.get("YMUX_DATA_DIR"):
                    options += ["--env", f"YMUX_DATA_DIR={data_dir}"]
                run("open", *options, target)
            else:
                run("open", target)
    elif args.command == "preview":
        install_preview()
        print("Preview data: ~/Library/Application Support/ymux-preview")
    elif args.command == "install":
        install(args.app)  # A local build installs the full app, with phone access.
    elif args.command == "release":
        if args.notarization_timeout <= 0:
            fail("Notarization timeout must be positive")
        with release_lock(), timed("release"):
            release(args.tag, args.notarization_timeout)
    elif args.command == "compile":
        compile_release()
    elif args.command == "verify":
        if args.serial and args.parallel:
            parser.error("--serial and --parallel exclude each other")
        verify_tests(args.serial, args.linux, compiles=not args.tests_only)
    else:
        bump(args.version)


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, subprocess.CalledProcessError, OSError, ValueError, KeyError) as error:
        print(f"error: {error}", file=sys.stderr)
        if isinstance(error, subprocess.CalledProcessError) and error.stderr:
            print(error.stderr, file=sys.stderr)
        sys.exit(1)
