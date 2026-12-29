import plistlib
from pathlib import Path
import shutil
import tempfile
import unittest

from release_bundle import NOTICES, ROOT, verify_release


class ReleaseBundleTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.app = Path(scratch.name) / "Test.app"

    def populate(self, folder, mac=False):
        base = folder / "Contents" if mac else folder
        res = base / "Resources" if mac else base
        binary = base / "MacOS" if mac else base
        res.mkdir(parents=True)
        binary.mkdir(exist_ok=True)
        (base / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Test"}))
        (binary / "Test").write_bytes(b"example")
        for name in NOTICES:
            shutil.copyfile(ROOT / name, res / name)

    def test_mac_requires_matching_text_and_a_clean_executable(self):
        self.populate(self.app, mac=True)
        self.assertEqual(verify_release(self.app), 1)
        (self.app / "Contents/MacOS/Test").write_bytes(b"test /tmp/local-project/main.swift")
        with self.assertRaisesRegex(ValueError, "build path"):
            verify_release(self.app, ["/tmp/local-project/"])
        (self.app / "Contents/Resources/LICENSE.txt").write_text("incomplete")
        with self.assertRaisesRegex(ValueError, "LICENSE.txt"):
            verify_release(self.app)

    def test_ios_requires_both_widgets_and_the_watch_notices(self):
        watch = self.app / "Watch/KanbanTaskerWatch.app"
        widget = watch / "PlugIns/KanbanTaskerWatchWidgets.appex"
        for bundle in (self.app, self.app / "PlugIns/KanbanTaskerWidgets.appex", watch):
            self.populate(bundle)
        with self.assertRaisesRegex(ValueError, "KanbanTaskerWatchWidgets"):
            verify_release(self.app)
        self.populate(widget)
        self.assertEqual(verify_release(self.app), 4)
        (widget / "THIRD_PARTY_NOTICES.md").unlink()
        with self.assertRaisesRegex(ValueError, "THIRD_PARTY_NOTICES"):
            verify_release(self.app)


if __name__ == "__main__":
    unittest.main()
