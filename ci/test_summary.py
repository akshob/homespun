# SPDX-License-Identifier: Apache-2.0
from contextlib import redirect_stdout
from io import StringIO
import json
import os
from pathlib import Path
import runpy
import shutil
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from uuid import uuid4


class SummaryTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(__file__).resolve().parents[1] / "ci-results" / f"summary-test-{uuid4().hex}"
        self.root.mkdir(parents=True)
        (self.root / "probe.xcresult").mkdir()

    def tearDown(self):
        shutil.rmtree(self.root)

    def report(self, summary, nodes=None):
        output = self.root / "output"
        script = Path(__file__).with_name("summary.py")

        def xcrun(command, **_):
            payload = summary if command[4] == "summary" else {"testNodes": nodes or []}
            return SimpleNamespace(stdout=payload if isinstance(payload, str) else json.dumps(payload))

        text = StringIO()
        with patch("sys.argv", [str(script), str(self.root)]), \
             patch.dict(os.environ, {"GITHUB_OUTPUT": str(output), "GITHUB_STEP_SUMMARY": ""}), \
             patch("subprocess.run", side_effect=xcrun), redirect_stdout(text):
            runpy.run_path(str(script), run_name="__main__")
        return text.getvalue(), output.read_text()

    def test_flaky_pass_keeps_full_diagnostics(self):
        text, output = self.report({"passedTests": 1}, [{
            "nodeType": "Test Case", "name": "testViewer", "result": "Passed",
            "children": [{"nodeType": "Repetition", "result": "Failed"},
                         {"nodeType": "Repetition", "result": "Passed"}],
        }])
        self.assertIn("testViewer", text)
        self.assertIn("flaky (failed, then passed", text)
        self.assertEqual(output, "has_test_issues=true\n")

    def test_clean_pass_does_not_keep_full_diagnostics(self):
        _, output = self.report({"passedTests": 1})
        self.assertEqual(output, "has_test_issues=false\n")

    def test_failed_empty_and_unreadable_results_keep_diagnostics(self):
        for summary in ({"failedTests": 1}, {"passedTests": 0}, "interrupted result"):
            with self.subTest(summary=summary):
                (self.root / "output").unlink(missing_ok=True)
                _, output = self.report(summary)
                self.assertEqual(output, "has_test_issues=true\n")


if __name__ == "__main__":
    unittest.main()
