#!/usr/bin/env bash
# The part of CI that needs the release binaries. build/ci-unit.sh is the
# other part.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

build/reggae.sh
ninja bin/at bin/alone bin/sb bin/sb-repl bin/bench
bin/at
bin/alone
build/test-repl.sh
PYTEST_ADDOPTS="-m 'not unit_binaries'" build/test-cli.sh
build/test-flags.sh
bin/sb -b bytecode examples/rt-simple
build/benches.sh
