#!/usr/bin/python3 -IS
"""devicectl for PlayTests: devices that are folders beside this file, and a log of what was asked.

<udid>/data is a device's data container, <udid>/app its app's install number (none: not installed), and
<udid>/pid a running client. calls.log has a line per call, ended.log one per finished call. hook-<n> is a
shell script run before the nth call since calls.log was emptied (something changing on the device
meanwhile). `short` is "<call> <last call> <what>": those listings succeed with files missing, `what` being
"none" (no list at all), "empty", or how the paths left out begin. `fault` is "<first> <last> <text>": those calls fail with that text. `strange` is
 what's wrong with the files copied to Documents/Data/, by themselves or in a folder, which succeed all the same, or that
"loses the delete list" sent, or its "lines" (an empty one arrives), or that a listing "doesn't list empty files" (several of
these: with ", " between them). `latency` is the least
seconds a call takes. `folder` is what goes wrong with a folder copied to a device: "nested" (it lands in the
destination under its own name), "lose <prefix>" and "cut <prefix>" (files so named don't arrive, or arrive a byte
short, with no error), "stop <n> <text>" (once: the copy fails with that text after n files, the next cut short), or
"clear [<text>]" (what the destination had is deleted first, and with a text the copy then fails with it).
`room` is how many bytes of Documents/ the device has room for: a copy past that leaves its file short and fails.
`kill` is "<when> <n> <call>": the companion (this process's parent) is killed at the nth such call, "before" it does
anything, "during" it (a folder's: after 4 files, the next its whole size but not its bytes), or "after" its answer.

A folder copied to a device is assumed to work as `devicectl device copy to --help` and seed.sh have it: its files
land in the destination, beside what's there, dates kept, ones of the same size and date skipped."""
import os, sys, time  # nothing more: json or shutil would nearly double a call's time, and there are thousands

start = time.time()
home = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[2:]  # after "devicectl"
options, words, sources, i = {}, [], [], 0
while i < len(args) and args[i] != "--":
    if args[i] in ("--recurse", "--console", "--terminate-existing", "--include-all-apps"):
        options[args[i]] = True
    elif args[i].startswith("--"):
        options[args[i]] = args[i + 1]
        i += 1
    else:
        words.append(args[i])
    i += 1


def read(name, default=""):
    try:
        with open(os.path.join(home, name)) as f:
            return f.read()
    except OSError:
        return default


def killing(when):
    """Whether `kill` is for now; the call it names is this one."""
    at, _, rest = read("kill").partition(" ")
    count, _, call = rest.partition(" ")
    if at != when or call != line:
        return False
    with open(os.path.join(home, "calls.log")) as f:
        return f.read().splitlines().count(line) == int(count)


def kill():
    os.remove(os.path.join(home, "kill"))
    os.kill(os.getppid(), 9)
    os._exit(1)


def finish(status, error=""):
    if killing("after"):
        kill()
    sys.stderr.write(error)
    sys.stderr.flush()  # os._exit doesn't, and an error without its text is never a dropped connection
    sys.stdout.flush()
    time.sleep(max(0, float(read("latency") or 0) - (time.time() - start)))
    with open(os.path.join(home, "ended.log"), "a") as f:
        f.write("\n")
    os._exit(status)


verb = " ".join(words[:3])
domain_prefix = "temp:" if options.get("--domain-type") == "temporary" else ""
what = {"device info files": domain_prefix + options.get("--subdirectory", "") + (" -r" if "--recurse" in options else ""),
        "device copy to": domain_prefix + (options.get("--destination") or ""),
        "device copy from": domain_prefix + (options.get("--source") or "")}.get(verb, "")
line = (verb.replace("device ", "", 1) + " " + (what or "")).strip()
with open(os.path.join(home, "calls.log"), "a+") as f:
    f.write(line + "\n")
    f.flush()
    f.seek(0)
    n = len(f.readlines())
if killing("before"):
    kill()
if os.path.exists(os.path.join(home, f"hook-{n}")):
    if os.system(f"cd '{home}' && /bin/sh hook-{n}"):
        finish(70, "ERROR: hook failed")
fault = read("fault").split(" ", 2)
if len(fault) == 3 and int(fault[0]) <= n <= int(fault[1]):
    finish(1, "ERROR: " + fault[2])

device = os.path.join(home, options.get("--device", ""))
data, app, pid = (os.path.join(device, x) for x in ("data", "app", "pid"))


def bundle():
    with open(app) as f:
        return f"file:///private/var/containers/Bundle/Application/{f.read().strip()}/Slashplayed.app/"


def text(value):
    """value as JSON: only what's answered here (no control characters)."""
    if isinstance(value, dict):
        return "{" + ",".join(text(k) + ":" + text(v) for k, v in value.items()) + "}"
    if isinstance(value, list):
        return "[" + ",".join(map(text, value)) + "]"
    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value) if isinstance(value, int) else '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def result(value):
    sys.stdout.write(value if isinstance(value, str) else text({"result": value}))


