"""Check the native comparison driver without compiling a Swift or Zig binary."""
import contextlib
import io
import json
import subprocess
import unittest
from unittest.mock import patch

import bench_compare as bench


class SwiftComparison(unittest.TestCase):
    def replay(self, *options, change=None):
        calls = []
        def runner(argv, **kwargs):
            calls.append(argv[0])
            engine = argv[argv.index("--engine") + 1]
            row = dict(workload="counter", hardfork="OSAKA", mode="warm", engine=engine,
                       gas_used=21000, status="ok", success=True, output_hex="0x",
                       median_ns=123, sample_count=15, samples=15)
            if argv[0] == "swift" and change:
                row.update(change)
            return subprocess.CompletedProcess(argv, 0, json.dumps(row), "")

        output = io.StringIO()
        args = ["bench_compare.py", "--workloads", "cases", "--swift", "swift", "--zig", "zig",
                "--modes", "warm", *options]
        with patch("sys.argv", args), patch.object(bench.os, "listdir", return_value=["counter.json"]), \
                patch.object(bench.subprocess, "run", runner), contextlib.redirect_stdout(output), \
                contextlib.redirect_stderr(output), self.assertRaises(SystemExit) as exit:
            bench.main()
        return exit.exception.code, calls, output.getvalue()

    def test_interleaved_before_and_after(self):
        code, calls, output = self.replay("--before", "old", "--rounds", "2")
        self.assertEqual(code, 0)
        self.assertEqual(calls, ["zig", "swift", "old", "old", "swift", "zig"])
        self.assertIn("mismatches=0", output)

    def test_never_compare_a_runner_with_itself(self):
        for name in ["guillotine", "before", "guillotine-swift,guillotine-swift"]:
            with self.subTest(engine=name):
                code, calls, _ = self.replay("--engines", name, "--before", "old")
                self.assertEqual((code, calls), (2, []))

    def test_insufficient_or_invalid_timings_cannot_earn_a_speedup(self):
        for change in [dict(samples=14, sample_count=14), dict(median_ns=True), dict(gas_used=21001)]:
            with self.subTest(change=change):
                code, _, output = self.replay(change=change)
                self.assertEqual(code, 1)
                self.assertIn("MISMATCH", output)
                self.assertNotIn("geomean", output)


if __name__ == "__main__":
    unittest.main()
