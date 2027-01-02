"""Prepare an unsigned community Xcode project with an operator's own identifiers."""
import argparse
from itertools import dropwhile
from pathlib import Path
import plistlib
import re
import shutil
import subprocess

SOURCE = Path(__file__).resolve().parents[1]
PLACEHOLDER = "org.example.boards.community"
TREES = ("LICENSE.txt", "ARTWORK.md", "THIRD_PARTY_LICENSES.txt", "THIRD_PARTY_NOTICES.md",
         "Configs", "Shared", "KanbanTasker.xcodeproj", "KanbanTasker", "KanbanTaskerTests",
         "KanbanTaskerWatch", "KanbanTaskerWatchTests", "KanbanTaskerWidgets", "KanbanTaskerWatchWidgets")


def prepare(bundle_id, output, apple):
    if (not re.fullmatch(r"[a-z][a-z0-9-]*(?:\.[a-z][a-z0-9-]*){2,}", bundle_id)
            or bundle_id.startswith(("johnsontech.", "com.johnsontech.", "org.example."))):
        raise ValueError("Supply your own lowercase reverse-DNS app identifier.")
    # A sibling checkout (../MyBoards) is valid. Never let recursive mkdir
    # walk back out of a named directory such as Private/../MyBoards.
    if output.name in {"", ".."} or ".." in dropwhile(lambda part: part == "..", output.parts):
        raise ValueError("Choose a new project directory without embedded '..' components.")
    project = SOURCE / "KanbanTasker.xcodeproj/project.pbxproj"
    defaults = (SOURCE / "Configs/Community.xcconfig").read_text()
    if ("KT_BUILD_PROFILE = BOARDS_COMMUNITY" not in defaults or PLACEHOLDER not in defaults
            or "$(KT_BUILD_PROFILE)" not in project.read_text()):
        raise ValueError("Run in an unmodified community project.")
    # Only tracked sources, never DerivedData, developer overrides or signing material.
    tracked = subprocess.check_output(["git", "ls-files", "-z", "--", *TREES], cwd=SOURCE)
    # Resolve the parent only. An existing final symlink must fail like any
    # other existing destination, even when its target is missing.
    display_path = output
    output.parent.mkdir(parents=True, exist_ok=True)
    output = output.parent.resolve(strict=True) / output.name
    output.mkdir(exist_ok=False)
    for rel in tracked.decode().rstrip("\0").split("\0"):
        src, target = SOURCE / rel, output / rel
        if src.is_symlink() or not src.resolve().is_relative_to(SOURCE) or ".local." in src.name:
            raise ValueError("Unexpected source entry: " + rel)
        target.parent.mkdir(parents=True, exist_ok=True)
        if src.suffix in {".pbxproj", ".entitlements", ".plist", ".xcconfig"} or rel in {
                "Shared/WidgetAgendaSnapshot.swift", "KanbanTasker/Models/Domain/KanbanModels.swift"}:
            text = src.read_text(encoding="utf-8").replace(PLACEHOLDER, bundle_id)
            text = text.replace("johnsontech.KanbanTasker.task", bundle_id + ".task")
            target.write_text(text, encoding="utf-8")
        else:
            shutil.copyfile(src, target)
    if apple:
        for name in ("KanbanTasker.entitlements", "KanbanTasker.mac.entitlements"):
            path = output / "KanbanTasker" / name
            entitlements = plistlib.loads(path.read_bytes())
            entitlements["com.apple.developer.applesignin"] = ["Default"]
            path.write_bytes(plistlib.dumps(entitlements))
    print("Open", display_path / "KanbanTasker.xcodeproj")
    print("Configure", display_path / "Configs/Overrides.local.xcconfig")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle_id")
    parser.add_argument("output", type=Path, help="A new local directory. Existing projects are never overwritten.")
    parser.add_argument("--apple", action="store_true", help="Include Sign in with Apple on iOS and macOS.")
    args = parser.parse_args()
    prepare(args.bundle_id, args.output, args.apple)
