"""Lists the app text that has no translation yet.

Reads the .xcloc bundles `xcodebuild -exportLocalizations` writes (one per
language, each with an XLIFF file) and prints, per language, the text whose
translation is missing. Each language with gaps also gets a GitHub warning.
Exits 1 when anything is missing, 0 otherwise.

    python3 scripts/localization/check_xcloc.py <folder with the .xcloc bundles>
"""
import glob
import os
import sys
import xml.etree.ElementTree as ET

NS = {"x": "urn:oasis:names:tc:xliff:document:1.2"}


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
            if not any(c.isalpha() for c in source.replace("%lld", "").replace("%@", "")):
                continue  # nothing to translate: empty, a number, a placeholder
            target = unit.find("x:target", NS)
            text = target.text if target is not None else None
            state = target.get("state") if target is not None else None
            if not text or state in ("new", "needs-translation"):
                gaps.append((original, unit.get("id", ""), source))
    return gaps


def main():
    folder = sys.argv[1]
    any_missing = False
    for bundle in sorted(glob.glob(os.path.join(folder, "*.xcloc"))):
        language = os.path.splitext(os.path.basename(bundle))[0]
        if language == "en":
            continue
        gaps = []
        for xliff in glob.glob(os.path.join(bundle, "Localized Contents", "*.xliff")):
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
