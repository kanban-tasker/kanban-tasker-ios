import unittest

from watch_results import check_summary


class WatchResultsTests(unittest.TestCase):
    def setUp(self):
        self.summary = dict(result="Passed", totalTestCount=24, passedTests=24, failedTests=0, skippedTests=0)

    def test_reports_executed_tests(self):
        self.assertIn("24 passed", check_summary(self.summary))
        self.assertIn("1 skipped", check_summary(dict(self.summary, passedTests=23, skippedTests=1)))

    def test_rejects_empty_or_skipped_only_selection(self):
        for skipped in (0, 24):
            with self.subTest(skipped=skipped), self.assertRaisesRegex(ValueError, "No watch tests passed"):
                check_summary(dict(self.summary, result="Unknown", totalTestCount=skipped, passedTests=0,
                                   skippedTests=skipped))

    def test_rejects_a_failed_action_even_when_some_tests_passed(self):
        for change in (dict(result="Failed"), dict(passedTests=23, failedTests=1)):
            with self.subTest(change=change), self.assertRaises(ValueError):
                check_summary(dict(self.summary, **change))

    def test_rejects_missing_or_malformed_counts(self):
        for value in (None, {}, dict(self.summary, passedTests=True), dict(self.summary, totalTestCount=1)):
            with self.subTest(value=value), self.assertRaises(ValueError):
                check_summary(value)


if __name__ == "__main__":
    unittest.main()
