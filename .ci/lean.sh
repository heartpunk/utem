#!/usr/bin/env bash
set -euo pipefail
# The required suite baseline records the verdict of the GitHub job that
# runs the proof audit on BuildBuddy. Avoid compiling the same Lean graph
# on a second GitHub runner.
if [[ ${GITHUB_ACTIONS:-} == true ]]; then
  exec python3 .ifrl-ci/ci/bazel-lean-result.py
fi
exec scripts/check
