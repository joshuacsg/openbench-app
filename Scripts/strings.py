#!/usr/bin/env python3
"""Edit Localizations/Localizable.xcstrings without reformatting it.

  Scripts/strings.py add NEW.json          # {"Key": {"en": "Key", "de": "…", …nine languages}}
  Scripts/strings.py remove "Key" …
  Scripts/strings.py missing Shared/A.swift …   # rough scan for literals not in the catalog
  Scripts/strings.py merge BASE OURS THEIRS OUT # three-way merge by key

"en" may be left out of an added entry. It then equals the key.
"""

import json
import re
import sys
from pathlib import Path

CATALOG = Path(__file__).resolve().parents[1] / "Localizations/Localizable.xcstrings"
LANGUAGES = ("de", "en", "es", "fr", "hi", "it", "ja", "pt-BR", "zh-Hans")
LITERAL = re.compile(r"\"((?:[^\"\\\n]|\\.)+)\"")


def load(path):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def save(catalog, path):
    text = json.dumps(catalog, ensure_ascii=False, indent=2, separators=(",", " : "))
    Path(path).write_text(text + "\n", encoding="utf-8")


def place(strings, key, entry):
    """Insert near its alphabetical neighbour. Existing order stays as it is."""
    if key in strings:
        strings[key] = entry
        return strings
    items = list(strings.items())
    index = next((i for i, (other, _) in enumerate(items) if other.casefold() > key.casefold()), len(items))
    # The catalog is not strictly sorted. Never land inside the leading format keys by accident.
    items.insert(index, (key, entry))
    return dict(items)


def add(source):
    catalog = load(CATALOG)
    for key, values in load(source).items():
        values = {"en": key, **values}
        if set(values) != set(LANGUAGES) or not all(str(v).strip() for v in values.values()):
            sys.exit(f"{key!r}: needs exactly {', '.join(LANGUAGES)}")
        entry = {"extractionState": "manual", "localizations": {
            lang: {"stringUnit": {"state": "translated", "value": values[lang]}} for lang in LANGUAGES}}
        catalog["strings"] = place(catalog["strings"], key, entry)
    save(catalog, CATALOG)


def merge(base, ours, theirs, out):
    old, mine, other = load(base)["strings"], load(ours), load(theirs)["strings"]
    strings = mine["strings"]
    conflicts = []
    for key in list(dict.fromkeys([*old, *other])):
        before, after = old.get(key), other.get(key)
        if before == after:
            continue
        if after is None:
            if strings.get(key) == before:
                strings.pop(key, None)
            elif key in strings:
                conflicts.append(key)
        elif strings.get(key) in (before, after):
            strings = place(strings, key, after)
        else:
            conflicts.append(key)
    mine["strings"] = strings
    save(mine, out)
    if conflicts:
        print("Kept our translation where both sides changed: " + ", ".join(map(repr, conflicts)), file=sys.stderr)


def missing(paths):
    known = set(load(CATALOG)["strings"])
    for path in paths:
        for number, line in enumerate(Path(path).read_text(encoding="utf-8").splitlines(), 1):
            if line.lstrip().startswith("//"):
                continue
            for literal in LITERAL.findall(line):
                if " " in literal and "\\(" not in literal and literal not in known:
                    print(f"{path}:{number}: {literal}")


def main(arguments):
    command, rest = (arguments[0], arguments[1:]) if arguments else ("", [])
    if command == "add" and len(rest) == 1:
        add(rest[0])
    elif command == "remove" and rest:
        catalog = load(CATALOG)
        for key in rest:
            del catalog["strings"][key]
        save(catalog, CATALOG)
    elif command == "missing" and rest:
        missing(rest)
    elif command == "merge" and len(rest) == 4:
        merge(*rest)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
