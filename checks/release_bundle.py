"""Check offline notice delivery and build path markers in a Release .app before distribution."""
import argparse
from pathlib import Path
import plistlib

ROOT = Path(__file__).resolve().parents[1]
NOTICES = ("LICENSE.txt", "THIRD_PARTY_LICENSES.txt", "THIRD_PARTY_NOTICES.md")


def verify_bundle(bundle: Path, prefixes=()):
    """Inspect a local bundle without launching it or dumping any binary contents."""
    mac = (bundle / "Contents").is_dir()
    info_dir = bundle / "Contents" if mac else bundle
    resources = info_dir / "Resources" if mac else bundle
    for name in NOTICES:
        target = resources / name
        if target.is_symlink() or not target.is_file() or target.read_bytes() != (ROOT / name).read_bytes():
            raise ValueError(f"{bundle.name} has a missing or changed {name}")
    info = plistlib.loads((info_dir / "Info.plist").read_bytes())
    executable = info["CFBundleExecutable"]
    if not executable or Path(executable).name != executable or executable in {".", ".."}:
        raise ValueError(f"{bundle.name} has an invalid executable name")
    binary = (info_dir / "MacOS" if mac else bundle) / executable
    if binary.is_symlink() or not binary.is_file():
        raise ValueError(f"{bundle.name} is missing its executable")
    contents = binary.read_bytes()
    if any(prefix.encode() in contents for prefix in prefixes):
        raise ValueError(f"{bundle.name} contains a local build path")


def verify_release(app: Path, prefixes=()):
    """The iOS target embeds a widget, the watch app and the watch widget."""
    if not app.is_dir() or app.suffix != ".app":
        raise ValueError("Pass an unpacked iOS or macOS application bundle")
    bundles = [app]
    if not (app / "Contents").is_dir():
        watch = app / "Watch/KanbanTaskerWatch.app"
        bundles.extend([app / "PlugIns/KanbanTaskerWidgets.appex", watch,
                        watch / "PlugIns/KanbanTaskerWatchWidgets.appex"])
    for bundle in bundles:
        if bundle.is_symlink() or not bundle.resolve().is_relative_to(app.resolve()):
            raise ValueError(f"Unexpected bundle location for {bundle.name}")
        verify_bundle(bundle, prefixes)
    return len(bundles)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--build-root", type=Path, action="append", default=[],
                        help="Additional original source or DerivedData directory to detect")
    args = parser.parse_args()
    paths = [ROOT, Path.home(), *args.build_root]
    markers = [str(path.resolve()) + "/" for path in paths if path.resolve().parent != path.resolve()]
    count = verify_release(args.app, markers)
    print(f"Verified {count} executable bundles and {count * len(NOTICES)} notices")
