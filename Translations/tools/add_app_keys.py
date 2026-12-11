"""Insert new strings into the app's Localizable.xcstrings, the way this repo edits it.

The app catalog is plain JSON (`json.dumps(catalog, indent=2, ensure_ascii=False) + "\\n"`), so a
new key is a load, an insert and a dump. Run `git diff --numstat` afterwards: insertions only.

Input on stdin: a JSON array of entries

    {"key": "More Actions", "comment": "...", "de": "...", "es": "...", "fr": "...", "it": "...", "nl": "..."}

A stable-ID key (`String(localized: "a11y.x", defaultValue: "X")`) also carries `"en": "X"`. It gets
the `extracted_with_value` shape every such key has and needs `english_hashes.py --write` after.
An English-as-key entry (a bare SwiftUI literal) has no English unit and no hash row.

Usage:
    python3 Translations/tools/add_app_keys.py [catalog-path] < entries.json
"""
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from sync_catalogs import insert_in_place  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
CATALOG = os.path.join(ROOT, "YourPods", "YourPods", "Localizable.xcstrings")
LOCALES = ("de", "es", "fr", "it", "nl")

# Supported conversion syntax is intentionally small and explicit: printf-style positional
# indexes, `- + # 0 '` flags, numeric width/precision, lengths (`hh h l ll j z t L` where valid),
# and the conversions `@ d i u o x X f F e E g G a A`. `%s` and dynamic `*` width/precision are
# not supported. Compatibility compares conversion plus length, not presentation flags/width/precision.
# `%%` is a literal percent. A percent followed by prose punctuation/whitespace (or at end of text)
# is also literal. Conversion-like syntax we cannot parse or do not support fails closed.
_FORMAT = re.compile(
    r"%(?:[0-9]+\$)?[-+#0']*(?:[0-9]+)?(?:\.[0-9]+)?"
    r"(?:hh|h|ll|l|j|z|t|L)?(?P<conversion>[@diuoxXfFeEgGaAs])"
)
_SUPPORTED = frozenset("@diuoxXfFeEgGaA")


def specifiers(text):
    """Return canonical conversion+length tokens, ignoring position and presentation.

    For example `%1$08u` and `%u` both count as `%u`; `%2$.2f` and `%f` both count as `%f`.
    Unknown conversion-like syntax such as `%s` or `%1$q` raises ValueError instead of vanishing.
    Literal `%%`, ordinary prose percentages such as `100% done`, and a trailing `100%` count as
    no argument.
    """
    found = []
    i = 0
    while i < len(text):
        if text[i] != "%":
            i += 1
            continue
        if i + 1 == len(text):
            i += 1
            continue
        if text[i + 1] == "%":
            i += 2
            continue

        match = _FORMAT.match(text, i)
        if match:
            conversion = match.group("conversion")
            end = match.end()
            if conversion not in _SUPPORTED:
                raise ValueError(f"unsupported conversion {text[i:end]!r}")
            prefix = text[i:match.start("conversion")]
            length = prefix[-2:] if prefix.endswith(("hh", "ll")) else prefix[-1:] if prefix.endswith(("h", "l", "j", "z", "t", "L")) else ""
            if conversion == "@":
                valid_lengths = {""}
            elif conversion in "diuoxX":
                valid_lengths = {"", "hh", "h", "l", "ll", "j", "z", "t"}
            else:
                valid_lengths = {"", "l", "L"}
            if length not in valid_lengths:
                raise ValueError(f"unsupported conversion {text[i:end]!r}")
            found.append(f"%{length}{conversion}")
            i = end
            continue

        next_char = text[i + 1]
        conversion_like = (
            next_char.isalnum()
            or next_char in "*-$+#0'"
            or (next_char == "." and i + 2 < len(text) and text[i + 2].isdigit())
            or (next_char == " " and i + 2 < len(text) and (text[i + 2].isdigit() or text[i + 2] in "*+$#0'"))
        )
        if conversion_like:
            raise ValueError(f"unsupported conversion syntax near {text[i:i + 12]!r}")
        i += 1
    return sorted(found)


def problems(entry, existing):
    """Everything wrong with one entry, as readable lines."""
    key = entry.get("key", "")
    if not key:
        return ["an entry has no key"]
    out = []
    if key in existing:
        out.append(f"{key!r}: already in the catalog (this tool only inserts)")
    if not entry.get("comment", "").strip():
        out.append(f"{key!r}: empty translator comment")
    expected = specifiers(entry.get("en", key))
    for locale in LOCALES:
        text = entry.get(locale, "")
        if not text.strip():
            out.append(f"{key!r}: no {locale} translation")
        elif specifiers(text) != expected:
            out.append(f"{key!r}: {locale} specifiers {specifiers(text)} != {expected}")
    return out


def _unit(value, state):
    return {"stringUnit": {"state": state, "value": value}}


def build(entry):
    """The catalog entry, in the key order Xcode writes."""
    built = {"comment": entry["comment"]}
    localizations = {}
    if "en" in entry:
        built["extractionState"] = "extracted_with_value"
        localizations["en"] = _unit(entry["en"], "new")
    for locale in LOCALES:
        localizations[locale] = _unit(entry[locale], "translated")
    built["localizations"] = localizations
    return built


def add(catalog, entries):
    """Insert `entries` into `catalog`. Raises ValueError listing every problem; changes nothing then."""
    existing = catalog["strings"]
    issues = [line for entry in entries for line in problems(entry, existing)]
    keys = [entry["key"] for entry in entries if entry.get("key")]
    issues += [f"{key!r}: listed twice" for key in sorted({k for k in keys if keys.count(k) > 1})]
    if issues:
        raise ValueError("\n".join(issues))
    for entry in entries:
        existing[entry["key"]] = build(entry)
    catalog["strings"] = insert_in_place(existing, keys)
    return catalog


def dump(catalog):
    return json.dumps(catalog, indent=2, ensure_ascii=False) + "\n"


def main(argv):
    path = argv[1] if len(argv) > 1 else CATALOG
    with open(path, encoding="utf-8") as handle:
        raw = handle.read()
    catalog = json.loads(raw)
    if dump(catalog) != raw:
        sys.exit(f"{path} is not in plain-JSON form (indent=2, ensure_ascii=False, trailing newline); "
                 "stop and report. Never rewrite it through Xcode or xcstrings.write.")
    entries = json.load(sys.stdin)
    try:
        catalog = add(catalog, entries)
    except ValueError as error:
        sys.exit(str(error))
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(dump(catalog))
    print(f"added {len(entries)} keys to {os.path.relpath(path, ROOT)}")


if __name__ == "__main__":
    main(sys.argv)
