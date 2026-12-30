"""Check the default installation and scheme boundaries without signing or opening Xcode."""
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / "KanbanTasker.xcodeproj"
CONFIGS = ROOT / "Configs"


class InstallationTests(unittest.TestCase):
    def test_defaults_and_ignored_opt_in(self):
        defaults = (CONFIGS / "Community.xcconfig").read_text()
        self.assertIn("KT_BUILD_PROFILE = BOARDS_COMMUNITY", defaults)
        self.assertIn("KT_PROFILE_REQUIREMENT = KT_REQUIRE_INDEPENDENT", defaults)
        self.assertIn("boards.example.invalid", defaults)
        subprocess.run(["git", "check-ignore", "-q", "Configs/Profile.local.xcconfig"],
                       cwd=ROOT, check=True)
        project = (PROJECT / "project.pbxproj").read_text()
        self.assertEqual(project.count("$(KT_BUILD_PROFILE) $(KT_PROFILE_REQUIREMENT)"), 4)
        self.assertEqual(project.count("$(KT_ENTITLEMENTS_ROOT)/"), 20)
        self.assertEqual(project.count("$(KT_TEAM_ID)"), 20)
        for name in ("Debug", "PlayLocal", "Staging", "Release"):
            includes = (CONFIGS / (name + ".xcconfig")).read_text().splitlines()
            self.assertEqual([line for line in includes if line.startswith("#include")], [
                '#include "Community.xcconfig"', f'#include? "{name}.local.xcconfig"',
                '#include? "Profile.local.xcconfig"'])
            # The project must supply the profile to extensions and tests, too.
            settings = re.findall(r"isa = XCBuildConfiguration;\s+baseConfigurationReference = "
                                  r"\w+ /\* (\w+)\.xcconfig \*/;\s+buildSettings = \{([^}]+)", project)
            self.assertEqual(sum(config == name and "$(KT_BUILD_PROFILE)" in block
                                 for config, block in settings), 1)

    def test_archive_configuration_is_deliberate(self):
        for scheme, run, archive in (
            ("KanbanTasker", "Debug", "Release"),
            ("KanbanTaskerWatch", "Debug", "Release"),
            ("KanbanTasker Staging", "Staging", "Staging"),
            ("KanbanTasker Play Local", "PlayLocal", "PlayLocal"),
        ):
            root = ET.parse(PROJECT / "xcshareddata/xcschemes" / (scheme + ".xcscheme"))
            self.assertEqual(root.find("LaunchAction").get("buildConfiguration"), run)
            self.assertEqual(root.find("ArchiveAction").get("buildConfiguration"), archive)
            self.assertIsNone(root.find(".//StoreKitConfigurationFileReference"))

    def test_generated_project_does_not_inherit_local_settings(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "app"
            identifier = "org.fixture.board"
            subprocess.run([sys.executable, ROOT / "checks/independent-project.py", identifier, output],
                           check=True, stdout=subprocess.DEVNULL)
            self.assertFalse(list(output.rglob("*.local.xcconfig")))
            defaults = (output / "Configs/Community.xcconfig").read_text()
            self.assertIn("KT_APP_ID = " + identifier, defaults)
            self.assertIn("KT_BUILD_PROFILE = BOARDS_COMMUNITY", defaults)
            self.assertIn("KT_APP_SCHEME = boards-apple", defaults)
            self.assertIn("group." + identifier, (output / "Shared/WidgetAgendaSnapshot.swift").read_text())
            entitlements = list(output.glob("*/*.entitlements"))
            self.assertEqual(len(entitlements), 5)
            for path in entitlements:
                caps = plistlib.loads(path.read_bytes())
                self.assertEqual(caps["com.apple.security.application-groups"], ["group." + identifier])
                self.assertNotIn("com.apple.developer.applesignin", caps)
            watch = plistlib.loads((output / "KanbanTaskerWatch/Info.plist").read_bytes())
            self.assertEqual(watch["WKCompanionAppBundleIdentifier"], "$(KT_APP_ID)")


if __name__ == "__main__":
    unittest.main()
