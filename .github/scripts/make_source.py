"""Builds the app source (AltStore's format) that sideloading apps add by URL.

It lists every published release that has an unsigned .ipa, newest first,
so a sideloading app shows Z-Browser and offers each new version as an
update. Standard library only.

    python3 make_source.py --releases releases.json --repo owner/name \
        --project ios/project.yml --entitlements ios/ZenCompanion/ZenCompanion.entitlements \
        --out source.json

`releases.json` is the GitHub API's list of releases
(`gh api repos/owner/name/releases --paginate`).
"""
import argparse
import json
import plistlib
import re
import sys

BUNDLE_ID = "io.github.leo9481.zenbrowser"
MIN_OS = "17.0"
TINT = "#2D4440"
SUBTITLE = "A Zen-style browser for iPhone and iPad."
DESCRIPTION = (
    "Z-Browser is a full web browser that brings your Zen spaces, tabs and "
    "Essentials to the phone, synced with your Firefox account.\n\n"
    "• Tab overview with Essentials, private tabs behind Face ID\n"
    "• Built-in ad and tracker blocking\n"
    "• A VPN for the browser only (WireGuard)\n"
    "• Reader mode, page translation, dark mode for websites\n"
    "• Send tabs to your other devices, save to Raindrop.io\n"
    "• iPad layouts\n\n"
    "When signing, turn on Document Browser (Capabilities) and "
    "Fix Files import (App ID) (Signing options)."
)


def privacy_strings(project_path):
    """The app's usage descriptions, as written in project.yml (first target)."""
    found = {}
    pattern = re.compile(r"^\s+(NS\w+UsageDescription):\s*(.+?)\s*$")
    with open(project_path, encoding="utf-8") as f:
        for line in f:
            match = pattern.match(line)
            if match and match.group(1) not in found:
                found[match.group(1)] = match.group(2).strip("\"'")
    return found


def entitlements(path):
    with open(path, "rb") as f:
        return sorted(plistlib.load(f).keys())


def notes(release, version):
    """The release's notes from its "New in" section on, without the install
    guide above it, which a sideloading app has no use for."""
    body = (release.get("body") or "").replace("\r\n", "\n").strip()
    match = re.search(r"^#+\s*New in\b.*$", body, flags=re.MULTILINE | re.IGNORECASE)
    if match:
        body = body[match.end():].strip()
    return body or release.get("name") or version


def versions(releases, repo):
    result = []
    published = [r for r in releases if not r.get("draft") and not r.get("prerelease")]
    published.sort(key=lambda r: r.get("published_at") or "", reverse=True)
    for release in published:
        ipa = next(
            (a for a in release.get("assets", []) if a["name"].endswith("-unsigned.ipa")),
            None,
        )
        if ipa is None:
            continue
        version = re.sub(r"^v", "", release["tag_name"])
        result.append({
            "version": version,
            "date": release["published_at"],
            "localizedDescription": notes(release, version),
            "downloadURL": ipa["browser_download_url"],
            "size": ipa["size"],
            "minOSVersion": MIN_OS,
        })
    return result


def build(releases, repo, project_path, entitlements_path):
    site = f"https://github.com/{repo}"
    icon = f"https://raw.githubusercontent.com/{repo}/main/.github/assets/source/icon.png"
    app_versions = versions(releases, repo)
    if not app_versions:
        sys.exit("No published release with an unsigned .ipa")
    latest = app_versions[0]
    app = {
        "name": "Z-Browser",
        "bundleIdentifier": BUNDLE_ID,
        "developerName": repo.split("/")[0],
        "subtitle": SUBTITLE,
        "localizedDescription": DESCRIPTION,
        "iconURL": icon,
        "tintColor": TINT,
        "category": "utilities",
        "versions": app_versions,
        "appPermissions": {
            "entitlements": entitlements(entitlements_path),
            "privacy": privacy_strings(project_path),
        },
        # The same newest version in the older flat form, which some
        # sideloading apps still read instead of `versions`.
        "version": latest["version"],
        "versionDate": latest["date"],
        "versionDescription": latest["localizedDescription"],
        "downloadURL": latest["downloadURL"],
        "size": latest["size"],
    }
    return {
        "name": "Z-Browser",
        "identifier": f"{BUNDLE_ID}.source",
        "subtitle": SUBTITLE,
        "iconURL": icon,
        "website": site,
        "tintColor": TINT,
        "apps": [app],
        "news": [],
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--releases", required=True)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--project", required=True)
    parser.add_argument("--entitlements", required=True)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()
    with open(args.releases, encoding="utf-8") as f:
        releases = json.load(f)
    source = build(releases, args.repo, args.project, args.entitlements)
    with open(args.out, "w", encoding="utf-8") as f:
        json.dump(source, f, indent=2, ensure_ascii=False)
        f.write("\n")
    print(f"{args.out}: {len(source['apps'][0]['versions'])} version(s), newest {source['apps'][0]['version']}")


if __name__ == "__main__":
    main()
