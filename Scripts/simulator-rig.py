#!/usr/bin/env python3
"""Drives the app that Scripts/simulator-rig.sh started.

  simulator-rig.py do "tap Settings" "shot settings"   run steps now
  simulator-rig.py walk FILE...                        run walk files

A walk is a text file with one step per line. `#` starts a comment.

  tap, hold, double, clear LABEL    act on an element by its label or identifier
  switch LABEL                      turn a switch over
  try LABEL                         tap a switch that asks a question first
  at X Y, holdat X Y, drag X Y X Y  fractions of the screen
  type TEXT, see LABEL, gone LABEL, reach LABEL, swipe up|down|left|right
  carry A => B                      hold A and drop it on B
  order A => B                      A comes before B, to its left or above it
  launch [-Argument value ...], terminate, activate, home, rotate landscape|portrait
  alert BUTTON                      answer a system alert
  shot NAME, tree, ls, top, value LABEL, enabled LABEL yes|no
  mac COMMAND                       tell the demo Mac something, see DemoMac.swift
  macsees COMMAND => TEXT           wait until its answer contains TEXT
  macnot COMMAND => TEXT            fail if its answer contains TEXT
  fresh                             remove the app and all it saved, restart the demo Mac
  pair                              launch, and pair with the demo Mac
  connect                           open the picture of the paired Mac
  widget                            add the small widget to the Home Screen, and stay there
  pasteboard TEXT                   put text on the simulator's clipboard
  copied TEXT                       the app copied something that contains TEXT
  notcopied TEXT                    what the app copied doesn't contain TEXT
  textsize SIZE                     as `simctl ui content_size`, large is normal
  dictated TEXT | TEXT              save these as dictation history, before `launch`
  forget KEY...                     remove settings of the stopped app, as if an
                                    older version had never written them
  keyboards LANGUAGE...             enable these, for example `en_US de_DE`, before `launch`
  library screenshot|photo          put a picture into the simulator's photo library
  click X Y => COUNT                tap there, and expect that many clicks on the Mac
  aged SECONDS                      move the widget's Mac reading back in time
  reading yes|no                    whether there is one
  on home|app                       which one the next steps look at and touch
  room NAME                         a shot of the iPad's external display, see F24-hold.walk
  room keep                         remember what it shows
  room same, room changed           it still shows that, or shows something else by now
  room watch                        film it
  room unseen                       stop, and fail if one frame was magenta
  sleep SECONDS
  STEP {check}                      with what the Mac's remote check window asks for
  guest STEP                        the same on the second device, see simulator-rig.sh up

RIG_SEAT=guest runs a whole walk on the second device.
"""
import json, os, pathlib, re, shlex, signal, socket, subprocess, sys, time, uuid

rig = pathlib.Path(os.environ.get("RIG_HOME", pathlib.Path.home() / "Library/Caches/FastPortRig"))
run = rig / "run"
seat = run / os.environ.get("RIG_SEAT", "")  # The device that steps go to.


class Failed(Exception):
    pass


def mac(line):
    with socket.create_connection(("127.0.0.1", 19004), timeout=10) as peer:
        peer.sendall((line + "\n").encode())
        data = b""
        while chunk := peer.recv(65536):
            data += chunk
    return data.decode().rstrip("\n")


def drive(line):
    counter = seat / "count"
    number = int(counter.read_text()) + 1 if counter.exists() else 1
    counter.write_text(str(number))
    part = seat / "part"
    part.write_text(line)
    part.rename(seat / "in" / str(number))
    answer, limit = seat / "out" / str(number), time.time() + 120
    while not answer.exists():
        # A crash of the app can take the test runner with it.
        if time.time() > limit or "TEST EXECUTE FAILED" in (seat / "driver.log").read_text(errors="replace")[-2000:]:
            raise Failed("the driver is gone, perhaps with the app. Run Scripts/simulator-rig.sh renew driver")
        time.sleep(0.02)
    text = answer.read_text()
    if text.startswith("FAILED"):
        raise Failed(text)
    return text


