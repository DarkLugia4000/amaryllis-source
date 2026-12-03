"""Maintained Amaryllis regression suites and shared test fixtures."""

from pathlib import Path

# Summary: Creates the checkout's .cache folder, which test modules use as the parent of their temporary directories.
# Python imports this package before any tests.* module, so the folder exists for every area run, single module
# run or fresh CI checkout, whichever test module loads first.
(Path(__file__).resolve().parent.parent / ".cache").mkdir(exist_ok=True)
