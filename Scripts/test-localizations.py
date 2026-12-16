#!/usr/bin/env python3
"""Compile product catalogs and optionally check Swift extraction output."""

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


def shortcut_tokens(phrase):
    return sorted(re.findall(r"\$\{[^{}]+\}", phrase))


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
            if source is not None:
                check(lang != "en" or value == source, f"{where}: source mismatch")
                check(FORMAT.findall(value) == FORMAT.findall(source)
                      and value.count("%") == source.count("%"), f"{where}: format mismatch")
                check(value.count("**") == source.count("**"), f"{where}: bold markup mismatch")
                check(shortcut_tokens(source) == shortcut_tokens(value), f"{where}: intent token mismatch")
            if path.stem == "AppShortcuts":
                check(shortcut_tokens(value).count("${applicationName}") == 1,
                      f"{where}: App Shortcut parameter mismatch")
            expected[lang][key] = value

    subprocess.run(["xcrun", "xcstringstool", "compile", str(path),
                    "--output-directory", str(output), "--serialization-format", "binary"],
                   check=True)
    for lang, values in expected.items():
        product = output / f"{lang}.lproj" / f"{path.stem}.strings"
        check(plistlib.loads(product.read_bytes()) == values, f"{product}: compiled values differ")
    print(f"{path.parent.name}/{path.name}: {len(entries)} keys × {len(expected)} languages verified")
    return set(entries)


def check_permissions(bundle, expected, compiled):
    info = plistlib.loads((bundle / "Info.plist").read_bytes())
    for key, value in expected.items():
        check(info.get(key) == value, f"{bundle}: missing or incorrect {key}")
    resources = bundle / "Resources" if bundle.name == "Contents" else bundle
    for lang in LANGUAGES:
        table = Path(f"{lang}.lproj/InfoPlist.strings")
        # macOS products may contain UTF-16 strings tables. Let plutil
        # decode the on-disk format without changing the bundle.
        actual = plistlib.loads(subprocess.check_output(
            ["plutil", "-convert", "binary1", "-o", "-", str(resources / table)]))
        check(actual == plistlib.loads((compiled / table).read_bytes()), f"{bundle}: incorrect {table}")
    print(f"{bundle}: verified bundled permission keys and all localized tables")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--extracted", type=Path, nargs="+", metavar="DIR",
                        help="one Swift .stringsdata directory per target")
    parser.add_argument("--app", type=Path, help="Validate app shortcut phrases against a built iOS .app")
    parser.add_argument("--host", type=Path, help="Validate permission strings in a built macOS host .app")
    args = parser.parse_args()
    info = plistlib.loads((ROOT / "iOS/Info.plist").read_bytes())
    usage = {k: v for k, v in info.items() if k.endswith("UsageDescription")}
    mac = plistlib.loads((ROOT / "Host/Info.plist").read_bytes())
    host_usage = {k: v for k, v in mac.items() if k.endswith("UsageDescription")}
    with tempfile.TemporaryDirectory(prefix="openbench-localizations-") as temp:
        folder = ROOT / "Localizations"
        keys = verify(folder / "Localizable.xcstrings", Path(temp))
        verify(folder / "iOS/InfoPlist.xcstrings", Path(temp), usage)
        verify(folder / "iOS/AppShortcuts.xcstrings", Path(temp))
        # Both permission tables produce InfoPlist.strings.
        host_output = Path(temp) / "mac"
        host_output.mkdir()
        verify(folder / "MacHost/InfoPlist.xcstrings", host_output, host_usage)
        if args.host:
            check_permissions(args.host / "Contents", host_usage, host_output)
        if args.app:
            check_permissions(args.app, usage, Path(temp))
    if args.app:
        metadata = args.app.resolve() / "Metadata.appintents"
        check(metadata.is_dir(), f"No App Intents metadata in {args.app}")
        subprocess.run(["xcrun", "appshortcutstringsprocessor", "--source-file",
                        str(folder / "iOS/AppShortcuts.xcstrings"), "--input-data-path", str(metadata),
                        "--platform-family", "iOS", "--deployment-target", "17.0"], check=True)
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
