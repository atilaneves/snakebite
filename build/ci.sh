#!/usr/bin/env bash
# All of CI, one part after the other. The workflow runs the parts in parallel.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

build/ci-unit.sh
build/ci-release.sh
