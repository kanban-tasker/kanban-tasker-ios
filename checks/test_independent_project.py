"""Check the source tree a developer actually opens in Xcode."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class IndependentProjectTests(unittest.TestCase):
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
