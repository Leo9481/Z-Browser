"""Lists the app text that has no translation yet.

Reads the .xcloc bundles `xcodebuild -exportLocalizations` writes (one per
language, each with an XLIFF file) and prints, per language, the text whose
translation is missing. Each language with gaps also gets a GitHub warning.
Exits 1 when anything is missing, including a language whose bundle or
XLIFF file isn't there at all, 0 otherwise.

    python3 scripts/localization/check_xcloc.py <folder with the .xcloc bundles>
"""
import glob
import os
import re
import sys
import xml.etree.ElementTree as ET

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from languages import LANGUAGES  # noqa: E402

NS = {"x": "urn:oasis:names:tc:xliff:document:1.2"}
# printf placeholders such as %@, %lld, %1$@ and %.1f, and %% itself.
SPECIFIER = re.compile(r"%(?:\d+\$)?[0-9.*+-]*(?:hh|h|ll|l|z|t|j)?[@dufegcsxXop%]")


def missing_in(xliff_path):
    """(file, id, source) of each unit without a usable translation."""
    tree = ET.parse(xliff_path)
    gaps = []
    for file_node in tree.getroot().findall("x:file", NS):
        original = file_node.get("original", "")
        for unit in file_node.iter("{%s}trans-unit" % NS["x"]):
            if unit.get("translate") == "no":
                continue
            source = unit.findtext("x:source", default="", namespaces=NS)
            if not any(c.isalpha() for c in SPECIFIER.sub("", source)):
                continue  # nothing to translate: empty, a number, a placeholder
            target = unit.find("x:target", NS)
            # All of the text, also around inline tags such as <g> or <x/>.
            text = "".join(target.itertext()).strip() if target is not None else None
            state = target.get("state") if target is not None else None
            if not text or state in ("new", "needs-translation"):
                gaps.append((original, unit.get("id", ""), source))
    return gaps


def main():
    folder = sys.argv[1]
    any_missing = False
    for language in LANGUAGES:
        bundle = os.path.join(folder, f"{language}.xcloc")
        xliffs = glob.glob(os.path.join(bundle, "Localized Contents", "*.xliff"))
        if not xliffs:
            any_missing = True
            print(f"::error::{language}: no {language}.xcloc with an XLIFF file in {folder}")
            continue
        gaps = []
        for xliff in xliffs:
            gaps.extend(missing_in(xliff))
        if not gaps:
            print(f"{language}: complete")
            continue
        any_missing = True
        print(f"::warning::{language}: {len(gaps)} texts have no translation and show in English")
        for original, unit_id, source in gaps:
            print(f"  {language} | {original} | {unit_id!r} | {source!r}")
    return 1 if any_missing else 0


if __name__ == "__main__":
    sys.exit(main())
