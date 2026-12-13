#!/usr/bin/env python3
"""Check the app's String Catalogs: every key in every language, same placeholders as English.

Fails (exit 1) when a key in App/Trike/{Localizable,InfoPlist,AppShortcuts}.xcstrings
- lacks a zh-Hans, zh-Hant, ja or ko translation, or has one whose state isn't "translated";
- has a translation whose format arguments differ from English: the same (argument number, type)
  pairs, so `%@ %lld` may become `%2$lld %1$@` but not `%@ %@`; plural and substitution forms
  are expanded and every form is checked;
- loses or adds a `${...}` App Shortcuts placeholder or a `**` Markdown marker;
- (Localizable, AppShortcuts) isn't marked `"extractionState" : "manual"`. Xcode's background
  sync adds untranslated keys like `%@ tabs` (for `%lld tabs`) and marks hand-kept keys stale;
  both fail here. If `git status` shows these files changed by Xcode, restore them with
  `git checkout`.

English is the key itself, or the catalog's own `en` entry when there is one.

Usage: python3 tools/check-strings.py      (from the repository root; standard library only)
"""

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CATALOGS = ["Localizable", "InfoPlist", "AppShortcuts"]
LANGUAGES = ["zh-Hans", "zh-Hant", "ja", "ko"]
MANUAL_CATALOGS = {"Localizable.xcstrings", "AppShortcuts.xcstrings"}

# A printf-style specifier, with an optional position (`%2$lld`), or a substitution (`%#@name@`).
SPEC = re.compile(
    r"%(?:(?P<pos>\d+)\$)?"
    r"(?:#@(?P<sub>[A-Za-z0-9_]+)@"
    r"|[-+ #0']*\d*(?:\.\d+)?(?P<len>hh|h|ll|l|q|z|t|j|L)?(?P<conv>[@dDiuUxXoOfFeEgGaAcCsSp%]))"
)
SHORTCUT_PLACEHOLDER = re.compile(r"\$\{[A-Za-z0-9_]+\}")
INTEGER = set("dDiuUxXoOcC")


def arguments(text, substitutions):
    """The set of (argument number, type) a format string uses."""
    found = set()
    next_index = 1
    for m in SPEC.finditer(text):
        if m.group("conv") == "%":
            continue
        if m.group("sub"):
            sub = substitutions.get(m.group("sub"))
            if sub is None:
                raise ValueError(f"unknown substitution {m.group('sub')!r}")
            found.add((int(sub["argNum"]), normalize(sub["formatSpecifier"])))
            continue
        if m.group("pos"):
            index = int(m.group("pos"))
        else:
            index = next_index
            next_index += 1
        found.add((index, normalize((m.group("len") or "") + m.group("conv"))))
    return found


def normalize(spec):
    conv = spec[-1]
    length = spec[:-1]
    if conv in INTEGER:
        return (length or "") + "d"
    return conv


def forms(unit):
    """Every text of a localization, as (label, text, substitutions)."""
    subs = unit.get("substitutions", {})
    out = []
    if "stringUnit" in unit:
        out.append(("", unit["stringUnit"], subs))
    for kind, cases in unit.get("variations", {}).items():
        for case, inner in cases.items():
            for label, su, s in forms(inner):
                out.append((f"{kind}.{case}{label}", su, {**subs, **s}))
    return out


def english_reference(key, entry):
    """English text and substitutions to compare against: the `other` plural form if any."""
    en = entry.get("localizations", {}).get("en")
    if not en:
        return key, {}
    subs = en.get("substitutions", {})
    if "stringUnit" in en:
        return en["stringUnit"]["value"], subs
    plural = en.get("variations", {}).get("plural", {})
    other = plural.get("other", {}).get("stringUnit")
    if other:
        return other["value"], subs
    return key, subs


def check_catalog(path):
    problems = []
    catalog = json.loads(path.read_text(encoding="utf-8"))
    strings = catalog["strings"]
    for key, entry in strings.items():
        # Hand-kept catalogs: "manual" keeps Xcode's background sync from marking keys stale.
        if path.name in MANUAL_CATALOGS and entry.get("extractionState") != "manual":
            problems.append(f"{key!r}: extractionState is {entry.get('extractionState')!r}, not 'manual'")
        if entry.get("shouldTranslate") is False:
            continue
        ref_text, ref_subs = english_reference(key, entry)
        try:
            ref_args = arguments(ref_text, ref_subs)
        except ValueError as e:
            problems.append(f"{key!r} (en): {e}")
            continue
        ref_shortcut = sorted(SHORTCUT_PLACEHOLDER.findall(ref_text))
        ref_bold = ref_text.count("**")
        locs = entry.get("localizations", {})
        for lang in LANGUAGES:
            unit = locs.get(lang)
            if unit is None:
                problems.append(f"{key!r}: no {lang}")
                continue
            texts = forms(unit)
            if not texts:
                problems.append(f"{key!r} ({lang}): no text")
            for label, su, subs in texts:
                where = f"{key!r} ({lang}{' ' + label if label else ''})"
                if su.get("state") != "translated":
                    problems.append(f"{where}: state is {su.get('state')!r}")
                value = su.get("value", "")
                if not value.strip():
                    problems.append(f"{where}: empty")
                try:
                    args = arguments(value, subs)
                except ValueError as e:
                    problems.append(f"{where}: {e}")
                    continue
                if args != ref_args:
                    problems.append(f"{where}: arguments {sorted(args)} != English {sorted(ref_args)}")
                if sorted(SHORTCUT_PLACEHOLDER.findall(value)) != ref_shortcut:
                    problems.append(f"{where}: ${{...}} placeholders differ from English")
                if value.count("**") != ref_bold:
                    problems.append(f"{where}: ** markers differ from English")
    return len(strings), problems


def main():
    failed = False
    for name in CATALOGS:
        path = ROOT / "App" / "Trike" / f"{name}.xcstrings"
        count, problems = check_catalog(path)
        print(f"{name}.xcstrings: {count} keys, {len(problems)} problems")
        for p in problems:
            print(f"  {p}")
        failed = failed or bool(problems)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
