"""Check the source tree a developer actually opens in Xcode."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


GENERATOR = Path(__file__).with_name("independent-project.py").resolve()


class IndependentProjectTests(unittest.TestCase):
    def test_rejects_backtracking_before_creating_any_directories(self):
        with tempfile.TemporaryDirectory() as temp:
            result = subprocess.run([sys.executable, GENERATOR, "org.fixture.board",
                                     "Private/../unintended"], cwd=temp, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(list(Path(temp).iterdir()), [])

    def test_allows_a_fresh_sibling_but_never_reuses_it(self):
        with tempfile.TemporaryDirectory() as temp:
            work = Path(temp) / "work"
            work.mkdir()
            command = [sys.executable, GENERATOR, "org.fixture.board", "../Private/My Boards"]
            subprocess.run(command, cwd=work, check=True, stdout=subprocess.DEVNULL)
            project = Path(temp) / "Private/My Boards/KanbanTasker.xcodeproj/project.pbxproj"
            self.assertTrue(project.is_file())
            project.write_text("local edits")
            result = subprocess.run(command, cwd=work, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(project.read_text(), "local edits")

    def test_rejects_dangling_destination_link(self):
        with tempfile.TemporaryDirectory() as temp:
            target = Path(temp) / "unintended"
            destination = Path(temp) / "client"
            try:
                destination.symlink_to(target, target_is_directory=True)
            except OSError as error:
                self.skipTest(f"Cannot create directory links on this host: {error}")
            result = subprocess.run([sys.executable, GENERATOR, "org.fixture.board", destination],
                                    cwd=temp, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(target.exists())
            self.assertTrue(destination.is_symlink())

    def test_artwork_terms_travel_with_copied_sources(self):
        root = Path(__file__).resolve().parents[1]
        terms = (root / "ARTWORK.md").read_bytes()
        paths = [line[3:-1] for line in terms.decode().splitlines()
                 if line.startswith("- `") and line.endswith(".png`")]
        self.assertTrue(paths)
        for flags in ([], ["--apple"]):
            with self.subTest(flags=flags), tempfile.TemporaryDirectory() as temp:
                destination = Path(temp) / "client"
                subprocess.run([sys.executable, "checks/independent-project.py",
                                "org.fixture.kanban", str(destination), *flags],
                               cwd=root, check=True, stdout=subprocess.DEVNULL)
                self.assertEqual((destination / "ARTWORK.md").read_bytes(), terms)
                for path in paths:
                    self.assertTrue((root / path).resolve().is_relative_to(root))
                    self.assertEqual((destination / path).read_bytes(), (root / path).read_bytes())
