"""Check CCX release history and local documentation links without building or going online."""

import json
from pathlib import Path
import re
import sys
from urllib.parse import unquote, urlsplit


ROOT = Path(__file__).resolve().parents[1]
GUIDES = ("README.md", "SECURITY.md", "CHANGELOG.md", "AGENTS.md")
NOTES = "App/Resources/ReleaseNotes.json"


def check_history(changelog):
    project = (ROOT / "project.yml").read_text(encoding="utf-8")
    versions = re.findall(r"""^\s*MARKETING_VERSION:\s*["']?(\d+\.\d+\.\d+)["']?\s*$""", project, re.M)
    if len(versions) != 1:
        raise ValueError("Expected one MARKETING_VERSION in project.yml")

    headings = re.findall(r"^## \[(\d+\.\d+\.\d+)\] - (\d{4}-\d{2}-\d{2})$", changelog, re.M)
    entries = json.loads((ROOT / NOTES).read_text(encoding="utf-8"))["entries"]
    catalog = [(entry["version"], entry["date"]) for entry in entries]
    if not headings or headings[0][0] != versions[0]:
        raise ValueError(f"Expected {versions[0]} as the first version in CHANGELOG.md")
    if len({version for version, _ in headings}) != len(headings):
        raise ValueError("Duplicate version in CHANGELOG.md")
    if len(headings) != len(catalog):
        raise ValueError(f"CHANGELOG.md has {len(headings)} versions and {NOTES} has {len(catalog)}")
    for heading, entry in zip(headings, catalog):
        if heading != entry:
            raise ValueError(f"Release mismatch in CHANGELOG.md {heading} and {NOTES} {entry}")
    return len(headings)


def check_links(guides):
    # Root guides use inline links and plain ATX headings. Only inspect local destinations.
    anchors = {}
    for name, body in guides.items():
        headings = re.findall(r"^#{1,6} +(.+)$", body, re.M)
        anchors[name] = {re.sub(r"[^\w -]", "", h.lower()).replace(" ", "-") for h in headings}

    for name, body in guides.items():
        for raw in re.findall(r"\[[^\]\n]*\]\(([^)\s]+)\)", body):
            link = urlsplit(raw)
            if link.scheme or link.netloc:
                continue
            path = unquote(link.path) or name
            target = (ROOT / path).resolve()
            if ROOT not in target.parents or not target.exists():
                raise ValueError(f"Broken local link in {name} ({raw})")
            key = target.relative_to(ROOT).as_posix()
            if link.fragment and key in anchors and unquote(link.fragment) not in anchors[key]:
                raise ValueError(f"Missing heading in link from {name} ({raw})")


def main():
    guides = {name: (ROOT / name).read_text(encoding="utf-8") for name in GUIDES}
    releases = check_history(guides["CHANGELOG.md"])
    check_links(guides)
    print(f"Checked local links in {len(guides)} guides and matched {releases} releases.")


if __name__ == "__main__":
    try:
        main()
    except (KeyError, OSError, TypeError, ValueError) as error:
        sys.exit(f"Documentation check failed. {error}")
