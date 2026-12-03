#!/usr/bin/env bash
set -euo pipefail
lake exe cache get
lake build UtemReborn
git diff --exit-code -- lake-manifest.json