def step(line):
    global seat
    if "{check}" in line:
        line = line.replace("{check}", re.search(r"^code (.*)$", mac("state"), re.M)[1])
    name, _, value = line.partition(" ")
    if name == "guest":
        here, seat = seat, run / "guest"
        try:
            return step(value)
        finally:
            seat = here
    if name == "mac":
        answer = mac(value)
        if answer.startswith("unknown"):
            raise Failed(answer)
        return answer
    if name == "macnot":
        command, _, unwanted = value.partition(" => ")
        if unwanted in (answer := mac(command)):
            raise Failed(f"the Mac's {command} contains {unwanted!r}:\n{answer}")
        return answer
    if name == "macsees":
        command, _, wanted = value.partition(" => ")
        limit = time.time() + 10
        while wanted not in (answer := mac(command)):
            if time.time() > limit:
                raise Failed(f"the Mac's {command} never contained {wanted!r}:\n{answer[-600:]}")
            time.sleep(0.2)
        return "ok"
    if name == "sleep":
        time.sleep(float(value))
        return "ok"
    if name == "top":
        return re.sub(r"(?s)^.*\n(?=NavigationBar)", "", step("ls"))
    if name == "ls":
        # The tree's labelled lines, without the containers.
        found = re.findall(r"^\s*(\w+)(?: \(\w+\))?, 0x\w+, \{\{([-\d.]+), ([-\d.]+)\}, \{([-\d.]+), ([-\d.]+)\}\}(.*)$",
                           drive("tree"), re.M)
        return "\n".join(f"{kind:12} {float(x):4.0f},{float(y):4.0f} {float(w):4.0f}x{float(h):<4.0f}{rest}"
                         for kind, x, y, w, h, rest in found if kind not in ("Other", "Image", "Window") and "label" in rest
                         or "identifier" in rest and kind != "Image" or "value" in rest and "scroll bar" not in rest)
    if name == "click":
        place, _, wanted = value.partition(" => ")
        mac("input clear")
        drive(f"at {place}")
        time.sleep(1)
        count = mac("input").count("MouseButton { button: 0, pressed: true }")
        if count != int(wanted):
            raise Failed(f"{count} clicks reached the Mac")
        return "ok"
    if name == "enabled":
        label, _, wanted = value.rpartition(" ")
        if (answer := drive(f"enabled {label}")) != wanted:
            raise Failed(f"{label} enabled: {answer}")
        return "ok"
    if name == "launch":
        return drive("launch " + "\x1f".join(shlex.split(value)) if value else "launch")
    if name == "pasteboard":
        device = (seat / "device").read_text().strip()
        subprocess.run(["xcrun", "simctl", "pbcopy", device], input=value.encode(), check=True)
        return "ok"
    if name in ("copied", "notcopied"):
        device = (seat / "device").read_text().strip()
        text = subprocess.run(["xcrun", "simctl", "pbpaste", device], capture_output=True, check=True).stdout.decode()
        if (value in text) != (name == "copied"):
            raise Failed(f"the simulator's clipboard holds {text!r}")
        return "ok"
    if name == "textsize":
        device = (seat / "device").read_text().strip()
        subprocess.run(["xcrun", "simctl", "ui", device, "content_size", value], check=True)
        return "ok"
    if name == "forget":
        device = (seat / "device").read_text().strip()
        settings = str(container() / "Library/Preferences/com.joshiee.fastport")
        for key in value.split():
            # Deleting a value that was never written fails. Gone is what counts.
            subprocess.run(["xcrun", "simctl", "spawn", device, "defaults", "delete", settings, key], capture_output=True)
            if subprocess.run(["xcrun", "simctl", "spawn", device, "defaults", "read", settings, key], capture_output=True).returncode == 0:
                raise Failed(f"{key} is still set")
        return "ok"
    if name == "dictated":
        # Speech recognition needs a device. The app reads this file at launch.
        file = container() / "Library/Application Support/dictation-history.json"
        file.parent.mkdir(parents=True, exist_ok=True)
        now = time.time() - 978307200  # Foundation counts from 2001.
        file.write_text(json.dumps({"version": 1, "entries": [
            {"id": str(uuid.uuid4()).upper(), "date": now - 600 * number, "text": text.strip()}
            for number, text in enumerate(value.split(" | "), 1)]}))
        return "ok"
    if name == "keyboards":
        device = (seat / "device").read_text().strip()
        layouts = {"de_DE": "QWERTZ-German", "fr_FR": "AZERTY-French"}
        write = ["xcrun", "simctl", "spawn", device, "defaults", "write", "-g"]
        subprocess.run([*write, "AppleKeyboards", "-array",
                        *(f"{one}@sw={layouts.get(one, 'QWERTY')};hw=Automatic" for one in value.split())], check=True)
        # Without this iOS replaces the list with its own.
        subprocess.run([*write, "AppleKeyboardsExpanded", "-int", "1"], check=True)
        return "ok"
    if name == "library":
        device, file = (seat / "device").read_text().strip(), run / f"{value}.png"
        mac(f"image {value} {file}")
        subprocess.run(["xcrun", "simctl", "addmedia", device, str(file)], check=True)
        return "ok"
    if name in ("aged", "reading"):
        device = (seat / "device").read_text().strip()
        shared = subprocess.run(["xcrun", "simctl", "get_app_container", device, "com.joshiee.fastport", "groups"],
                                capture_output=True, check=True, text=True).stdout.split("\t")[-1].strip()
        file = pathlib.Path(shared) / "mac-power.json"
        if name == "reading":
            if file.exists() != (value == "yes"):
                raise Failed(f"the reading exists: {file.exists()}")
            return "ok"
        reading = json.loads(file.read_text())
        reading["date"] -= float(value)
        file.write_text(json.dumps(reading))
        return "ok"
    if name == "room":
        return room(value)
    if name == "fresh":
        subprocess.run([pathlib.Path(__file__).with_suffix(".sh"), "fresh"], check=True)
        drive("rotate portrait")
        if (run / "guest").exists():
            step("guest rotate portrait")
        return "ok"
    if name in ("pair", "connect", "widget"):
        for inner in rig_steps(name):
            step(inner)
        return "ok"
    return drive(line)