def strange(to, what):
    return what in read("strange").strip().split(", ") and to.startswith(os.path.join(data, "Documents/Data/"))


def same(source, to):
    """As devicectl: a destination of the same size and date is left as it is."""
    if not os.path.exists(to):
        return False
    s, t = os.stat(source), os.stat(to)
    if strange(to, "keeps a file an empty one is sent to") and s.st_size == 0:
        return True
    if strange(to, "skips the same size") and s.st_size == t.st_size:
        return True
    return (t.st_size, int(t.st_mtime)) == (s.st_size, int(s.st_mtime))


def remove_tree_contents(root):
    for dirpath, dirnames, filenames in os.walk(root, topdown=False):
        for name in filenames:
            os.remove(os.path.join(dirpath, name))
        for name in dirnames:
            os.rmdir(os.path.join(dirpath, name))


def copy_folder(source, to):
    """Copies a folder tree's files into `to`, keeping existing files beside them."""
    kind, _, what = read("folder").partition(" ")
    if kind == "nested":
        to = os.path.join(to, os.path.basename(source))
    try:
        os.makedirs(to, exist_ok=True)
    except OSError as e:
        finish(1, f"ERROR: {e}")
    if kind == "clear":
        remove_tree_contents(to)
        if what:
            finish(1, "ERROR: " + what)
    left, _, error = what.partition(" ") if kind in ("stop", "stop-corrupt") else ("", "", "")
    rel_files = []
    for dirpath, dirnames, filenames in os.walk(source):
        dirnames.sort()
        for fn in sorted(filenames):
            rel_files.append(os.path.relpath(os.path.join(dirpath, fn), source))
    for i, rel in enumerate(rel_files):
        a, b = os.path.join(source, rel), os.path.join(to, rel)
        parent = os.path.dirname(b)
        try:
            os.makedirs(parent, exist_ok=True)
        except OSError as e:
            finish(1, f"ERROR: {e}")
        if os.path.isdir(b):
            finish(1, "ERROR: Is a directory")
        if i == 4 and killing("during"):
            s = os.stat(a)
            with open(b, "wb") as g:
                g.write(bytes(s.st_size))
            kill()
        stopped = kind in ("stop", "stop-corrupt") and i == int(left)
        if stopped and kind == "stop-corrupt" or kind == "corrupt" and rel.startswith(what):
            s = os.stat(a)
            with open(b, "wb") as g:
                g.write(bytes(s.st_size))
            os.utime(b, ns=(s.st_atime_ns, s.st_mtime_ns))
        elif stopped or kind == "cut" and rel.startswith(what):
            with open(a, "rb") as f, open(b, "wb") as g:
                g.write(f.read()[:-1])
        elif not (kind == "lose" and rel.startswith(what)) and not same(a, b):
            copy(a, b)
        if stopped:
            os.remove(os.path.join(home, "folder"))
            finish(1, "ERROR: " + error)


