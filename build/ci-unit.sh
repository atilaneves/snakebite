#!/usr/bin/env bash
# The part of CI that needs only the unit test binaries, `bin/ut` and
# `bin/arena`. build/ci-release.sh is the other part.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

# The VM, its runner and the bytecode program must compile with no DMD
# frontend import paths.
"${DMD:-dmd}" -o- -i -Isource source/snakebite/backends/bytecode/vm.d \
    source/snakebite/backends/bytecode/runner.d \
    source/snakebite/backends/bytecode/program.d \
    source/snakebite/backends/bytecode/file.d

build/reggae.sh
ninja bin/ut bin/arena
build/ut-without-build-tools.sh
# Arena scans hold the frontend lock and depend on retained process state.
# Validate ownership separately so bin/ut can run unit tests in parallel.
bin/arena
# The run above has the JIT at its default threshold. These two cover the
# handlers alone, and the JIT code of every function (the test hook makes a
# function hot at its first event). Only the bytecode VM has a JIT, so the
# tests of the other backends do not run again.
bytecode_only=("~@Native" "~@Ctfe" "~@Interpreter")
build/ut-without-build-tools.sh --no-jit "${bytecode_only[@]}"
build/ut-without-build-tools.sh --eager-jit "${bytecode_only[@]}"
PYTEST_ADDOPTS="-m unit_binaries" build/test-cli.sh
