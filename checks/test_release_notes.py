"""Check the Git invocation used by the source release workflow."""
from pathlib import Path
import runpy
import unittest
from unittest.mock import patch


class ReleaseNotesTests(unittest.TestCase):
    def test_repository_path_stays_out_of_git_arguments(self):
        script = Path(__file__).resolve().parents[1] / "scripts/release-notes.py"
        git = runpy.run_path(str(script))["git"]
        repo = Path("--checkout with spaces")
        with patch("subprocess.check_output", return_value="revision\n") as run:
            self.assertEqual(git(repo, "rev-parse", "HEAD"), "revision")
        run.assert_called_once_with(["git", "--no-replace-objects", "rev-parse", "HEAD"],
                                    cwd=repo, text=True, encoding="utf-8")
