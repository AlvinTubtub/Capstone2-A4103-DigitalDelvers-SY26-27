"""Exercise the Actions artifact fallback without GitHub credentials or model loading."""
import os
from pathlib import Path
import subprocess
import sys

import pytest

LOCATOR = Path(__file__).resolve().parents[1] / "scripts/locate_production_artifact.sh"
SHA = "a" * 40
RENEWAL_SHA = "b" * 40


@pytest.mark.parametrize(
    ("scenario", "expected_success"),
    [("training", True), ("renewal", True), ("wrong_branch", False)],
)
def test_locator_preserves_original_training_identity(tmp_path, scenario, expected_success):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    gh = bin_dir / "gh"
    gh.write_text(
        """#!/usr/bin/env bash
set -eu
case "$1 $2" in
  "run list")
    if [[ "$*" == *"train_models.yml"* ]]; then
      printf '123\t%s\n' "$SHA"
    else
      printf '456\t%s\n' "$RENEWAL_SHA"
    fi
    ;;
  "run download")
    id="$3"
    if [[ "$id" == 123 && "$SCENARIO" != training ]]; then exit 1; fi
    while [[ "$1" != --dir ]]; do shift; done
    printf '{"run_id":"123","source_commit":"%s"}' "$SHA" > "$2/production_manifest.json"
    ;;
  "api repos/test/pse/actions/runs/123")
    branch=main
    if [[ "$SCENARIO" == wrong_branch ]]; then branch=other; fi
    printf '.github/workflows/train_models.yml\t%s\t%s\tsuccess\n' "$branch" "$SHA"
    ;;
  *) echo "Unexpected gh command: $*" >&2; exit 1;;
esac
"""
    )
    gh.chmod(0o755)
    python = bin_dir / "python"
    python.write_text(
        """#!/usr/bin/env bash
set -eu
if [[ "$1" == -m ]]; then
  printf '%s\n' "$*" >> "$VALIDATION_LOG"
  [[ "$*" == *"--expected-run-id 123"* && "$*" == *"--expected-source-commit $SHA"* ]]
else
  exec "$REAL_PYTHON" "$@"
fi
"""
    )
    python.chmod(0o755)
    output = tmp_path / "output"
    validation = tmp_path / "validation"
    env = dict(
        os.environ,
        PATH=f"{bin_dir}:{os.environ['PATH']}",
        GITHUB_REPOSITORY="test/pse",
        TARGET_BRANCH="main",
        RUNNER_TEMP=str(tmp_path),
        GITHUB_OUTPUT=str(output),
        SHA=SHA,
        RENEWAL_SHA=RENEWAL_SHA,
        SCENARIO=scenario,
        REAL_PYTHON=sys.executable,
        VALIDATION_LOG=str(validation),
    )
    result = subprocess.run(["bash", str(LOCATOR)], env=env, text=True, capture_output=True)
    assert (result.returncode == 0) == expected_success, result.stderr
    if expected_success:
        values = dict(line.split("=", 1) for line in output.read_text().splitlines())
        assert values["run_id"] == "123" and values["source_commit"] == SHA
        assert ("forecastph-artifact-123." if scenario == "training" else "forecastph-artifact-456.") in values["artifact_root"]
        assert "--expected-source-branch main" in validation.read_text()
    else:
        assert not output.exists() and not validation.exists()
        assert "No valid Phase 14 production model artifact" in result.stderr
