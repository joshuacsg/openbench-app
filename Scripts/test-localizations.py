#!/usr/bin/env python3
"""Compile both catalogs and check their contents. Optionally check Swift extraction output."""

import argparse
import json
import plistlib
import re
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LANGUAGES = set("en es zh-Hans de ja fr pt-BR it hi".split())
# These catalogs use simple, ordered printf substitutions (no plural variations).
FORMAT = re.compile(r"%(?:%|@|(?:\d+)?(?:\.\d+)?(?:hh|h|ll|l|z|t|j)?[diuoxXfFeEgGaAcCsSp])")


def unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Duplicate JSON key {key!r}")
        result[key] = value
    return result


def check(condition, message):
    if not condition:
        raise ValueError(message)


def verify(path, output, usage=None):
    catalog = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique)
    entries = catalog["strings"]
    check(catalog["sourceLanguage"] == "en" and entries, f"{path}: empty or wrong source")
    if usage is not None:
        check(set(entries) == set(usage), f"Usage keys differ: {set(entries) ^ set(usage)}")
    expected = {lang: {} for lang in LANGUAGES}
    for key, entry in entries.items():
        source = usage[key] if usage is not None else key
        units = entry["localizations"]
        check(set(units) == LANGUAGES, f"{key}: locale mismatch {set(units) ^ LANGUAGES}")
        for lang, localization in units.items():
            unit = localization["stringUnit"]
            value = unit["value"]
            where = f"{path.name} [{lang}] {key!r}"
            check(unit["state"] == "translated" and value.strip(), f"{where}: incomplete")
            check(lang != "en" or value == source, f"{where}: source mismatch")
            check(FORMAT.findall(value) == FORMAT.findall(source)
                  and value.count("%") == source.count("%"), f"{where}: format mismatch")
            check(value.count("**") == source.count("**"), f"{where}: bold markup mismatch")
            expected[lang][key] = value

    subprocess.run(["xcrun", "xcstringstool", "compile", str(path),
                    "--output-directory", str(output), "--serialization-format", "binary"],
                   check=True)
    for lang, values in expected.items():
        product = output / f"{lang}.lproj" / f"{path.stem}.strings"
        check(plistlib.loads(product.read_bytes()) == values, f"{product}: compiled values differ")
    print(f"{path.name}: {len(entries)} keys × {len(expected)} languages verified")
    return set(entries)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--extracted", type=Path, nargs="+", metavar="DIR",
                        help="one Swift .stringsdata directory per target")
    args = parser.parse_args()
    info = plistlib.loads((ROOT / "iOS/Info.plist").read_bytes())
    usage = {k: v for k, v in info.items() if k.endswith("UsageDescription")}
    with tempfile.TemporaryDirectory(prefix="openbench-localizations-") as temp:
        folder = ROOT / "Localizations"
        keys = verify(folder / "Localizable.xcstrings", Path(temp))
        verify(folder / "iOS/InfoPlist.xcstrings", Path(temp), usage)
    if args.extracted:
        extracted = set()
        for directory in args.extracted:
            files = list(directory.rglob("*.stringsdata"))
            check(files, f"No .stringsdata files under {directory}")
            target_keys = set()
            for path in files:
                tables = json.loads(path.read_text(encoding="utf-8"))["tables"]
                target_keys.update(item["key"] for item in tables.get("Localizable", []))
            check(target_keys, f"No Localizable keys under {directory}")
            check(target_keys <= keys, f"{directory}: missing Swift keys: {sorted(target_keys - keys)}")
            print(f"{directory.name}: {len(target_keys)} Localizable keys covered")
            extracted.update(target_keys)
        print(f"All {len(extracted)} extracted Localizable keys covered")


if __name__ == "__main__":
    main()