def copy(source, to):
    """The file and its dates."""
    lost = read("strange").strip().partition("loses the delete list")
    if lost[1] and to.endswith("/spdelete.txt") and (not lost[2] or os.stat(source).st_size):
        return
    with open(source, "rb") as f:
        bytes_ = f.read()
    room = read("room")
    if room and to.startswith(data):
        used = sum(os.path.getsize(os.path.join(d, n)) for d, _, names in os.walk(os.path.join(data, "Documents"))
                   for n in names if os.path.join(d, n) != to)
        if used + len(bytes_) > int(room):
            with open(to, "wb") as f:
                f.write(bytes_[:max(0, int(room) - used)])
            finish(1, "ERROR: No space left on device")
    with open(to, "wb") as f:
        f.write(bytes_)
    s = os.stat(source)
    os.utime(to, ns=(s.st_atime_ns, s.st_mtime_ns))
    if strange(to, "stops halfway"):
        os.truncate(to, s.st_size // 2)
    if strange(to, "gives its own date"):
        os.utime(to)
    if strange(to, "gives an old date"):
        os.utime(to, (1000000000, 1000000000))


def domain_root():
    if options.get("--domain-type") == "temporary":
        temp_err = read("temp_error").strip()
        if temp_err:
            finish(1, "ERROR: " + temp_err)
        ident = options.get("--domain-identifier", "")
        if not ident or "/" in ident or ".." in ident:
            finish(1, "ERROR: Invalid temporary domain identifier")
        root = os.path.join(device, "temp", ident)
        os.makedirs(root, exist_ok=True)
        return root
    container()
    return data


def container():
    if not os.path.exists(app):
        finish(1, "ERROR: The specified file could not be transferred. (ContainerLookupErrorDomain error -1.)")


if verb.startswith("device ") and not os.path.exists(os.path.join(device, "device.json")):
    finish(1, "ERROR: The device isn't connected.")
if verb == "list devices":
    devices = [d for d in sorted(os.listdir(home)) if os.path.exists(os.path.join(home, d, "device.json"))]
    result('{"result":{"devices":[' + ",".join(read(d + "/device.json") for d in devices) + "]}}")
elif verb == "device info apps":
    apps = [{"bundleIdentifier": "com.apple.Preferences", "defaultApp": True, "removable": False}]
    if os.path.exists(app):
        apps.append({"bundleIdentifier": read("bundle-id"), "url": bundle()})
    result({"apps": apps})
elif verb == "device info processes":
    running = [{"executable": "file:///sbin/launchd", "processIdentifier": 1}]
    if os.path.exists(pid):
        running.append({"executable": bundle() + "slashplayed", "processIdentifier": 4321})
    result({"runningProcesses": running})
elif verb == "device info lockState":
    result({"passcodeRequired": False})
elif verb == "device info files":
    base = domain_root()
    sub = options.get("--subdirectory", "")
    root, files = (os.path.join(base, sub) if sub else base), []
    if ("/" in sub or options.get("--domain-type") == "temporary" and sub) and not os.path.isdir(root):
        # The text a dropped connection gives a listing too.
        finish(1, "ERROR: The system failed to get a list of files on the remote device")
    unicode_form = read("unicode_form").strip()
    if unicode_form:
        import unicodedata
    for folder, _, names in os.walk(root):
        for name in names:
            path = os.path.join(folder, name)
            s = os.stat(path)
            date = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(s.st_mtime)) + ".%03dZ" % (s.st_mtime % 1 * 1000)
            rel = os.path.relpath(path, root)
            if unicode_form:
                rel = unicodedata.normalize(unicode_form, rel)
            files.append({"relativePath": rel, "resources": {"isDirectory": False},
                          "metadata": {"size": s.st_size, "lastModDate": date}})
        if "--recurse" not in options:
            break
    if "doesn't list empty files" in read("strange"):
        files = [f for f in files if f["metadata"]["size"]]
    short = read("short").split(" ", 2)
    if len(short) == 3 and int(short[0]) <= n <= int(short[1]):
        files = [] if short[2] == "empty" else [f for f in files if not f["relativePath"].startswith(short[2])]
        if short[2] == "none":
            result({})
            finish(0)
    result({"files": files})
elif verb == "device copy to":
    base = domain_root()
    source, path = options["--source"], os.path.join(base, options["--destination"])
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
    except OSError as e:
        finish(1, f"ERROR: {e}")
    if os.path.isdir(source):
        copy_folder(source, path)
    elif os.path.isdir(path):
        finish(1, "ERROR: Is a directory")
    elif not same(source, path):
        copy(source, path)
elif verb == "device copy from":
    container()
    path = os.path.join(data, options["--source"])
    if not os.path.exists(path):
        finish(1, "ERROR: The specified file could not be transferred. (com.apple.dt.CoreDeviceError error 7000.)")
    copy(path, options["--destination"])
elif verb == "device install app":
    number = int(read(options["--device"] + "/app") or 0) + 1
    os.makedirs(os.path.join(data, "Library"), exist_ok=True)
    os.makedirs(os.path.join(data, "Documents"), exist_ok=True)
    with open(app, "w") as f:
        f.write(str(number))
elif verb == "device process signal":
    if os.path.exists(pid):
        os.remove(pid)
elif verb == "device process launch":
    # What the launcher does with the companion's files at its start (apps/client/launcher.m).
    library = os.path.join(data, "Library")
    listed, marker = os.path.join(library, "spdelete.txt"), os.path.join(library, "spcopying.txt")
    if os.path.exists(listed):
        with open(listed) as f:
            for line in f.read().splitlines():
                if line.startswith("Documents/Data/") and os.path.exists(os.path.join(data, line)):
                    os.remove(os.path.join(data, line))
        os.remove(listed)
    with open(os.path.join(library, "spfree.txt"), "w") as f:
        f.write("900000000000\n890000000000\n")
    if os.path.exists(marker):
        with open(marker) as f:
            if f.read() == "copying\n":
                print("[sp:launch] can't prepare the client: the last copy of game files stopped", flush=True)
                finish(1)
        os.remove(marker)
    print("[sp:launch] jit: helper attached\n[sp:launch] guest: detached", flush=True)
    # What the client's console says before it quits by itself (PlayHarness.says).
    said = read("says")
    if said:
        print(said, flush=True)
    print("The app terminated with the exit code %d." % (255 if said else 0), flush=True)
else:
    finish(64, "ERROR: fake-devicectl has no " + verb)
finish(0)
