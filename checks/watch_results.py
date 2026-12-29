"""Verify Xcode's summary of a watch-only test action."""

import json
import sys


def check_summary(summary):
    fields = ("totalTestCount", "passedTests", "failedTests", "skippedTests")
    if not isinstance(summary, dict) or any(
        type(summary.get(key)) is not int or summary[key] < 0 for key in fields
    ):
        raise ValueError("Missing or invalid watch test counts")
    total, passed, failed, skipped = (summary[key] for key in fields)
    counts = f"{passed} passed, {failed} failed, {skipped} skipped, {total} total"
    if total < passed + failed + skipped:
        raise ValueError(f"Inconsistent watch test counts ({counts})")
    if not passed and not failed:
        raise ValueError(f"No watch tests passed ({counts})")
    if summary.get("result") != "Passed" or failed:
        raise ValueError(f"Watch run did not pass ({counts})")
    return f"watchOS {counts}"


if __name__ == "__main__":
    try:
        print(check_summary(json.load(sys.stdin)))
    except ValueError as error:
        sys.exit(f"Could not verify watch tests. {error}")
