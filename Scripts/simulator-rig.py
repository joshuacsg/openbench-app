#!/usr/bin/env python3
"""Drives the app that Scripts/simulator-rig.sh started.

  simulator-rig.py do "tap Settings" "shot settings"   run steps now
  simulator-rig.py walk FILE...                        run walk files

A walk is a text file with one step per line. `#` starts a comment.

  tap, hold, double, clear LABEL    act on an element by its label or identifier
  at X Y, holdat X Y, drag X Y X Y  fractions of the screen
  type TEXT, see LABEL, gone LABEL, reach LABEL, swipe up|down|left|right
  launch [-Argument value ...], terminate, activate, home, rotate landscape|portrait
  alert BUTTON                      answer a system alert
  shot NAME, tree, ls, value LABEL, enabled LABEL yes|no
  mac COMMAND                       tell the demo Mac something, see DemoMac.swift
  macsees COMMAND => TEXT           wait until its answer contains TEXT
  pair                              launch, and pair with the demo Mac
  connect                           open the picture of the paired Mac
  sleep SECONDS
"""
import os, pathlib, re, shlex, socket, subprocess, sys, time

rig = pathlib.Path(os.environ.get("RIG_HOME", pathlib.Path.home() / "Library/Caches/FastPortRig"))
run = rig / "run"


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
    counter = run / "count"
    number = int(counter.read_text()) + 1 if counter.exists() else 1
    counter.write_text(str(number))
    part = run / "part"
    part.write_text(line)
    part.rename(run / "in" / str(number))
    answer, limit = run / "out" / str(number), time.time() + 120
    while not answer.exists():
        if time.time() > limit:
            raise Failed("the driver did not answer")
        time.sleep(0.02)
    text = answer.read_text()
    if text.startswith("FAILED"):
        raise Failed(text)
    return text


def step(line):
    name, _, value = line.partition(" ")
    if name == "mac":
        answer = mac(value)
        if answer.startswith("unknown"):
            raise Failed(answer)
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
    if name == "ls":
        # The tree's labelled lines, without the containers.
        found = re.findall(r"^\s*(\w+)(?: \(\w+\))?, 0x\w+, \{\{([-\d.]+), ([-\d.]+)\}, \{([-\d.]+), ([-\d.]+)\}\}(.*)$",
                           drive("tree"), re.M)
        return "\n".join(f"{kind:12} {float(x):4.0f},{float(y):4.0f} {float(w):4.0f}x{float(h):<4.0f}{rest}"
                         for kind, x, y, w, h, rest in found if kind not in ("Other", "Image", "Window") and "label" in rest
                         or "identifier" in rest and kind != "Image" or "value" in rest and "scroll bar" not in rest)
    if name == "enabled":
        label, _, wanted = value.rpartition(" ")
        if (answer := drive(f"enabled {label}")) != wanted:
            raise Failed(f"{label} enabled: {answer}")
        return "ok"
    if name == "launch":
        return drive("launch " + "\x1f".join(shlex.split(value)) if value else "launch")
    if name == "pasteboard":
        device = (run / "device").read_text().strip()
        subprocess.run(["xcrun", "simctl", "pbcopy", device], input=value.encode(), check=True)
        return "ok"
    if name in ("pair", "connect"):
        for inner in (rig_steps(name)):
            step(inner)
        return "ok"
    return drive(line)


def rig_steps(name):
    path = pathlib.Path(__file__).parent.parent / "Tests/Simulator/walks" / f"{name}.steps"
    text = path.read_text().replace("{code}", mac("code"))
    return [line.strip() for line in text.splitlines() if line.strip() and not line.startswith("#")]


def walk(path):
    started = time.time()
    lines = path.read_text().splitlines()
    for number, line in enumerate(lines, 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        try:
            step(line)
        except Failed as error:
            shot = f"failed-{path.stem}"
            try:
                drive(f"shot {shot}")
            except Failed:
                pass
            print(f"FAILED {path.stem}:{number}: {line}\n  {error}\n  {run}/shots/{shot}.png")
            return False
    print(f"passed {path.stem} ({time.time() - started:.0f} s)")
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