def monitor(kind, file):
    device = (seat / "device").read_text().strip()
    shot = subprocess.run(["xcrun", "simctl", "io", device, "screenshot", f"--type={kind}", "--display=external", str(file)],
                          capture_output=True, text=True)
    if shot.returncode:
        raise Failed("no external display. In Simulator, choose I/O > External Displays > 720x480 for the iPad")
    return file


def room(value):
    kept, film = run / "room.bmp", run / "room.mov"
    if value == "keep":
        monitor("bmp", kept)
    elif value in ("same", "changed"):
        # Uncompressed, so bytes at the same place are the same dot.
        limit = time.time() + (4 if value == "same" else 15)
        while True:
            now = monitor("bmp", run / "room-now.bmp").read_bytes()
            before = kept.read_bytes()
            spots = range(200, min(len(now), len(before)), 997)
            apart = sum(abs(now[at] - before[at]) > 24 for at in spots) / len(spots)
            differs = len(now) != len(before) or apart > 0.01
            if differs == (value == "changed") and (differs or time.time() > limit):
                return "ok"
            if differs or time.time() > limit:
                raise Failed(f"the external display {'changed' if differs else 'stayed the same'} ({apart:.0%})")
    elif value == "watch":
        device = (seat / "device").read_text().strip()
        film.unlink(missing_ok=True)
        # It lives on after this step, and ends with SIGINT.
        with open(run / "room.log", "w") as log:
            filming = subprocess.Popen(["xcrun", "simctl", "io", device, "recordVideo", "--display=external", "--force", str(film)],
                                       stdout=log, stderr=log, stdin=subprocess.DEVNULL, start_new_session=True)
        (run / "room.pid").write_text(str(filming.pid))
        limit = time.time() + 20
        while "Recording started" not in (run / "room.log").read_text():
            if time.time() > limit:
                raise Failed("the external display could not be filmed")
            time.sleep(0.2)
    elif value in ("unseen", "seen"):
        os.killpg(int((run / "room.pid").read_text()), signal.SIGINT)
        limit = time.time() + 30
        while "Wrote video" not in (run / "room.log").read_text():
            if time.time() > limit:
                raise Failed("the film was not finished: " + (run / "room.log").read_text())
            time.sleep(0.2)
        source, counter = pathlib.Path(__file__).parent.parent / "Tests/Simulator/Film.swift", rig / "film"
        if not counter.exists() or counter.stat().st_mtime < source.stat().st_mtime:
            subprocess.run(["swiftc", "-O", str(source), "-o", str(counter)], check=True)
        frames, magenta = map(int, subprocess.run([counter, film], capture_output=True, check=True, text=True).stdout.split())
        if not frames or (magenta > 0) != (value == "seen"):
            raise Failed(f"magenta in {magenta} of {frames} frames")
        return f"{frames} frames, {magenta} magenta"
    else:
        monitor("png", run / "shots" / f"{value}.png")
    return "ok"


def container():
    device = (seat / "device").read_text().strip()
    return pathlib.Path(subprocess.run(["xcrun", "simctl", "get_app_container", device, "com.joshiee.fastport", "data"],
                                       capture_output=True, check=True, text=True).stdout.strip())


def rig_steps(name):
    path = pathlib.Path(__file__).parent.parent / "Tests/Simulator/walks" / f"{name}.steps"
    text = path.read_text().replace("{code}", mac("code"))
    return [line.strip() for line in text.splitlines() if line.strip() and not line.startswith("#")]


def walk(path):
    started, slow = time.time(), []
    lines = path.read_text().splitlines()
    for number, line in enumerate(lines, 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        (run / "step").write_text(f"{path.stem}:{number}: {line}")
        begun = time.time()
        try:
            step(line)
            if (took := time.time() - begun) > 6:
                slow.append(f"{line} {took:.0f} s")
        except (Failed, OSError, subprocess.CalledProcessError) as error:
            shot = f"failed-{path.stem}"
            for take in (f"shot {shot}", f"guest shot {shot}-guest")[:2 if (run / "guest").exists() else 1]:
                try:
                    step(take)
                except Failed:
                    pass
            print(f"FAILED {path.stem}:{number}: {line}\n  {error}\n  {run}/shots/{shot}.png", flush=True)
            return False
    print(f"passed {path.stem} ({time.time() - started:.0f} s{', slow: ' + ', '.join(slow) if slow else ''})", flush=True)
    return True


def main():
    if len(sys.argv) < 3 or sys.argv[1] not in ("do", "walk"):
        sys.exit(__doc__)
    if sys.argv[1] == "walk":
        results = [walk(pathlib.Path(name)) for name in sys.argv[2:]]
        sys.exit(0 if all(results) else 1)
    for line in sys.argv[2:]:
        try:
            answer = step(line)
        except Failed as error:
            print(f"{line}: {error}")
            sys.exit(1)
        print(answer if answer != "ok" else f"ok  {line}")


main()
