#!/usr/bin/python3 -IS
"""devicectl for PlayTests: devices that are folders beside this file, and a log of what was asked.

<udid>/data is a device's data container, <udid>/app its app's install number (none: not installed), and
<udid>/pid a running client. calls.log has a line per call, ended.log one per finished call. hook-<n> is a
shell script run before the nth call since calls.log was emptied (something changing on the device
meanwhile). `fault` is "<first> <last> <text>": those calls fail with that text. `latency` is the least
seconds a call takes."""
import json, os, shutil, subprocess, sys, time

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


def finish(status, error=""):
    sys.stderr.write(error)
    sys.stdout.flush()
    time.sleep(max(0, float(read("latency") or 0) - (time.time() - start)))
    with open(os.path.join(home, "ended.log"), "a") as f:
        f.write("\n")
    os._exit(status)


verb = " ".join(words[:3])
what = {"device info files": options.get("--subdirectory", "") + (" -r" if "--recurse" in options else ""),
        "device copy to": options.get("--destination"), "device copy from": options.get("--source")}.get(verb, "")
with open(os.path.join(home, "calls.log"), "a+") as f:
    f.write((verb.replace("device ", "", 1) + " " + (what or "")).strip() + "\n")
    f.flush()
    f.seek(0)
    n = len(f.readlines())
if os.path.exists(os.path.join(home, f"hook-{n}")):
    subprocess.run(["/bin/sh", os.path.join(home, f"hook-{n}")], cwd=home, check=True)
fault = read("fault").split(" ", 2)
if len(fault) == 3 and int(fault[0]) <= n <= int(fault[1]):
    finish(1, "ERROR: " + fault[2])

device = os.path.join(home, options.get("--device", ""))
data, app, pid = (os.path.join(device, x) for x in ("data", "app", "pid"))


def bundle():
    with open(app) as f:
        return f"file:///private/var/containers/Bundle/Application/{f.read().strip()}/Slashplayed.app/"


def result(value):
    sys.stdout.write(json.dumps({"result": value}))


def container():
    if not os.path.exists(app):
        finish(1, "ERROR: The specified file could not be transferred. (ContainerLookupErrorDomain error -1.)")


if verb == "list devices":
    devices = [d for d in sorted(os.listdir(home)) if os.path.exists(os.path.join(home, d, "device.json"))]
    result({"devices": [json.loads(read(d + "/device.json")) for d in devices]})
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
    container()
    root, files = os.path.join(data, options["--subdirectory"]), []
    for folder, _, names in os.walk(root):
        for name in names:
            path = os.path.join(folder, name)
            s = os.stat(path)
            date = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(s.st_mtime)) + ".%03dZ" % (s.st_mtime % 1 * 1000)
            files.append({"relativePath": os.path.relpath(path, root), "resources": {"isDirectory": False},
                          "metadata": {"size": s.st_size, "lastModDate": date}})
        if "--recurse" not in options:
            break
    result({"files": files})
elif verb == "device copy to":
    container()
    source, path = options["--source"], os.path.join(data, options["--destination"])
    os.makedirs(os.path.dirname(path), exist_ok=True)
    s = os.stat(source)
    # As devicectl: a destination of the same size and date is left as it is.
    if not os.path.exists(path) or (os.stat(path).st_size, int(os.stat(path).st_mtime)) != (s.st_size, int(s.st_mtime)):
        shutil.copy2(source, path)
elif verb == "device copy from":
    container()
    path = os.path.join(data, options["--source"])
    if not os.path.exists(path):
        finish(1, "ERROR: The specified file could not be transferred. (com.apple.dt.CoreDeviceError error 7000.)")
    shutil.copy2(path, options["--destination"])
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
    print("The app terminated with the exit code 0.", flush=True)
else:
    finish(64, "ERROR: fake-devicectl has no " + verb)
finish(0)
