#!/usr/bin/env python3
"""Unit tests for scripts/mutation-check.py."""

import datetime as dt
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parent / "mutation-check.py"
SPEC = importlib.util.spec_from_file_location("mutation_check", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
MC = importlib.util.module_from_spec(SPEC)
sys.modules["mutation_check"] = MC
SPEC.loader.exec_module(MC)


class MutationCheckTests(unittest.TestCase):
    def test_extracts_guard_if_early_return_and_standalone_call(self) -> None:
        source = """\
struct Demo {
    func work(flag: Bool, items: [Int]) -> Int {
        guard !items.isEmpty else {
            return 0
        }
        if flag {
            return 1
        }
        if items.count > 2 {
            logStep()
        } else {
            fallback()
        }
        if items.first == 9 {
            return 9
        }
        notifyStart()
        return items.count
    }

    func logStep() {}
    func fallback() {}
    func notifyStart() {}
}
"""
        added = set(range(1, len(source.splitlines()) + 1))
        mutants, errors = MC.extract_mutants_for_file("Sources/BarTune/Demo.swift", source, added)
        self.assertEqual(errors, [])

        kinds_and_lines = [(m.kind, m.start_line, m.end_line) for m in mutants]
        self.assertEqual(
            kinds_and_lines,
            [
                ("guard", 3, 5),
                ("if", 6, 8),
                ("if", 9, 9),
                ("standalone_call", 12, 12),
                ("if", 14, 16),
                ("standalone_call", 17, 17),
            ],
        )

        # Verify line numbers are preserved after applying a mutant.
        m0 = mutants[0]
        mutated = source[: m0.start_offset] + m0.replacement + source[m0.end_offset :]
        self.assertEqual(len(mutated.splitlines()), len(source.splitlines()))
        self.assertNotIn("guard !items.isEmpty", mutated)

    def test_skips_guard_let_and_availability_if_and_implicit_return(self) -> None:
        source = """\
struct Demo {
    func convert(x: Int?) -> Int {
        guard let x else { return 0 }
        if #available(macOS 14, *) {
            return x + 1
        }
        return x
    }

    func helper(_ values: [Int]) -> [String] {
        values.map { item in
            String(item)
        }
    }
}
"""
        added = set(range(1, len(source.splitlines()) + 1))
        mutants, errors = MC.extract_mutants_for_file("Sources/BarTune/Demo.swift", source, added)
        self.assertEqual(errors, [])
        # `guard let` and `if #available` header and `values.map` closure body are skipped;
        # the early return inside `if #available` is kept since `return x` follows it.
        self.assertEqual([(m.kind, m.start_line) for m in mutants], [("early_return", 5)])

    def test_early_return_inside_existing_if_is_extracted_when_not_covered(self) -> None:
        source = """\
struct Demo {
    func check(_ flag: Bool) {
        if flag {
            return
        }
        doMore()
    }
    func doMore() {}
}
"""
        mutants, errors = MC.extract_mutants_for_file("Sources/BarTune/Demo.swift", source, {4})
        self.assertEqual(errors, [])
        self.assertEqual([(m.kind, m.start_line) for m in mutants], [("early_return", 4)])

    def test_mutation_exempt_valid_preceding_and_inline_and_expired_and_malformed(self) -> None:
        future = (dt.date.today() + dt.timedelta(days=30)).isoformat()
        past = (dt.date.today() - dt.timedelta(days=1)).isoformat()
        source = f"""\
struct Demo {{
    func f() {{
        // mutation-exempt: logging only, expires {future}, approved by @TrigrD3
        logA()
        logB() // mutation-exempt: telemetry, expires {future}, approved by @TrigrD3
        logC() // mutation-exempt: stale, expires {past}, approved by @TrigrD3
        logD() // mutation-exempt: missing metadata
        realWork()
    }}
    func logA() {{}}
    func logB() {{}}
    func logC() {{}}
    func logD() {{}}
    func realWork() {{}}
}}
"""
        added = set(range(1, len(source.splitlines()) + 1))
        mutants, errors = MC.extract_mutants_for_file("Sources/BarTune/Demo.swift", source, added)
        self.assertEqual([(m.kind, m.start_line) for m in mutants], [("standalone_call", 8)])
        self.assertEqual(len(errors), 2)
        self.assertIn("expired", errors[0].message)
        self.assertIn("malformed", errors[1].message)

    def test_discover_target_tests_ignores_blank_lines_and_prioritizes_direct_tests(self) -> None:
        swift_tests = """\
import XCTest

final class SampleTests: XCTestCase {
    func testExisting() {
        helper()
    }

    func testAdded() {
        helper()
    }
}

func helper(flag: Bool = false) {
    _ = flag
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            test_path = root / "Tests/BarTuneTests/SampleTests.swift"
            test_path.parent.mkdir(parents=True)
            test_path.write_text(swift_tests, encoding="utf-8")

            # Lines 7 (blank), 8-10 (testAdded), 13 (helper signature)
            direct, extra, whole = MC.discover_target_tests(
                root, {"Tests/BarTuneTests/SampleTests.swift": {7, 8, 9, 10, 13}}
            )
            self.assertEqual(direct, [("SampleTests", "testAdded")])
            self.assertEqual(extra, [("SampleTests", "testExisting")])
            self.assertEqual(whole, [])

    def test_sample_mutants_caps_and_prioritizes_guards(self) -> None:
        mutants = [
            MC.CandidateMutant("F.swift", "standalone_call", i, i, 0, 1, "", f"c{i}()")
            for i in range(1, 20)
        ] + [
            MC.CandidateMutant("F.swift", "guard", 100 + i, 100 + i, 0, 1, "", f"guard g{i}")
            for i in range(1, 6)
        ]
        sampled = MC.sample_mutants(mutants, 15)
        self.assertEqual(len(sampled), 15)
        self.assertEqual(sum(1 for m in sampled if m.kind == "guard"), 5)


if __name__ == "__main__":
    unittest.main()
