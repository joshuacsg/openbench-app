#!/usr/bin/env python3
"""Keep source membership identical in FastPort.xcodeproj and OpenBench.xcodeproj.

  Scripts/project-files.py add Shared/New.swift ios host viewer
  Scripts/project-files.py remove Shared/New.swift
  Scripts/project-files.py check
  Scripts/project-files.py port OTHER.pbxproj   # add memberships OTHER has and we lack

Targets: ios, host, viewer (macOS), widgets, watch. IDs are derived from the
path, so two branches that add the same file produce the same lines.
"""

import hashlib
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROJECTS = ("FastPort", "OpenBench")
TARGETS = ("ios", "host", "viewer", "widgets", "watch")
FOLDERS = ("Shared", "iOS", "Host", "macOS", "Extensions", "Watch")
FILE = re.compile(r"([0-9A-F]{24}) /\* .*? \*/ = \{isa = PBXFileReference; .*?path = \"?([^\";]+)\"?; sourceTree = \"?([^\";]+)\"?; \};")


def pbx(project):
    return ROOT / f"{project}.xcodeproj/project.pbxproj"


def key(*parts):
    return hashlib.sha256("|".join(parts).encode()).hexdigest()[:24].upper()


def target_name(project, target):
    return {"ios": project, "host": f"{project} Host", "viewer": f"{project} Viewer",
            "widgets": "ViewerWidgets", "watch": "ViewerWatch"}[target]


def object_body(text, identifier):
    """Span between the opening and closing brace lines of one object."""
    match = re.search(rf"^\t\t{identifier}(?: /\*[^\n]*?\*/)? = \{{\n(.*?)^\t\t\}};$", text, re.M | re.S)
    if not match:
        raise ValueError(f"no object {identifier}")
    return match


def sources_phase(text, name):
    quoted = f'"{name}"' if " " in name else name
    for match in re.finditer(r"^\t\t[0-9A-F]{24} /\* [^\n]*? \*/ = \{\n\t\t\tisa = PBXNativeTarget;\n.*?^\t\t\};$", text, re.M | re.S):
        body = match.group(0)
        if f"\n\t\t\tname = {quoted};\n" in body:
            return re.search(r"([0-9A-F]{24}) /\* Sources \*/", body).group(1)
    raise ValueError(f"no target {name}")


def groups(text):
    found = {}
    for match in re.finditer(r"^\t\t([0-9A-F]{24})(?: /\*[^\n]*?\*/)? = \{\n\t\t\tisa = PBXGroup;\n(.*?)^\t\t\};$", text, re.M | re.S):
        found[match.group(1)] = match.group(2)
    return found


def file_paths(text):
    """Resolve every file reference to a path from the repository root."""
    parents = {}
    prefix = {}
    table = groups(text)
    for identifier, body in table.items():
        path = re.search(r"^\t\t\tpath = \"?([^\";]+)\"?;$", body, re.M)
        prefix[identifier] = path.group(1) if path else ""
        for child in re.findall(r"^\t\t\t\t([0-9A-F]{24}) ", body, re.M):
            parents[child] = identifier

    def folder(identifier):
        parts = []
        while identifier in parents:
            identifier = parents[identifier]
            if prefix[identifier]:
                parts.insert(0, prefix[identifier])
        return "/".join(parts)

    result = {}
    for identifier, path, tree in FILE.findall(text):
        base = folder(identifier) if tree == "<group>" else ""
        result[identifier] = f"{base}/{path}" if base else path
    return result


def membership(text, project):
    """Map each Swift path to the set of targets that compile it."""
    paths = file_paths(text)
    build = dict(re.findall(r"([0-9A-F]{24}) /\* .*? \*/ = \{isa = PBXBuildFile; fileRef = ([0-9A-F]{24})", text))
    result = {path: set() for path in paths.values() if path.endswith(".swift")}
    for target in TARGETS:
        body = object_body(text, sources_phase(text, target_name(project, target))).group(1)
        for item in re.findall(r"^\t\t\t\t([0-9A-F]{24}) ", body, re.M):
            path = paths.get(build.get(item, ""), "")
            if path.endswith(".swift"):
                result[path].add(target)
    return result


def insert(text, position, line):
    return text[:position] + line + text[position:]


def append_child(text, identifier, field, line):
    match = object_body(text, identifier)
    start = match.start(1)
    span = re.search(rf"^\t\t\t{field} = \(\n(.*?)^\t\t\t\);$", match.group(1), re.M | re.S)
    if line in span.group(1):
        return text
    return insert(text, start + span.end(1), line)


