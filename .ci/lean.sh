#!/usr/bin/env bash
set -euo pipefail

# Includes the projector, import checks, and built-in linter. The independent
# required lean job compares the candidate with the trusted event base.
exec ifrl-bazel test --nobuild_tests_only //...
