#!/usr/bin/env python
"""Run every GADS test suite and scan the engine logs for problems.

    python tests/run_all.py              # import, variants, logic, render, field, bake, terrain, the
                                         # Compatibility and Mobile renderers, visual regression,
                                         # demo and editor smoke, shipped archive, editor plugin,
                                         # Blender bake
    python tests/run_all.py --bench      # ... plus the 1080p preset benchmark (waits for an idle GPU)
    python tests/run_all.py --mutations  # ... plus tests/run_mutations.py (slow)

Render suites open a window: --headless is a dummy renderer that draws nothing. A suite fails
if its exit code is non-zero OR its log contains script errors, engine errors (other than the
audio-device noise of a machine without speakers) or leak reports at exit ("RID ... was
leaked", "ObjectDB instance ... leaked", "resources still in use").
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUNNER = ROOT / "tools" / "godot.py"


def find_blender() -> str | None:
    """The Blender executable for the offline bake check: the BLENDER_BIN environment variable, else
    the path in tools/.blender_path (one line; git-ignored, for a machine-local setup), else
    `blender` on PATH. None if there is none (the check is then reported as SKIP)."""
    candidates = [os.environ.get("BLENDER_BIN", "").strip()]
    local = ROOT / "tools" / ".blender_path"
    if local.is_file():
        candidates.append(local.read_text(encoding="utf-8").strip())
    candidates.append(shutil.which("blender") or "")
    for c in candidates:
        if c and (Path(c).is_file() or shutil.which(c)):
            return c
    return None


from log_scan import problems_in  # noqa: E402  (tests/ is on sys.path when run directly)

SUITES = [
    ("import", ["--headless", "--import"], None),
    ("logic tests", ["--headless", "--script", "tests/run_logic_tests.gd"], r"logic tests: (\d+) passed, (\d+) failed"),
    ("render tests", ["--script", "tests/render_tests.gd"], r"render tests: (\d+) passed, (\d+) failed"),
    ("field tests", ["--script", "tests/field_tests.gd"], r"field tests: (\d+) passed, (\d+) failed"),
    ("bake tests", ["--script", "tests/bake_tests.gd"], r"bake tests: (\d+) passed, (\d+) failed"),
    ("terrain tests", ["--script", "tests/terrain_tests.gd"], r"terrain tests: (\d+) passed, (\d+) failed"),
    ("Compatibility renderer", ["--rendering-method", "gl_compatibility", "--script", "tests/renderer_tests.gd"],
     r"renderer tests \(gl_compatibility\): (\d+) passed, (\d+) failed"),
    ("Mobile renderer", ["--rendering-method", "mobile", "--script", "tests/renderer_tests.gd"],
     r"renderer tests \(mobile\): (\d+) passed, (\d+) failed"),
    ("visual regression", ["--fixed-fps", "30", "--script", "tests/visual_regression.gd"],
     r"visual regression: (\d+) passed, (\d+) failed"),
    ("demo smoke", ["res://demo/demo_main.tscn", "--quit-after", "400"], None),
    ("editor smoke", ["--editor", "res://demo/demo_main.tscn", "--quit-after", "300"], None),
]


# Errors and warnings a suite provokes on purpose (regexes), allowed in its log. Field tests: an
# extra camera beyond camera_layers (a warning). Logic tests: a second deformation field and
# bounded procedural parameters (warnings). Terrain tests: a sparse terrain refusing edits (an
# error per call), an invalid chunk_quads snapped (a warning), a corrupt region header (an error).
EXPECTED = {
    "logic tests": [r"another GADSDeformationField \(.*\) already drives the shader globals",
                    r"GADS: procedural (craters|noise): (scale|\d+ spots)"],
    "field tests": [r"more extra cameras than camera_layers leave room for"],
    "terrain tests": [r"GADS: SparseEdit(Off)?: .* refused on a sparse \(region-file streamed\) terrain",
                      r"GADS: SparseEdit: (Generate GADS Terrain|Apply GADS Road) is not possible on a terrain streamed",
                      r"GADS: SparseEditLocked: Apply GADS Road waits: an erosion",
                      r"chunk_quads 48 is not a power of two",
                      r"region files in user://gads_bad_header have an invalid header"],
}


def run_suite(name: str, args: list[str], summary: str | None) -> tuple[bool, str]:
    log_name = "test_" + re.sub(r"\W+", "_", name)
    proc = subprocess.run(
        [sys.executable, str(RUNNER), "--timeout", "1800", "--log", log_name] + args,
        cwd=ROOT, capture_output=True, text=True, encoding="utf-8", errors="replace",
    )
    out = proc.stdout + proc.stderr
    problems = problems_in(out, EXPECTED.get(name))
    detail = ""
    if summary:
        m = re.search(summary, out)
        detail = m.group(0) if m else "no summary line found"
        if not m:
            problems.append(detail)
    ok = proc.returncode == 0 and not problems
    report = f"{'PASS' if ok else 'FAIL'}  {name}" + (f"  ({detail})" if detail else "")
    report += f"  exit={proc.returncode}"
    for p in problems[:15]:
        report += f"\n        {p}"
    for line in out.splitlines():
        if line.strip().startswith("FAIL"):
            report += f"\n        {line.strip()}"
    return ok, report


def run_python_check(name: str, args: list[str]) -> tuple[bool, str]:
    proc = subprocess.run([sys.executable] + args, cwd=ROOT, capture_output=True, text=True,
                          encoding="utf-8", errors="replace")
    ok = proc.returncode == 0
    lines = proc.stdout.strip().splitlines() or ["no output"]
    report = f"{'PASS' if ok else 'FAIL'}  {name}  ({lines[-1]})  exit={proc.returncode}"
    if not ok:
        for line in lines[-15:]:
            report += "\n        " + line
    return ok, report


def main() -> int:
    results = []
    ok, report = run_python_check("shader variants up to date", ["tools/generate_variants.py", "--check"])
    print(report, flush=True)
    results.append(ok)
    for name, args, summary in SUITES:
        ok, report = run_suite(name, args, summary)
        print(report, flush=True)
        results.append(ok)
    checks = [
        ("standalone addon (shipped archive)", ["tests/run_standalone_check.py"]),
        ("editor plugin tools + undo/redo", ["tests/run_editor_check.py"]),
    ]
    blender = find_blender()
    if blender:
        checks.append(("offline Blender bake", ["tests/test_blender_bake.py", "--blender", blender]))
    else:
        print("SKIP  offline Blender bake  (no Blender: set BLENDER_BIN, write its path into "
              "tools/.blender_path, or put `blender` on PATH)", flush=True)
    if "--bench" in sys.argv:
        checks.append(("benchmark (idle GPU)", ["tools/run_benchmark.py"]))
    if "--mutations" in sys.argv:
        checks.append(("mutation checks", ["tests/run_mutations.py"]))
    for name, args in checks:
        ok, report = run_python_check(name, args)
        print(report, flush=True)
        results.append(ok)
    passed = sum(results)
    print(f"\n{passed}/{len(results)} suites passed")
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())