def group_for(text, path):
    """Deepest existing group whose folder contains the file."""
    best = None
    table = groups(text)
    children = {c: g for g, b in table.items() for c in re.findall(r"^\t\t\t\t([0-9A-F]{24}) ", b, re.M)}

    def folder(identifier):
        parts = []
        while identifier:
            match = re.search(r"^\t\t\tpath = \"?([^\";]+)\"?;$", table[identifier], re.M)
            if match:
                parts.insert(0, match.group(1))
            identifier = children.get(identifier)
        return "/".join(parts)

    for identifier in table:
        name = folder(identifier)
        if name and path.startswith(name + "/") and (best is None or len(name) > len(best[1])):
            best = (identifier, name)
    if not best:
        raise ValueError(f"no project group for {path}")
    return best[0]


def add(project, path, targets):
    text = original = pbx(project).read_text(encoding="utf-8")
    name = path.rsplit("/", 1)[-1]
    known = {value: identifier for identifier, value in file_paths(text).items()}
    reference = known.get(path)
    if reference is None:
        reference = key("file", path)
        line = (f"\t\t{reference} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; "
                f'path = "{path}"; sourceTree = SOURCE_ROOT; }};\n')
        text = insert(text, text.index("/* End PBXFileReference section */"), line)
        text = append_child(text, group_for(text, path), "children", f"\t\t\t\t{reference} /* {name} */,\n")
    present = membership(text, project).get(path, set())
    for target in targets:
        if target in present:
            continue
        build = key("build", path, target)
        line = (f"\t\t{build} /* {name} in Sources */ = {{isa = PBXBuildFile; "
                f"fileRef = {reference} /* {name} */; }};\n")
        text = insert(text, text.index("/* End PBXBuildFile section */"), line)
        text = append_child(text, sources_phase(text, target_name(project, target)), "files",
                            f"\t\t\t\t{build} /* {name} in Sources */,\n")
    if text != original:
        pbx(project).write_text(text, encoding="utf-8")


def remove(project, path):
    text = pbx(project).read_text(encoding="utf-8")
    known = {value: identifier for identifier, value in file_paths(text).items()}
    reference = known.get(path)
    if reference is None:
        return
    builds = re.findall(rf"([0-9A-F]{{24}}) /\* .*? \*/ = \{{isa = PBXBuildFile; fileRef = {reference}", text)
    doomed = (reference, *builds)
    lines = [line for line in text.splitlines(keepends=True) if not line.lstrip("\t").startswith(doomed)]
    pbx(project).write_text("".join(lines), encoding="utf-8")


def check():
    tables = {project: membership(pbx(project).read_text(encoding="utf-8"), project) for project in PROJECTS}
    first, second = (tables[project] for project in PROJECTS)
    problems = []
    for path in sorted(set(first) | set(second)):
        if first.get(path) != second.get(path):
            problems.append(f"{path}: FastPort {sorted(first.get(path, []))}, OpenBench {sorted(second.get(path, []))}")
        if not (ROOT / path).is_file():
            problems.append(f"{path}: listed but missing on disk")
    on_disk = {str(path.relative_to(ROOT)) for folder in FOLDERS for path in (ROOT / folder).rglob("*.swift")}
    problems += [f"{path}: not compiled by any target" for path in sorted(on_disk) if not first.get(path)]
    if problems:
        sys.exit("Project membership differs:\n" + "\n".join(problems))
    print(f"Both projects list the same {len(first)} Swift sources")


def main(arguments):
    if arguments[:1] == ["check"] and len(arguments) == 1:
        return check()
    if arguments[:1] == ["port"] and len(arguments) == 2:
        other = Path(arguments[1]).read_text(encoding="utf-8")
        project = next(p for p in PROJECTS if f'"{p} Host"' in other)
        for path, targets in sorted(membership(other, project).items()):
            if (ROOT / path).is_file():
                for name in PROJECTS:
                    add(name, path, [t for t in TARGETS if t in targets])
        return check()
    if arguments[:1] == ["remove"] and len(arguments) == 2:
        for project in PROJECTS:
            remove(project, arguments[1])
        return check()
    if arguments[:1] == ["add"] and len(arguments) >= 3:
        path, targets = arguments[1], arguments[2:]
        if not (ROOT / path).is_file() or not path.endswith(".swift") or set(targets) - set(TARGETS):
            sys.exit(__doc__)
        for project in PROJECTS:
            add(project, path, targets)
        return check()
    sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
