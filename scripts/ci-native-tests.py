"""Preserve hosted native test stacks if a run stalls before the job timeout."""

import os
from pathlib import Path
import subprocess
import sys


def sample_tests() -> None:
    matches = subprocess.run(
        ["pgrep", "-f", r"[O]penCompanionPackageTests\.xctest"],
        capture_output=True, text=True, check=False,
    )
    for pid in matches.stdout.split():
        report = Path(os.environ["RUNNER_TEMP"]) / f"opencompanion-test-{pid}.sample"
        subprocess.run(["/usr/bin/sample", pid, "1", "-file", str(report)], check=False)
        if report.exists():
            graph = report.read_text(errors="replace").partition("Call graph:")[2]
            print(graph.partition("Total number in stack")[0][:60000], flush=True)


def main() -> int:
    with subprocess.Popen(["swift", "test", "--skip-build", "--no-parallel", *sys.argv[1:]]) as tests:
        try:
            return tests.wait(timeout=165)
        except subprocess.TimeoutExpired:
            sample_tests()
            return tests.wait()


if __name__ == "__main__":
    sys.exit(main())
