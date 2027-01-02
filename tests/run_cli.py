#!/usr/bin/env -S uv run --script
# /// script
# dependencies = ["pytest==8.4.1", "pytest-xdist==3.8.0"]
# ///

# End-to-end tests of the host command lines. They start the built
# binary as a child process, so they live here and not in `bin/ut`.

import json
import os
import re
import resource
import secrets
import select
import shlex
import shutil
import signal
import stat
import subprocess
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path
from typing import NamedTuple

import pytest
from dubname import delete_plain_dub_names, dub_name, forget_dub_names

pytest_plugins = ["pytester"]

BACKENDS = ["interpreter", "bytecode", "ctfe"]

# CTFE cannot interpret `open64` from `std.file.readText`, which the
# guest programs of the tests that use this list call.
FILE_BACKENDS = ["bytecode", "interpreter"]

# Whole-program tests also run `native`: the same files compiled by dmd, the
# reference compiler, and run as an executable. The expectations are what
# compiled D does, not what a backend happens to do.
PROGRAM_BACKENDS = ["native", *FILE_BACKENDS]


# CTFE cannot produce the runtime ArrayIndexError in this program.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_scalar_regions_keep_values_at_loop_entries_and_exits(
    tmp_path: Path, backend: str,
) -> None:
    fixture = Path(__file__).with_name("fixtures") / "scalar-jit"
    shutil.copytree(fixture, tmp_path / "app")

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)


@pytest.mark.parametrize(
    "backend, flags, mapped",
    [
        ("bytecode", [], False),
        ("bytecode", ["--jit-perf-map"], True),
        ("bytecode", ["--jit-perf-map", "--no-jit"], False),
        ("interpreter", ["--jit-perf-map"], False),
        ("ctfe", ["--jit-perf-map"], False),
    ],
)
def test_jit_perf_map(
    tmp_path: Path, backend: str, flags: list[str], mapped: bool,
) -> None:
    write(
        tmp_path / "perf_map_guest.d",
        r"""
        module perf_map_guest;
        version (ObserveJitPerfMap)
            import core.stdc.stdio: fflush, getchar, puts;

        T hot(T)(T count) {
            assert(count > 0);
            T sum;
            foreach (i; 0 .. count)
                sum += i;
            return sum;
        }

        version (ObserveJitPerfMap) {
            pragma(mangle, "lineOne\rlineTwo\n1 2 forged")
            int named(int count) {
                assert(count > 0);
                int sum;
                foreach (i; 0 .. count)
                    sum += i;
                return sum;
            }
        }

        int main() {
            version (ObserveJitPerfMap)
                assert(getchar() == 's');
            assert(hot(300) == 44850);
            assert(hot(301L) == 45150);
            assert(hot(300) == 44850);
            version (ObserveJitPerfMap) {
                assert(named(300) == 44850);
                puts("ready");
                fflush(null);
                return getchar() == 'x' ? 0 : 1;
            } else
                return 0;
        }
        """,
    )
    if mapped:
        flags = [*flags, "--version=ObserveJitPerfMap"]
    child = subprocess.Popen(
        [sb_path(), f"--backend={backend}", *flags, str(tmp_path)],
        cwd=tmp_path, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT, text=True,
    )
    path = Path(f"/tmp/perf-{child.pid}.map")
    map_verified = False
    try:
        if not mapped:
            stdout, _ = child.communicate(timeout=30)
            assert child.returncode == 0, stdout
            assert not os.path.lexists(path)
            return

        assert not os.path.lexists(path), f"map already exists: {path}"
        assert child.stdin is not None
        child.stdin.write("s")
        child.stdin.flush()
        # Read the map while the guest is still running.
        assert child.stdout is not None
        assert select.select([child.stdout], [], [], 30)[0], "guest did not start"
        ready = child.stdout.readline()
        assert ready.strip() == "ready", f"unexpected guest output: {ready!r}"
        mode = path.lstat().st_mode
        assert stat.S_ISREG(mode)
        assert stat.S_IMODE(mode) == 0o600
        records = [line.split(maxsplit=2) for line in path.read_text().splitlines()]
        assert len(records) == 3
        names = {record[2] for record in records}
        names.remove(r"lineOne\rlineTwo\n1 2 forged")
        assert len(names) == 2
        assert all(name.startswith("_D14perf_map_guest") and "hot" in name
                   for name in names)
        map_verified = True
        ranges = []
        for start, size, _ in records:
            base, length = int(start, 16), int(size, 16)
            assert length > 0
            ranges.append((base, base + length))
        ranges.sort()
        assert all(left[1] <= right[0] for left, right in zip(ranges, ranges[1:]))

        mappings = Path(f"/proc/{child.pid}/maps").read_text().splitlines()
        executable = [
            tuple(int(address, 16) for address in line.split()[0].split("-"))
            for line in mappings
            if "/memfd:snakebite-jit" in line and line.split()[1].startswith("r-x")
        ]
        for start, end in ranges:
            assert any(low <= start < end <= high for low, high in executable)

        stdout, _ = child.communicate(input="x", timeout=30)
        assert child.returncode == 0, stdout
    finally:
        if child.poll() is None:
            child.kill()
        child.communicate(timeout=30)
        if map_verified:
            path.unlink(missing_ok=True)


def test_jit_perf_map_after_fork(tmp_path: Path) -> None:
    write(
        tmp_path / "perf_map_fork.d",
        r"""
        module perf_map_fork;
        import core.stdc.stdio: fflush, getchar, printf;
        import core.sys.posix.fcntl: open, O_RDONLY;
        import core.sys.posix.sys.wait: waitpid;
        import core.sys.posix.unistd: _exit, dup2, fork, read;

        T hot(T)(T count) {
            assert(count > 0);
            T sum;
            foreach (i; 0 .. count)
                sum += i;
            return sum;
        }

        int main() {
            assert(getchar() == 's');
            assert(hot(300) == 44850);
            const child = fork();
            assert(child >= 0);
            if (child == 0) {
                if (getchar() != 'c')
                    _exit(1);
                const file = open("/dev/null", O_RDONLY);
                assert(file >= 0);
                foreach (fd; 3 .. 32)
                    assert(dup2(file, fd) == fd);
                assert(hot(301L) == 45150);
                char byte_;
                foreach (fd; 3 .. 32)
                    assert(read(fd, &byte_, 1) == 0, "child descriptor");
                _exit(0);
            }
            printf("child=%d\n", child);
            fflush(null);
            int status;
            assert(waitpid(child, &status, 0) == child);
            return status == 0 ? 0 : 1;
        }
        """,
    )
    with subprocess.Popen(
        [sb_path(), "--jit-perf-map", str(tmp_path)],
        cwd=tmp_path, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT, text=True,
    ) as process:
        parent_map = Path(f"/tmp/perf-{process.pid}.map")
        verified_maps = []
        try:
            assert not os.path.lexists(parent_map), f"map already exists: {parent_map}"
            assert process.stdin is not None
            assert process.stdout is not None
            process.stdin.write("s")
            process.stdin.flush()
            assert select.select([process.stdout], [], [], 30)[0], "guest did not fork"
            ready = process.stdout.readline().strip()
            child = re.fullmatch(r"child=(\d+)", ready)
            assert child is not None, ready
            child_map = Path(f"/tmp/perf-{child[1]}.map")
            assert stat.S_ISREG(parent_map.lstat().st_mode)
            parent_record, = parent_map.read_text().splitlines()
            assert parent_record.split(maxsplit=2)[2].startswith(
                "_D13perf_map_fork__T3hotTiZ"
            )
            verified_maps.append(parent_map)

            assert not os.path.lexists(child_map), f"map already exists: {child_map}"
            stdout, _ = process.communicate(input="c", timeout=30)
            assert stat.S_ISREG(child_map.lstat().st_mode)
            child_record, = child_map.read_text().splitlines()
            assert child_record.split(maxsplit=2)[2].startswith(
                "_D13perf_map_fork__T3hotTlZ"
            )
            verified_maps.append(child_map)
            assert process.returncode == 0, stdout
            assert parent_map.read_text().splitlines() == [parent_record]
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate(timeout=30)
            for path in verified_maps:
                path.unlink(missing_ok=True)


@pytest.mark.parametrize("collector", ["", "symgc", "unknown"])
@pytest.mark.parametrize("backend", BACKENDS)
def test_process_collector_choice(
    tmp_path: Path, collector: str, backend: str,
) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl", dub_project_recipe("collector-choice"))
    write(
        app / "source" / "main.d",
        """
        module main;
        unittest {
            int[] values;
            foreach (i; 0 .. 2000) values ~= i;
            assert(values.length == 2000);
            assert(values[1999] == 1999);
        }
        int main() { return 0; }
        """,
    )
    result = run_sb(
        f"--backend={backend}", str(app), cwd=tmp_path,
        env={"DGC": collector},
    )
    assert result.returncode == 0, output(result)


# The DMD source declarations are @trusted; LDC exports @safe symbols.
# Each call must reach the native definition of the declaration that the
# frontend resolved, not a renamed host declaration (ADR-0009).
@pytest.mark.parametrize("backend", ["dmd", "ldc2", *BACKENDS])
def test_phobos_round_and_trunc_use_resolved_declarations(
    tmp_path: Path, backend: str,
) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl", dub_project_recipe("phobos-round-trunc"))
    write(
        app / "source" / "main.d",
        """
        module main;
        import std.math: round, trunc;
        real rounded(real value) { return round(value); }
        real truncated(real value) { return trunc(value); }
        unittest {
            assert(rounded(4.49L) == 4);
            assert(rounded(4.5L) == 5);
            assert(rounded(-4.49L) == -4);
            assert(rounded(-4.5L) == -5);
            assert(truncated(4.99L) == 4);
            assert(truncated(5.0L) == 5);
            assert(truncated(-4.99L) == -4);
            assert(truncated(-5.0L) == -5);
        }
        int main() { return 0; }
        """,
    )

    if backend in ("dmd", "ldc2"):
        program = app / "native-program"
        build = subprocess.run(
            [backend, "-unittest", f"-of={program}", "source/main.d"],
            cwd=app, capture_output=True, check=False, text=True,
        )
        assert build.returncode == 0, output(build)
        result = subprocess.run(
            [str(program)], cwd=app, capture_output=True, check=False, text=True,
        )
    else:
        result = run_sb(f"--backend={backend}", str(app), cwd=tmp_path)

    assert result.returncode == 0, output(result)


# A second runner must not delete files owned by a runner that is still live.
# The test list is larger than the pipe buffer, so the first runner stays
# live until we drain its output. No test helper or extra guest program runs.
@pytest.mark.parametrize(
    "flags", [[], ["--lowmem"]],
)
@pytest.mark.parametrize(
    "binary, selected_test",
    [
        pytest.param(
            "ut", "ut.process.hostRuntimeOptions",
            marks=pytest.mark.unit_binaries,
        ),
        ("at", "at.dub.fetchProject.usesAPackageThatIsOnDisk"),
    ],
)
def test_runner_keeps_other_runner_sandbox(
    tmp_path: Path, flags: list[str], binary: str, selected_test: str,
) -> None:
    runner = Path.cwd() / "bin" / binary
    assert runner.is_file(), f"{runner} does not exist"
    parent = subprocess.Popen(
        [str(runner), *flags, "--list"], cwd=tmp_path,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, pipesize=4096,
    )
    try:
        assert parent.stdout is not None
        assert select.select([parent.stdout], [], [], 30)[0], "runner did not start"
        assert os.read(parent.stdout.fileno(), 1), "runner printed no tests"
        assert parent.poll() is None, "runner ended before the isolation check"
        root = tmp_path / "tmp" / f"snakebite-{binary}" / str(parent.pid)
        marker = root / "active.txt"
        marker.write_text("still active")

        child = subprocess.run(
            [str(runner), *flags, "--single", selected_test],
            cwd=tmp_path, capture_output=True, check=False, text=True, timeout=30,
        )

        assert child.returncode == 0, output(child)
        assert marker.read_text() == "still active"
        assert list(root.parent.iterdir()) == [root]
        stdout, _ = parent.communicate(timeout=30)
        assert parent.returncode == 0, stdout
        assert not root.exists()
        assert root.parent.is_dir()
    finally:
        if parent.poll() is None:
            parent.kill()
        parent.communicate(timeout=30)


# Ownership scans must stay outside the default parallel unit-test run.
@pytest.mark.unit_binaries
def test_unit_runner_excludes_arena_validation(tmp_path: Path) -> None:
    runner = Path.cwd() / "bin" / "ut"
    listed = subprocess.run(
        [str(runner), "--list"], cwd=tmp_path,
        capture_output=True, text=True, check=False, timeout=30,
    )
    assert listed.returncode == 0, output(listed)
    assert "ut.process.hostRuntimeOptions" in listed.stdout
    assert "ut.frontend.memory." not in listed.stdout
    assert "arena.memory." not in listed.stdout
    rejected = subprocess.run(
        [str(runner), "--check-arena"], cwd=tmp_path,
        capture_output=True, text=True, check=False, timeout=30,
    )
    assert rejected.returncode != 0, output(rejected)


# The arena runner validates the complete corpus in its own process.
@pytest.mark.unit_binaries
@pytest.mark.parametrize(
    "args, expected_status", [(["--help"], 0), (["ut.process"], 1)],
)
def test_arena_runner_arguments(
    tmp_path: Path, args: list[str], expected_status: int,
) -> None:
    runner = Path.cwd() / "bin" / "arena"
    result = subprocess.run(
        [str(runner), *args], cwd=tmp_path,
        capture_output=True, text=True, check=False, timeout=30,
    )
    assert result.returncode == expected_status, output(result)
    assert "bin/arena" in output(result)
    assert not list((tmp_path / "tmp" / "snakebite-ut").iterdir())


# A host invariant failure must report its call site even when release
# assertions are disabled. This driver imports no DMD frontend modules.
@pytest.mark.parametrize("mode", ["message", "default", "pure", "native"])
def test_release_internal_failure(tmp_path: Path, mode: str) -> None:
    root = Path(__file__).resolve().parent.parent
    driver = tmp_path / "internal_failure_driver.d"
    driver.write_text(
        "module internal_failure_driver;\n"
        "import snakebite.failure.report: internalFailure;\n"
        "import snakebite.native.value: loadIntegral;\n"
        "noreturn pureFailure() @safe pure nothrow @nogc {\n"
        '    internalFailure("pure caller failed");\n'
        "}\n"
        "void main(string[] args) {\n"
        '    if (args[1] == "message") internalFailure("driver failed");\n'
        '    if (args[1] == "default") internalFailure();\n'
        '    if (args[1] == "pure") pureFailure();\n'
        '    if (args[1] == "native") loadIntegral(null, 3, false);\n'
        "}\n",
        encoding="utf-8",
    )
    binary = tmp_path / "internal-failure"
    compiled = subprocess.run(
        ["ldc2", "-release", "-O", "-flto=thin", "-gcc=clang",
         "-link-defaultlib-shared", "-preview=dip1000",
         f"-I{root / 'source'}", f"-of={binary}", str(driver),
         str(root / "source/snakebite/failure/report.d"),
         str(root / "source/snakebite/native/value.d")],
        cwd=tmp_path, capture_output=True, text=True, check=False, timeout=120,
    )
    assert compiled.returncode == 0, output(compiled)
    result = subprocess.run(
        [str(binary), mode], cwd=tmp_path, capture_output=True,
        text=True, check=False, timeout=30,
    )
    assert result.returncode > 0, output(result)
    expected = {
        "message": (f"{driver}:8:", "driver failed"),
        "default": (f"{driver}:9:", "internal invariant failed"),
        "pure": (f"{driver}:5:", "pure caller failed"),
        "native": ("snakebite/native/value.d:", "no native layout"),
    }
    location, message = expected[mode]
    assert "snakebite: internal failure at " in result.stderr, output(result)
    assert location in result.stderr, output(result)
    assert message in result.stderr, output(result)


@pytest.mark.unit_binaries
@pytest.mark.parametrize("backend", ["Bytecode", "Interpreter"])
@pytest.mark.parametrize("node", ["statement", "expression"])
def test_unhandled_node_internal_failure(
    tmp_path: Path, backend: str, node: str,
) -> None:
    runner = Path.cwd() / "bin" / "ut"
    result = subprocess.run(
        [str(runner), "--single", f"ut.backends.run.main.internalFailure.node.{backend}.{node}"],
        cwd=tmp_path, capture_output=True, text=True, check=False, timeout=30,
    )
    assert result.returncode > 0, output(result)
    assert f"{node.capitalize()} " in result.stderr, output(result)
    assert "no `visit` override" in result.stderr, output(result)
    assert "snakebite/language/traversal/lowering.d:" in result.stderr, output(result)

# The boundary also covers data and TLS, not only function calls. Compare
# the actual ELF table, so an omitted linker flag cannot pass this check.
@pytest.mark.parametrize(
    "binary",
    [
        pytest.param("ut", marks=pytest.mark.unit_binaries),
        "at", "sb", "sb-repl", "bench",
    ],
)
def test_host_dynamic_exports_are_exact(binary: str) -> None:
    root = Path(__file__).resolve().parent.parent
    map_path = root / (
        f".reggae/{binary}-host-exports.map" if binary in {"ut", "at"}
        else "build/host-exports.map"
    )
    script = re.sub(r"/\*.*?\*/", "", map_path.read_text(), flags=re.S)
    global_section = script.split("global:", 1)[1].split("local:", 1)[0]
    expected = {entry.strip() for entry in global_section.split(";") if entry.strip()}
    assert all(not set(name) & set("*?[]") for name in expected)
    if binary not in {"ut", "at"}:
        assert expected == {"rt_options"}
    result = subprocess.run(
        ["nm", "-D", "--defined-only", "--format=posix", str(root / "bin" / binary)],
        capture_output=True, text=True, check=True,
    )
    actual = {line.split()[0] for line in result.stdout.splitlines()}
    assert actual == expected


@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_module_constructor_uses_project_directory(
    tmp_path: Path, backend: str,
) -> None:
    write(tmp_path / "outside" / ".keep")
    write(tmp_path / "app" / "dub.sdl", dub_project_recipe("project-cwd"))
    write(tmp_path / "app" / "project-relative.txt", "ready\n")
    write(
        tmp_path / "app" / "source" / "main.d",
        """
        module main;
        import std.file: readText, write;
        private bool initialized;
        shared static this() {
            initialized = "project-relative.txt".readText == "ready\\n";
            "constructor-result.txt".write(initialized ? "yes" : "no");
        }
        unittest { "test-ran.txt".write("yes"); }
        int main() { return 0; }
        """,
    )

    result = run_sb(
        f"--backend={backend}", "--no-optimise-image", str(tmp_path / "app"),
        cwd=tmp_path / "outside",
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert (tmp_path / "app" / "constructor-result.txt").read_text() == "yes"
    assert (tmp_path / "app" / "test-ran.txt").exists()


def run_front_end(
    frontend: str, backend: str, app: Path, cwd: Path,
) -> subprocess.CompletedProcess[str]:
    if frontend == "sb":
        return run_sb(
            f"--backend={backend}", "--no-optimise-image", str(app), cwd=cwd,
        )
    return run_bench(
        str(app), f"--backend={backend}", "--runs=2", "--warmup=0", cwd=cwd,
    )


# Every front end runs the tests where `dub test` runs them, whatever
# directory it starts in or a previous run leaves.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
@pytest.mark.parametrize("frontend", ["sb", "bench"])
def test_tests_run_in_project_directory(
    tmp_path: Path, backend: str, frontend: str,
) -> None:
    write(tmp_path / "outside" / ".keep")
    write(tmp_path / "app" / "dub.sdl", dub_project_recipe("project-cwd"))
    write(tmp_path / "app" / "project-relative.txt", "ready\n")
    write(
        tmp_path / "app" / "source" / "main.d",
        """
        module main;
        import std.file: chdir, readText;
        unittest {
            assert("project-relative.txt".readText == "ready\\n");
            chdir("/");
        }
        int main() { return 0; }
        """,
    )

    result = run_front_end(frontend, backend, tmp_path / "app", tmp_path / "outside")

    assert result.returncode == 0, result.stdout + result.stderr


# The frontend runs in the directory that dub builds in, also when the recipe
# has a `workingDirectory`: a relative path in a flag of the recipe, and the
# full path of a source file, resolve there.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
@pytest.mark.parametrize("frontend", ["sb", "bench"])
@pytest.mark.parametrize("recipe_tail", ["", 'workingDirectory "data"\n'])
def test_frontend_runs_in_project_directory(
    tmp_path: Path, backend: str, frontend: str, recipe_tail: str,
) -> None:
    app = (tmp_path / "app").resolve()
    write(tmp_path / "outside" / ".keep")
    write(app / "data" / ".keep")
    write(
        app / "dub.sdl",
        dub_project_recipe("frontend-cwd") + 'dflags "-Jstrings"\n'
        + recipe_tail,
    )
    write(app / "strings" / "payload.txt", "payload\n")
    write(
        app / "source" / "main.d",
        f"""
        module main;
        static assert(import("payload.txt") == "payload\\n");
        static assert(__FILE_FULL_PATH__ == "{app / "source" / "main.d"}");
        int main() {{ return 0; }}
        """,
    )

    result = run_front_end(frontend, backend, app, tmp_path / "outside")

    assert result.returncode == 0, result.stdout + result.stderr


# `dub test` runs the test binary in the `workingDirectory` of the recipe.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
@pytest.mark.parametrize("frontend", ["sb", "bench"])
def test_tests_run_in_working_directory_of_recipe(
    tmp_path: Path, backend: str, frontend: str,
) -> None:
    write(tmp_path / "outside" / ".keep")
    write(
        tmp_path / "app" / "dub.sdl",
        dub_project_recipe("recipe-cwd") + 'workingDirectory "data"\n',
    )
    write(tmp_path / "app" / "data" / "recipe-relative.txt", "ready\n")
    write(
        tmp_path / "app" / "source" / "main.d",
        """
        module main;
        import std.file: readText;
        unittest { assert("recipe-relative.txt".readText == "ready\\n"); }
        int main() { return 0; }
        """,
    )

    result = run_front_end(frontend, backend, tmp_path / "app", tmp_path / "outside")

    assert result.returncode == 0, result.stdout + result.stderr


# The Native row of a bare directory runs in the project directory, whatever
# directory a guest of another row left.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_native_row_runs_in_project_directory(
    tmp_path: Path, backend: str,
) -> None:
    write(tmp_path / "outside" / ".keep")
    write(tmp_path / "app" / "project-relative.txt", "ready\n")
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import std.file: chdir, readText;
        unittest {
            assert("project-relative.txt".readText == "ready\\n");
            chdir("/");
        }
        """,
    )

    result = run_bench(
        str(tmp_path / "app"), f"--backend={backend}", "--backend=dmd",
        "--runs=1", "--warmup=0", cwd=tmp_path / "outside",
    )

    assert result.returncode == 0, result.stdout + result.stderr


# A module destructor sees the directory that the constructors and `main`
# of the same program see.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_module_destructor_uses_project_directory(
    tmp_path: Path, backend: str,
) -> None:
    write(tmp_path / "outside" / ".keep")
    write(tmp_path / "app" / "dub.sdl", dub_project_recipe("project-cwd"))
    write(
        tmp_path / "app" / "source" / "main.d",
        """
        module main;
        import std.file: write;
        shared static ~this() { "shared-destructor.txt".write("yes"); }
        static ~this() { "thread-destructor.txt".write("yes"); }
        int main() { return 0; }
        """,
    )

    result = run_sb(
        f"--backend={backend}", "--no-optimise-image", str(tmp_path / "app"),
        cwd=tmp_path / "outside",
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert (tmp_path / "app" / "shared-destructor.txt").exists()
    assert (tmp_path / "app" / "thread-destructor.txt").exists()
    assert not (tmp_path / "outside" / "shared-destructor.txt").exists()
    assert not (tmp_path / "outside" / "thread-destructor.txt").exists()


# The report of the tool is about the run, so it comes after everything that
# the program prints, the module destructors included.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_timing_lines_follow_module_destructor_output(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import std.stdio: writeln;
        shared static ~this() { writeln("dtor"); }
        void main() { writeln("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    lines = result.stdout.splitlines()
    assert lines[:2] == ["main", "dtor"], output(result)
    assert all(is_timing_line(line) for line in lines[2:]), output(result)


# A program that has module constructors needs no compiler at run time: the
# registration of its modules is made from bytes that the build of the tool
# holds. The CTFE backend needs no image of the project's dependencies, so
# nothing else asks for a compiler.
def test_module_constructor_runs_without_a_compiler(tmp_path: Path) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        shared static this() { }
        shared static ~this() { }
        int main() { return 0; }
        """,
    )
    write(tmp_path / "no-compiler" / ".keep")

    result = run_sb(
        "--backend=ctfe", str(tmp_path / "app"),
        cwd=tmp_path, env={"PATH": str(tmp_path / "no-compiler")},
    )

    assert result.returncode == 0, output(result)


# The registration of the modules of a program needs no directory that the
# user can write to, or that can run programs.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_module_constructor_runs_with_a_read_only_temporary_directory(
    tmp_path: Path, backend: str,
) -> None:
    if os.geteuid() == 0:
        pytest.skip("root can write in a read-only directory")

    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import std.stdio: writeln;
        shared static this() { writeln("constructor"); }
        void main() { writeln("main"); }
        """,
    )
    read_only = tmp_path / "read-only"
    read_only.mkdir()
    read_only.chmod(0o555)

    try:
        result = run_sb(
            f"--backend={backend}", "--no-optimise-image",
            str(tmp_path / "app"),
            cwd=tmp_path, env={"TMPDIR": str(read_only)},
        )
    finally:
        read_only.chmod(0o755)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == ["constructor", "main"]


@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_module_constructor_runs_with_a_no_exec_temporary_directory(
    tmp_path: Path, backend: str,
) -> None:
    unshare = shutil.which("unshare")
    if unshare is None:
        pytest.skip("unshare is not on PATH")

    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import std.stdio: writeln;
        shared static this() { writeln("constructor"); }
        void main() { writeln("main"); }
        """,
    )
    no_exec = tmp_path / "no-exec"
    no_exec.mkdir()
    script = (
        'mount -t tmpfs -o noexec tmpfs "$1" && TMPDIR="$1" exec "$2" '
        '--backend="$3" --no-optimise-image "$4"'
    )

    result = subprocess.run(
        [unshare, "--user", "--map-root-user", "--mount", "sh", "-c", script,
         "sh", str(no_exec), sb_path(), backend, str(tmp_path / "app")],
        capture_output=True, check=False, text=True, timeout=120,
        cwd=tmp_path,
    )

    if "unshare:" in result.stderr:
        pytest.skip("the system refuses a user and mount namespace")

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == ["constructor", "main"]


# A failure of snakebite itself in a module phase prints the message that the
# rest of the tool prints, not a stack trace of the host.
def test_host_failure_in_a_module_destructor_prints_a_message(
    tmp_path: Path,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        template T(int n) { shared static ~this() { } }
        alias A = T!1;
        int main() { return 0; }
        """,
    )

    result = run_app(tmp_path, "ctfe")

    assert result.returncode == 1, output(result)
    assert result.stderr.startswith("snakebite: "), output(result)
    assert "??:?" not in result.stderr, output(result)


# `bin/sb` has no native instance of the druntime template that builds an
# associative array literal, unlike `bin/ut`, so a static initialiser's
# literal must run as guest code.
@pytest.mark.parametrize("backend", ["interpreter", "bytecode"])
def test_struct_field_assoc_array_initialiser(
    tmp_path: Path, backend: str,
) -> None:
    write(tmp_path / "app" / "dub.sdl", dub_project_recipe("aa-field"))
    write(
        tmp_path / "app" / "source" / "main.d",
        """
        module main;
        struct S { int[string] m = ["a": 1]; }
        unittest { S s; assert(s.m["a"] == 1); }
        int main() { return 0; }
        """,
    )

    result = run_sb(
        f"--backend={backend}", "--no-optimise-image", str(tmp_path / "app"),
        cwd=tmp_path,
    )

    assert result.returncode == 0, result.stdout + result.stderr


@pytest.mark.parametrize("backend", ["interpreter", "bytecode"])
def test_immutable_assoc_array_literal(
    tmp_path: Path, backend: str,
) -> None:
    write(tmp_path / "app" / "dub.sdl", dub_project_recipe("aa-immutable"))
    write(
        tmp_path / "app" / "source" / "main.d",
        """
        module main;
        immutable int[string] g = ["g": 7];
        unittest { assert(g["g"] == 7); }
        int main() { return 0; }
        """,
    )

    result = run_sb(
        f"--backend={backend}", "--no-optimise-image", str(tmp_path / "app"),
        cwd=tmp_path,
    )

    assert result.returncode == 0, result.stdout + result.stderr


# Guest code runs in the project directory, but snakebite's own state
# stays in the directory it was started from.
@pytest.mark.parametrize("backend", BACKENDS)
def test_state_directory_stays_in_caller_directory(
    tmp_path: Path, backend: str,
) -> None:
    write(tmp_path / "outside" / ".keep")
    write(tmp_path / "app" / "dub.sdl", dub_project_recipe("state-cwd"))
    write(
        tmp_path / "app" / "source" / "main.d",
        """
        module main;
        int main() { return 0; }
        """,
    )

    result = run_sb(
        f"--backend={backend}", "--no-optimise-image", str(tmp_path / "app"),
        cwd=tmp_path / "outside",
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert (tmp_path / "outside" / ".snakebite").exists()
    assert not (tmp_path / "app" / ".snakebite").exists()


# The description of a project that nothing changed since the first start
# holds on the second start: dub is not called again, which shows in the
# pre-build commands that dub's description is made with. The state directory
# lies in the project directory here, which the record watches: creating it
# must not change what the record saw.
@pytest.mark.parametrize("backend", BACKENDS)
def test_second_start_does_not_describe_again(
    tmp_path: Path, backend: str,
) -> None:
    app = tmp_path / "app"
    write(
        app / "dub.sdl",
        dub_project_recipe("describe-once")
        + 'preBuildCommands "echo run >> runs.log"\n',
    )
    write(
        app / "source" / "main.d",
        """
        module main;
        int main() { return 0; }
        """,
    )

    for _ in range(2):
        result = run_sb(
            f"--backend={backend}", "--no-optimise-image", ".", cwd=app,
        )
        assert result.returncode == 0, output(result)

    assert (app / "runs.log").read_text().splitlines() == ["run"]


@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_dependency_constructor_uses_project_directory(
    tmp_path: Path, backend: str,
) -> None:
    write(tmp_path / "outside" / ".keep")
    write(
        tmp_path / "app" / "dub.json",
        f"""
        {{
            "name": "{dub_name("cwd-app")}",
            "targetType": "executable",
            "sourcePaths": ["source"],
            "importPaths": ["source"],
            "dependencies": {{
                "{dub_name("cwd-dep")}": {{"path": "../dependency"}}
            }},
            "configurations": [
                {{"name": "unittest", "targetType": "executable"}}
            ]
        }}
        """,
    )
    write(
        tmp_path / "app" / "source" / "main.d",
        """
        module main;
        import dep;
        import std.file: readText;
        unittest {
            assert("dependency-constructor.txt".readText == "ran");
            assert(answer() == 42);
        }
        int main() { return 0; }
        """,
    )
    write(
        tmp_path / "dependency" / "dub.json",
        f"""
        {{
            "name": "{dub_name("cwd-dep")}",
            "targetType": "library",
            "sourcePaths": ["source"],
            "importPaths": ["source"]
        }}
        """,
    )
    write(
        tmp_path / "dependency" / "source" / "dep.d",
        """
        module dep;
        import std.file: write;
        shared static this() {
            write("dependency-constructor.txt", "ran");
        }
        int answer() { return 42; }
        """,
    )

    result = run_sb(
        f"--backend={backend}", "--no-optimise-image", str(tmp_path / "app"),
        cwd=tmp_path / "outside",
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert (
        tmp_path / "app" / "dependency-constructor.txt"
    ).read_text() == "ran"


# A program with a C `main` never starts the D runtime, so the module
# constructors of its dependencies do not run, as in the native binary. An
# edit of `main` to a C one changes no declaration that the image needs, yet it
# must not keep the image of the D `main`.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_edit_to_c_main_stops_dependency_constructors(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "dependency" / "dub.sdl",
        f'name "{dub_name("cmain-dep")}"\ntargetType "library"\n',
    )
    write(
        tmp_path / "dependency" / "source" / "dep.d",
        """
        module dep;
        import core.stdc.stdio: puts;
        shared static this() { puts("dependency constructor ran"); }
        int answer() { return 42; }
        """,
    )
    app = tmp_path / "app"
    write(
        app / "dub.sdl",
        f'name "{dub_name("cmain-app")}"\n'
        f'dependency "{dub_name("cmain-dep")}" path="../dependency"\n',
    )
    main = app / "source" / "app.d"
    write(main, "module app;\nimport dep;\nint main() { return answer; }\n")
    first = run_sb(f"--backend={backend}", "--no-optimise-image", ".", cwd=app)
    assert first.returncode == 42, output(first)
    assert "dependency constructor ran" in first.stdout

    write(main, "module app;\nimport dep;\n"
          "extern(C) int main() { return answer; }\n")
    second = run_sb(f"--backend={backend}", "--no-optimise-image", ".", cwd=app)

    assert second.returncode == 42, output(second)
    assert "dependency constructor ran" not in second.stdout


@pytest.mark.parametrize("backend", BACKENDS)
def test_import_paths_stay_relative_to_caller(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "outside" / "imports" / "helper.d",
        "module helper;\nenum answer = 42;\n",
    )
    write(tmp_path / "outside" / "strings" / "payload.txt", "payload\n")
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import helper: answer;
        static assert(import("payload.txt") == "payload\\n");
        static assert(answer == 42);
        int main() { return 0; }
        """,
    )

    result = run_sb(
        f"--backend={backend}",
        "--import-path=imports",
        "--string-import-path=strings",
        str(tmp_path / "app"),
        cwd=tmp_path / "outside",
    )

    assert result.returncode == 0, result.stdout + result.stderr


# A dub build runs the `preBuildCommands` of the recipe before it compiles,
# in the package directory and with the `DUB_*` variables set, so a file they
# write is there for `import` to read.
@pytest.mark.parametrize("backend", ["native", *FILE_BACKENDS])
def test_pre_build_commands_run_before_the_project_is_read(
    tmp_path: Path, backend: str,
) -> None:
    app = tmp_path / "app"
    name = dub_name("pre-build")
    write(
        app / "dub.sdl",
        dub_project_recipe("pre-build")
        + 'stringImportPaths "generated"\n'
        + 'preBuildCommands "mkdir -p generated && '
        + 'echo $$DUB_ROOT_PACKAGE $$DUB_PACKAGE $$DUB_PACKAGE_VERSION '
        + '$$DUB_CONFIG $$DUB_BUILD_TYPE `basename $$DUB_PACKAGE_DIR` '
        + '`basename $$DUB_ROOT_PACKAGE_DIR` > generated/root.txt"\n',
    )
    write(
        app / "source" / "main.d",
        f"""
        module main;
        static assert(import("root.txt")
            == "{name} {name} ~master unittest unittest app app\\n");
        int main() {{ return 0; }}
        """,
    )

    result = run_program_backend(backend, app, tmp_path)

    assert result.returncode == 0, output(result)


# A dub build runs the pre-generate commands once, and `dub describe` runs
# them each time it runs: a start must not describe the project again.
@pytest.mark.parametrize("backend", ["native", *FILE_BACKENDS])
def test_pre_generate_commands_run_once_in_a_start(
    tmp_path: Path, backend: str,
) -> None:
    app = tmp_path / "app"
    write(
        app / "dub.sdl",
        dub_project_recipe("pre-generate")
        + 'preGenerateCommands "echo run >> $PACKAGE_DIR/runs.log"\n',
    )
    write(app / "source" / "main.d", "module main;\nint main() { return 0; }\n")

    result = run_program_backend(backend, app, tmp_path)

    assert result.returncode == 0, output(result)
    assert (app / "runs.log").read_text().splitlines() == ["run"]


# The pre-build commands run when the cached description of the project is
# not used: a second start with unchanged inputs runs nothing, and a changed
# input runs them again.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_pre_build_commands_run_again_only_when_inputs_change(
    tmp_path: Path, backend: str,
) -> None:
    app = tmp_path / "app"
    write(
        app / "dub.sdl",
        dub_project_recipe("pre-build-cache")
        + 'preBuildCommands "echo run >> runs.log"\n',
    )
    write(app / "source" / "main.d", "module main;\nint main() { return 0; }\n")
    runs = app / "runs.log"

    first = run_backend(backend, app, tmp_path)
    second = run_backend(backend, app, tmp_path)
    assert first.returncode == 0, output(first)
    assert second.returncode == 0, output(second)
    unchanged = runs.read_text().splitlines()

    write(app / "source" / "other.d", "module other;\n")
    third = run_backend(backend, app, tmp_path)

    assert third.returncode == 0, output(third)
    assert (unchanged, runs.read_text().splitlines()) == (["run"], ["run", "run"])


# A dub build stops when a pre-build command fails, and says which command
# failed, with what status and what output.
@pytest.mark.parametrize("backend", ["native", *FILE_BACKENDS])
def test_failing_pre_build_command_stops_the_run(
    tmp_path: Path, backend: str,
) -> None:
    app = tmp_path / "app"
    write(
        app / "dub.sdl",
        dub_project_recipe("pre-build-fails")
        + 'preBuildCommands "echo boom-line >&2; exit 3"\n',
    )
    write(app / "source" / "main.d", "module main;\nint main() { return 0; }\n")

    result = run_program_backend(backend, app, tmp_path)

    assert result.returncode != 0, output(result)
    assert "echo boom-line >&2; exit 3" in output(result)
    assert "3" in output(result)
    assert "boom-line" in output(result)


def run_program_backend(
    backend: str, app: Path, tmp_path: Path,
) -> subprocess.CompletedProcess[str]:
    if backend == "native":
        return subprocess.run(
            ["dub", "test", "-q", "--compiler=dmd"],
            capture_output=True, check=False, text=True, cwd=app,
        )
    return run_backend(backend, app, tmp_path)


# Compiled D runs the module destructors after `main`, and the output they
# write is flushed before the process ends.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_module_destructor_runs_after_main(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import std.stdio: writeln;
        shared static ~this() { writeln("dtor"); }
        void main() { writeln("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == ["main", "dtor"]


# Within a module the destructors run in reverse declaration order. The
# thread-local ones of the main thread run before the shared ones.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_module_destructors_run_in_reverse_order(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import std.stdio: writeln;
        shared static ~this() { writeln("shared 1"); }
        static ~this() { writeln("thread 1"); }
        shared static ~this() { writeln("shared 2"); }
        static ~this() { writeln("thread 2"); }
        void main() { writeln("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == [
        "main", "thread 2", "thread 1", "shared 2", "shared 1",
    ]


IMPORT_ORDERS = [("a_library", "b_main"), ("b_library", "a_main")]

IMPORT_ORDER_LINES = [
    "library constructor", "main constructor", "main",
    "main destructor", "library destructor",
]


def import_order_sources(library: str, main: str) -> dict[str, str]:
    return {
        f"{library}.d": f"""
            module {library};
            import std.stdio: writeln;
            shared static this() {{ writeln("library constructor"); }}
            shared static ~this() {{ writeln("library destructor"); }}
            """,
        f"{main}.d": f"""
            module {main};
            import {library};
            import std.stdio: writeln;
            shared static this() {{ writeln("main constructor"); }}
            shared static ~this() {{ writeln("main destructor"); }}
            void main() {{ writeln("main"); }}
            """,
    }


# A module's destructors run after those of every module that imports it:
# the reverse of the order its constructors ran. The module names set the
# order of the root modules, so the import decides in both cases.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
@pytest.mark.parametrize("library, main", IMPORT_ORDERS)
def test_module_destructors_run_in_reverse_import_order(
    tmp_path: Path, backend: str, library: str, main: str,
) -> None:
    for name, source in import_order_sources(library, main).items():
        write(tmp_path / "app" / name, source)

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == IMPORT_ORDER_LINES


# As above, for a program that is saved and then loaded.
def test_saved_program_orders_constructors_by_import(tmp_path: Path) -> None:
    assert_saved_program_runs_as_the_compiled_program(
        tmp_path, import_order_sources("b_library", "a_main"))


@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_module_destructor_runs_after_main_throws(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import std.stdio: writeln;
        shared static ~this() { writeln("dtor"); }
        void main() { throw new Exception("main failed"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 1, output(result)
    assert "main failed" in result.stderr
    assert guest_lines(result) == ["dtor"]


@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_module_destructor_that_throws_fails_the_program(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import std.stdio: writeln;
        shared static ~this() { writeln("not reached"); }
        shared static ~this() { throw new Exception("dtor failed"); }
        void main() { writeln("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 1, output(result)
    assert "dtor failed" in result.stderr
    assert guest_lines(result) == ["main"]


# A thread-local destructor runs on every thread that ends, and a joined
# thread has run it by the time `join` returns.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_thread_destructor_runs_when_thread_ends(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.thread: Thread;
        import std.stdio: writeln;
        static ~this() { writeln("thread destructor"); }
        void main() {
            auto thread = new Thread({ writeln("worker"); });
            thread.start;
            thread.join;
            writeln("main");
        }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == [
        "worker", "thread destructor", "main", "thread destructor",
    ]


# Compiled D with `-unittest` runs the unittests, not `main`, and then the
# module destructors.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_module_destructor_runs_after_unittests(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import std.stdio: writeln;
        shared static ~this() { writeln("dtor"); }
        unittest { writeln("unittest"); }
        void main() { writeln("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == ["unittest", "dtor"]


# Compiled D with `-unittest` runs the destructors even when a unittest
# failed, and `main` does not run.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_module_destructor_runs_after_failed_unittest(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import std.stdio: writeln;
        shared static ~this() { writeln("dtor"); }
        unittest { assert(false, "unittest failed"); }
        void main() { writeln("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 1, output(result)
    assert "dtor" in guest_lines(result)
    assert "main" not in guest_lines(result)


# Compiled D orders the modules by import: all shared constructors, imported
# module first, then all thread-local constructors. The destructors run in
# the reverse order. The file names sort the importing module first, so
# source order is not import order.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_module_constructors_and_destructors_follow_import_order(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "a_main.d",
        """
        module a_main;
        import z_library;
        import std.stdio: writeln;
        shared static this() { writeln("main shared constructor"); }
        static this() { writeln("main thread constructor"); }
        shared static ~this() { writeln("main shared destructor"); }
        static ~this() { writeln("main thread destructor"); }
        void main() { writeln("main"); }
        """,
    )
    write(
        tmp_path / "app" / "z_library.d",
        """
        module z_library;
        import std.stdio: writeln;
        shared static this() { writeln("library shared constructor"); }
        static this() { writeln("library thread constructor"); }
        shared static ~this() { writeln("library shared destructor"); }
        static ~this() { writeln("library thread destructor"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == [
        "library shared constructor", "main shared constructor",
        "library thread constructor", "main thread constructor",
        "main",
        "main thread destructor", "library thread destructor",
        "main shared destructor", "library shared destructor",
    ]


# druntime refuses to start a program whose modules with constructors import
# each other: it cannot order them.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_cyclic_module_constructors_fail_the_program(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "first.d",
        """
        module first;
        import second;
        import std.stdio: writeln;
        shared static this() { writeln("first constructor"); }
        void main() { writeln("main"); }
        """,
    )
    write(
        tmp_path / "app" / "second.d",
        """
        module second;
        import first;
        import std.stdio: writeln;
        shared static this() { writeln("second constructor"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 1, output(result)
    assert (
        "Cyclic dependency between module constructors/destructors"
        in result.stderr
    )
    assert guest_lines(result) == []


# druntime waits for the threads that are not daemons after the main
# thread's thread-local destructors and before the shared destructors.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_shared_destructors_wait_for_other_threads(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.thread: Thread;
        import core.time: msecs;
        import std.stdio: writeln;
        shared static ~this() { writeln("shared destructor"); }
        static ~this() { writeln("thread destructor"); }
        void main() {
            new Thread({
                Thread.sleep(300.msecs);
                writeln("worker");
            }).start;
            writeln("main");
        }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == [
        "main", "thread destructor", "worker", "thread destructor",
        "shared destructor",
    ]


# A spawned thread learns that its owner ended from the main thread's
# thread-local destructor of `std.concurrency`. druntime runs that
# destructor before it waits for the thread, so the program ends.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_spawned_thread_ends_before_shared_destructors(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import std.concurrency: OwnerTerminated, receive, spawn;
        import std.stdio: writeln;
        shared static ~this() { writeln("shared destructor"); }
        void worker() {
            try
                receive((int value) {});
            catch (OwnerTerminated)
                writeln("owner terminated");
        }
        void main() {
            spawn(&worker);
            writeln("main");
        }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == [
        "main", "owner terminated", "shared destructor",
    ]


# Every thread that druntime starts runs the thread-local constructors and
# destructors, also a thread that calls no function of the program.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_thread_without_program_code_runs_thread_constructors(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import std.parallelism: TaskPool;
        import std.stdio: writeln;
        static this() { writeln("thread constructor"); }
        static ~this() { writeln("thread destructor"); }
        void main() {
            auto pool = new TaskPool(1);
            pool.finish(true);
            writeln("main");
        }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == [
        "thread constructor", "thread constructor", "thread destructor",
        "main", "thread destructor",
    ]


# druntime prints a throwable that leaves a destructor as it prints one that
# leaves `main`: the class name, the file and the line, then the message.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_module_destructor_exception_has_the_druntime_format(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        shared static ~this() { throw new Exception("dtor failed"); }
        void main() {}
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 1, output(result)
    assert re.match(
        r"object\.Exception@.*main\.d\(\d+\): dtor failed\n", result.stderr,
    ), result.stderr


# The assert handler is one for the whole process, so no test in `bin/ut` can
# set it. An `assert` with no message gives the handler no text, and only the
# error has one. An empty message is a message, so then the error has no text.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_assert_handler_gets_the_failure(tmp_path: Path, backend: str) -> None:
    app = tmp_path / "app"
    app.mkdir()
    (app / "main.d").write_text(
        """module main;
import core.exception: assertHandler;
import std.stdio: writeln;

void handle(string file, size_t line, string message) nothrow {
    import std.path: baseName;
    try
        writeln(
            file.baseName, " ", line, " [", message, "]",
            message is null ? " none" : "",
        );
    catch (Exception) {}
}

void failAll(int zero, string text) {
    assert(zero);
    assert(zero, "literal");
    assert(zero, "");
    assert(zero, text);
}

void main() {
    assertHandler = &handle;
    failAll(0, "computed");
    assertHandler = null;
    foreach (message; ["", "x"])
        try
            assert(message == "x", "");
        catch (Error error)
            writeln("[", error.msg, "]");
    try
        failAll(0, null);
    catch (Error error)
        writeln("[", error.msg, "]");
}
""")

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert [line for line in result.stdout.splitlines()
            if line.startswith(("main.d", "["))] == [
        "main.d 16 [] none",
        "main.d 17 [literal]",
        "main.d 18 []",
        "main.d 19 [computed]",
        "[]",
        "[Assertion failure]",
    ], output(result)


# The unwinder of compiled D loses an exception that joins a later one of the
# same function. The cleanup of the first one catches the later one, so nothing
# can catch the first one any more, and the process ends.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_function_that_calls_itself_from_its_cleanup_loses_its_exception(
    tmp_path: Path, backend: str,
) -> None:
    app = tmp_path / "app"
    app.mkdir()
    (app / "main.d").write_text(
        """module main;
import core.stdc.stdio: printf, fflush, stdout;

void run(int depth) {
    try {
        scope(exit) if (depth) run(depth - 1);
        throw new Exception("failure");
    } catch (Exception exception) {
        printf("%s\n", exception.next is null ? "one".ptr : "joined".ptr);
        fflush(stdout);
    }
}

void main() {
    scope(exit) { printf("cleanup\n"); fflush(stdout); }
    run(1);
    printf("not reached\n");
}
""")

    result = run_app(tmp_path, backend)

    assert result.returncode == -signal.SIGABRT, output(result)
    assert result.stdout.splitlines()[:2] == ["joined", "cleanup"], output(result)
    assert "not reached" not in result.stdout, output(result)


# The exception of the outer `run` is for its `catch` of `Failure`. It joins the
# exception that the destructor threw, which nothing in `run` catches. The
# unwinder of compiled D still stops at that `catch`, finds that it does not take
# the exception, and ends the process.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_joined_exception_that_its_handler_does_not_take_ends_the_process(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdio: printf, fflush, stdout;

        class Failure: Error { this() { super("failure"); } }

        void fail(bool isError) {
            if (isError)
                throw new Failure;
            throw new Exception("exception");
        }

        struct Plain { ~this() {} }
        struct Throwing { ~this() { fail(false); } }

        void show(string text) {
            printf("%.*s\\n", cast(int) text.length, text.ptr);
            fflush(stdout);
        }

        void run(bool isNested) {
            try {
                void nested() {
                    try
                        run(false);
                    catch (Exception)
                        show("nested");
                }
                if (isNested)
                    nested;
            } catch (Failure)
                show("failure");
            Plain plain;
            Throwing throwing;
            fail(true);
        }

        void main() {
            show("start");
            try
                run(true);
            catch (Throwable)
                show("not reached");
        }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == -signal.SIGABRT, output(result)
    assert guest_lines(result) == ["start"], output(result)


# The failed `assert` writes its error over that of the failed index, because
# druntime has one object for both. The inner `catch` takes it. It then joins the
# failed index, whose clause is that of the outer `try`, and the code of dmd for
# the inner `try` has no such clause: it traps.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_joined_exception_with_no_clause_in_the_try_traps(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.exception: AssertError, RangeError;
        import core.stdc.stdio: puts;

        void index(int[] values, size_t position) { values[position] = 1; }
        void check(bool holds) { assert(holds); }

        void main() {
            try {
                try {
                    scope(exit) check(false);
                    index([], 0);
                } catch (AssertError)
                    puts("inner");
            } catch (RangeError)
                puts("outer");
            puts("end");
        }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == -signal.SIGILL, output(result)
    assert guest_lines(result) == [], output(result)


# `Thread.join` gives the caller the exception that left a thread-local
# destructor of the thread it joined. `join(false)` returns it, where `join`
# throws it again.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_join_returns_thread_destructor_exception(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.thread: Thread;
        import std.stdio: writeln;
        bool isWorker;
        static ~this() { if (isWorker) throw new Exception("dtor failed"); }
        void main() {
            auto thread = new Thread({ isWorker = true; });
            thread.start;
            writeln("joined: ", thread.join(false).msg);
            writeln("main");
        }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == ["joined: dtor failed", "main"]
    assert result.stderr == ""


# The C `exit` ends a compiled D program through druntime's image
# finalizer: the thread-local destructors of the calling thread run, then
# the shared ones, and the status is the argument of `exit`.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_exit_runs_module_destructors(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdlib: exit;
        import std.stdio: stdout, writeln;
        shared static ~this() { writeln("shared destructor"); stdout.flush; }
        static ~this() { writeln("thread destructor"); stdout.flush; }
        void main() {
            writeln("main");
            stdout.flush;
            exit(5);
        }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 5, output(result)
    assert guest_lines(result) == [
        "main", "thread destructor", "shared destructor",
    ]


# A module's thread-local destructor runs before that of a module it
# imports, also when the imported module is in a compiled dependency and
# the thread is not the main thread.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_thread_destructor_runs_before_that_of_a_dependency(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "dub.sdl",
        f"""
        name "{dub_name("app")}"
        targetType "library"
        dependency "{dub_name("dep")}" path="../dep"
        """,
    )
    write(
        tmp_path / "app" / "source" / "logic.d",
        """
        module logic;
        import dep;
        import core.thread: Thread;
        import std.stdio: writeln;
        static ~this() { writeln("program destructor"); }
        unittest {
            use;
            auto thread = new Thread({ use; writeln("worker"); });
            thread.start;
            thread.join;
            writeln("joined");
        }
        """,
    )
    write(
        tmp_path / "dep" / "dub.sdl",
        f"""
        name "{dub_name("dep")}"
        targetType "library"
        """,
    )
    write(
        tmp_path / "dep" / "source" / "dep.d",
        """
        module dep;
        import std.stdio: writeln;
        static ~this() { writeln("dependency destructor"); }
        void use() {}
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert [
        line for line in guest_lines(result) if "modules passed" not in line
    ] == [
        "worker", "program destructor", "dependency destructor", "joined",
        "program destructor", "dependency destructor",
    ]


def run_app(
    tmp_path: Path, backend: str, timeout_seconds: int = 120,
) -> subprocess.CompletedProcess[str]:
    if backend == "native":
        return run_native_app(tmp_path, timeout_seconds)

    return run_sb(
        f"--backend={backend}", "--no-optimise-image", str(tmp_path / "app"),
        cwd=tmp_path, timeout_seconds=timeout_seconds,
    )


# The program in `app`, built and run as compiled D builds and runs it.
def run_native_app(
    tmp_path: Path, timeout_seconds: int = 120,
) -> subprocess.CompletedProcess[str]:
    dmd = shutil.which("dmd")
    if dmd is None:
        pytest.skip("dmd, the reference compiler, is not on PATH")

    if any((tmp_path / "app" / recipe).exists()
           for recipe in ("dub.sdl", "dub.json")):
        return subprocess.run(
            ["dub", "test", "--compiler=dmd", "-q"],
            capture_output=True,
            check=False,
            text=True,
            timeout=timeout_seconds,
            cwd=tmp_path / "app",
        )

    executable = tmp_path / "native"
    sources = sorted(str(path) for path in (tmp_path / "app").glob("*.d"))
    compiled = subprocess.run(
        [dmd, "-unittest", f"-of={executable}", f"-od={tmp_path}", *sources],
        capture_output=True,
        check=False,
        text=True,
        timeout=120,
    )
    assert compiled.returncode == 0, output(compiled)

    return subprocess.run(
        [str(executable)],
        capture_output=True,
        check=False,
        text=True,
        timeout=120,
        cwd=tmp_path,
    )


# What the guest wrote to stdout, without the timing report `bin/sb` ends
# its output with.
def is_timing_line(line: str) -> bool:
    return re.fullmatch(r"[A-Za-z ]+:\s+[\d.]+ ms", line) is not None


def guest_lines(result: subprocess.CompletedProcess[str]) -> list[str]:
    return [
        line for line in result.stdout.splitlines()
        if not is_timing_line(line)
    ]


# A program that is saved and then loaded behaves as the same program
# compiled and run from RAM. The file does not depend on the JIT setting.
def test_saved_program_runs_as_the_compiled_program(tmp_path: Path) -> None:
    write(tmp_path / "app" / "main.d", """
        module main;
        int main() { return 3; }
        """)
    app = str(tmp_path / "app")
    common = ("--backend=bytecode", "--no-optimise-image")

    from_ram = run_sb(*common, app, cwd=tmp_path)
    assert from_ram.returncode == 3, output(from_ram)

    files = {}
    for name, flags in [("jit", []), ("no-jit", ["--no-jit"])]:
        files[name] = tmp_path / f"{name}.sbc"
        saved = run_sb(*common, *flags, f"--save={files[name]}", app,
                       cwd=tmp_path)
        assert saved.returncode == 0, output(saved)
    assert files["jit"].read_bytes() == files["no-jit"].read_bytes()

    for flags in ([], ["--no-jit"]):
        loaded = run_sb(*flags, f"--load={files['jit']}", cwd=tmp_path)
        assert loaded.returncode == from_ram.returncode, output(loaded)
        assert guest_lines(loaded) == guest_lines(from_ram)
        assert loaded.stderr == from_ram.stderr


# A program in `files` (path below `app`, source), saved and then loaded with
# and without the JIT, behaves as the same program compiled and run from RAM.
# Both runs get `arguments` as the arguments of `main`.
def assert_saved_program_runs_as_the_compiled_program(
    tmp_path: Path, files: dict[str, str], arguments: tuple[str, ...] = (),
) -> None:
    for name, text in files.items():
        write(tmp_path / "app" / name, text)
    app = str(tmp_path / "app")
    common = ("--backend=bytecode", "--no-optimise-image")
    main_arguments = ("--", *arguments) if arguments else ()

    from_ram = run_sb(*common, app, *main_arguments, cwd=tmp_path)
    saved = run_sb(*common, f"--save={tmp_path / 'program.sbc'}", app,
                   cwd=tmp_path)
    assert saved.returncode == 0, output(saved)

    # A second save runs in another process, with other addresses: the file
    # holds none of them.
    saved_again = run_sb(*common, f"--save={tmp_path / 'again.sbc'}", app,
                         cwd=tmp_path)
    assert saved_again.returncode == 0, output(saved_again)
    assert (tmp_path / "again.sbc").read_bytes() \
        == (tmp_path / "program.sbc").read_bytes()

    for flags in ([], ["--no-jit"]):
        loaded = run_sb(*flags, f"--load={tmp_path / 'program.sbc'}",
                        *main_arguments, cwd=tmp_path)
        assert loaded.returncode == from_ram.returncode, output(loaded)
        assert guest_lines(loaded) == guest_lines(from_ram)
        assert loaded.stderr == from_ram.stderr


def test_saved_program_with_constant_operands_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        int fib(int n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
        int fb() { return 41; }
        int main() { return fib(10) - 55 + fb() + 1; }
        """})


def test_saved_program_with_addresses_in_module_data_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        __gshared int x = 7;
        __gshared int* p = &x;
        struct Holder { int n; int* q; }
        __gshared Holder holder = Holder(2, &x);
        __gshared string[3] names = ["one", "two", "three"];
        int main() {
            *p += 1;
            assert(*holder.q == 8 && holder.q is &x);
            assert(names[2] == "three");
            return x + cast(int) names[1].length + holder.n;
        }
        """})


def test_saved_program_with_array_literal_data_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        static immutable string[] names = ["a", "bb", "ccc"];
        __gshared int[] numbers = [1, 2, 3];
        __gshared int target;
        struct Defaults { int* pointer = &target; string text = "x"; }
        __gshared Defaults defaults;
        int main() {
            return cast(int)(names.length + numbers.length
                + (defaults.pointer is &target ? 10 : 0) + defaults.text.length
                + *numbers.ptr);
        }
        """})


def test_saved_program_with_process_store_data_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {
        "main.d": """
        module main;
        import other: count, otherLiteral;
        struct Defaults { int a = 5; string s = "dflt"; double d = 1.5; }
        __gshared int variable;
        static this() { variable = 40; }
        int main() {
            Defaults d;
            assert(d.s == "dflt" && d.a == 5 && d.d == 1.5);
            return variable + count
                + ("shared literal".ptr is otherLiteral() ? 1 : 100);
        }
        """,
        "other.d": """
        module other;
        immutable(char)* otherLiteral() { return "shared literal".ptr; }
        __gshared int count = 1;
        """,
    })


# An append after `assumeSafeAppend` to an array of static data copies it, as
# in compiled D.
def test_saved_program_appends_to_arrays_of_static_data_as_compiled_d(
    tmp_path: Path,
) -> None:
    program = {"main.d": """
        module main;
        import core.stdc.stdio: printf;
        struct Stacks {
            int[] numbers = [0];
            bool[] flags = [false];
            void push() {
                numbers.assumeSafeAppend ~= 1;
                flags.assumeSafeAppend ~= true;
                numbers.length--;
                flags.length--;
            }
        }
        int main() {
            Stacks stacks;
            stacks.push();
            stacks.push();
            printf("%d %d %d\\n", cast(int) stacks.numbers.length,
                   stacks.numbers[0], stacks.flags[0] ? 1 : 0);
            return 0;
        }
        """}
    assert_saved_program_runs_as_the_compiled_program(tmp_path, program)
    from_ram = run_sb("--backend=bytecode", "--no-optimise-image",
                      str(tmp_path / "app"), cwd=tmp_path)
    assert from_ram.returncode == 0, output(from_ram)
    assert guest_lines(from_ram) == ["1 0 0"], output(from_ram)


def test_saved_program_with_host_calls_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdio: printf, puts;
        import core.stdc.stdlib: abs;
        int main() {
            puts("text");
            printf("%d %s\\n", abs(-4), "again".ptr);
            return 3;
        }
        """})


def test_saved_program_with_array_bounds_check_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        __gshared int[] numbers = [1, 2, 3];
        int main(string[] args) {
            const index = args.length + 1;
            return numbers[index] + numbers[index + 1];
        }
        """})


def test_saved_program_with_bounds_failure_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        __gshared int[] numbers = [1, 2, 3];
        int main() {
            const index = numbers.length + 2;
            return numbers[index];
        }
        """})


def test_saved_program_with_c_bounds_failure_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {
        "dub.sdl": f'name "{dub_name("c-bounds")}"\n'
                   'targetType "library"\n'
                   'dflags "-checkaction=C"\n',
        "source/app.d": """
        module app;
        __gshared int[] numbers = [1, 2, 3];
        unittest {
            const index = numbers.length + 2;
            cast(void) numbers[index];
        }
        """,
    })


def test_saved_program_with_intrinsics_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.atomic: atomicLoad, atomicStore, cas;
        import core.bitop: bsf, bswap, popcnt;
        import core.math: fabs, sin, sqrt;
        import core.stdc.stdarg: va_arg, va_end, va_list, va_start;
        extern(C) int sum(int count, ...) {
            va_list arguments;
            va_start(arguments, count);
            int total;
            foreach (i; 0 .. count)
                total += va_arg!int(arguments);
            va_end(arguments);
            return total;
        }
        shared int counter;
        int main(string[] args) {
            const one = cast(double) args.length;
            atomicStore(counter, 4);
            cas(&counter, 4, 6);
            return cast(int) sqrt(one * 16) + cast(int) fabs(-one)
                + cast(int) (sin(one * 0) * 10) + popcnt(0xF0u) + bsf(8u)
                + cast(int) (bswap(0x01000000u)) + sum(2, 3, 4)
                + atomicLoad(counter);
        }
        """})


def test_saved_program_with_halt_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {
        "dub.sdl": f'name "{dub_name("halt")}"\n'
                   'targetType "library"\n'
                   'dflags "-checkaction=halt"\n',
        "source/app.d": """
        module app;
        __gshared int[] numbers = [1, 2, 3];
        unittest {
            const index = numbers.length + 2;
            assert(index < numbers.length);
        }
        """,
    })


def test_saved_program_with_allocation_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        int main() {
            auto first = new int;
            *first = 5;
            auto second = new int;
            *second = *first + 3;
            return *first + *second;
        }
        """})


def test_saved_program_with_template_from_phobos_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import std.algorithm: max, min;
        int main() {
            return max(3, 9) + min(4, 2);
        }
        """})


def test_saved_program_with_function_pointer_and_delegate_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        int twice(int n) { return 2 * n; }
        struct Adder { int base; int add(int n) { return base + n; } }
        int apply(int function(int) f, int n) { return f(n); }
        int applyDelegate(int delegate(int) d, int n) { return d(n); }
        int main() {
            auto adder = Adder(10);
            int local = 3;
            return apply(&twice, 4) + applyDelegate(&adder.add, 5)
                + applyDelegate((int n) => n + local, 1);
        }
        """})


def test_saved_program_with_main_arguments_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdio: printf;
        int main(string[] args) {
            foreach (argument; args[1 .. $])
                printf("%.*s\\n", cast(int) argument.length, argument.ptr);
            return cast(int) args.length + 4;
        }
        """}, arguments=("alpha", "be"))


def test_saved_program_with_host_function_addresses_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.atomic: atomicLoad, atomicOp;
        import core.stdc.stdlib: abs, qsort;
        extern(C) int compare(const(void)* a, const(void)* b) {
            return *cast(const(int)*) a - *cast(const(int)*) b;
        }
        shared int counter;
        int main() {
            int[4] values = [4, 1, 3, 2];
            qsort(values.ptr, values.length, int.sizeof, &compare);
            extern(C) int function(int) absolute = &abs;
            atomicOp!"+="(counter, 3);
            return values[0] * 100 + values[3] * 10 + absolute(-2)
                + atomicLoad(counter);
        }
        """})


def test_saved_program_with_empty_array_literal_data_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        __gshared int[] numbers = [];
        int main() { return numbers.length == 0 ? 3 : 1; }
        """})


def test_saved_program_with_pointer_past_the_end_of_data_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        __gshared ubyte[4096] big;
        __gshared ubyte* end = big.ptr + big.length;
        int main() { return end - big.ptr == 4096 ? 3 : 1; }
        """})


def test_saved_program_with_empty_datum_at_the_end_of_a_block_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    # `big` fills a block, so the empty array is a datum at the end of it.
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        __gshared ubyte[4096] big;
        int main() {
            auto p = big.ptr;
            ubyte[0] empty = [];
            return empty.length == 0 && p !is null ? 3 : 1;
        }
        """})


def test_saved_program_with_function_literal_in_static_data_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        __gshared int function(int) f = (int x) => x + 1;
        int main() { return f(2); }
        """})


def test_saved_program_with_delegate_literal_in_static_data_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        __gshared int delegate(int) d = (int x) => x + 1;
        int main() { return d(2); }
        """})


def test_saved_program_with_guest_function_address_in_static_data_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        int twice(int n) { return 2 * n; }
        __gshared int function(int) f = &twice;
        int main() { return f(4); }
        """})


def test_saved_program_with_host_function_address_in_static_data_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdlib: abs;
        extern(C) __gshared int function(int) f = &abs;
        int main() { return f(-4); }
        """})


def test_saved_program_with_function_addresses_in_a_struct_default_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        int twice(int n) { return 2 * n; }
        struct Table { int function(int)[2] entries = [&twice, &twice]; }
        __gshared Table table;
        int main() { return table.entries[1](5); }
        """})


def test_saved_program_with_host_variable_address_in_data_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdio: stdout;
        __gshared shared(typeof(stdout))* p = &stdout;
        int main() { return p is &stdout ? 3 : 4; }
        """})


def test_saved_program_with_host_variable_address_plus_offset_in_data_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.time: tzname;
        __gshared const(char*)* q = &tzname[1];
        int main() { return q is &tzname[1] ? 3 : 4; }
        """})


# A saved program fails at a call of an absent function as the compiled
# program does.
ABSENT_FUNCTION_PROGRAM = """
    module main;
    extern(C) int snakebite_test_no_such_function(int);
    int main(string[] args) {
        if (args.length > COUNT)
            return snakebite_test_no_such_function(1);
        return 4;
    }
    """


def test_saved_program_that_never_calls_an_absent_function_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(
        tmp_path, {"main.d": ABSENT_FUNCTION_PROGRAM.replace("COUNT", "5")})


def test_saved_program_that_calls_an_absent_function_fails_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(
        tmp_path, {"main.d": ABSENT_FUNCTION_PROGRAM.replace("COUNT", "0")})
    from_ram = run_sb("--backend=bytecode", "--no-optimise-image",
                      str(tmp_path / "app"), cwd=tmp_path)
    assert from_ram.returncode != 0, output(from_ram)
    assert "declared by `snakebite_test_no_such_function`" in from_ram.stderr, (
        output(from_ram))


# A compile needs no address of a symbol of another object: a program that
# uses a symbol that no object defines saves, and fails when the code that
# uses it runs, with a failure that names the symbol. A use is a read or a
# write of a variable, or a call through the address of a function, and the
# failure names the symbol at any part of a variable.
@pytest.mark.parametrize(("symbol", "declared", "program", "dependency"), [
    ("snakebite_test_no_such_variable", "snakebite_test_no_such_variable", """
        module main;
        extern(C) extern __gshared int snakebite_test_no_such_variable;
        int main() { return snakebite_test_no_such_variable; }
        """, ""),
    ("snakebite_test_no_such_variable", "snakebite_test_no_such_variable", """
        module main;
        extern(C) extern __gshared int snakebite_test_no_such_variable;
        int main() {
            snakebite_test_no_such_variable = 3;
            return 4;
        }
        """, ""),
    ("snakebite_test_no_such_function", "snakebite_test_no_such_function", """
        module main;
        extern(C) int snakebite_test_no_such_function(int);
        int main() {
            auto function_ = &snakebite_test_no_such_function;
            return function_(1);
        }
        """, ""),
    ("snakebite_test_no_such_array", "snakebite_test_no_such_array", """
        module main;
        extern(C) extern __gshared int[1 << 20] snakebite_test_no_such_array;
        int main() { return snakebite_test_no_such_array[300_000]; }
        """, ""),
    # A `__gshared` variable and a class of a dependency that has no object
    # code: the `.di` file declares them, and nothing defines them.
    ("_D7missing11sharedValuei", "sharedValue", """
        module main;
        import missing;
        int main() { return sharedValue; }
        """, """
        module missing;
        __gshared int sharedValue = 3;
        """),
    ("_D7missing7Missing6__initZ", "Missing", """
        module main;
        import missing;
        int main() { return (new Missing).field; }
        """, """
        module missing;
        class Missing { int field; }
        """),
], ids=["read", "write", "call_through_address", "read_far_into_array",
        "read_shared_variable_of_a_dependency", "new_class_of_a_dependency"])
def test_saved_program_that_uses_an_absent_symbol_fails_when_the_use_runs(
    tmp_path: Path, symbol: str, declared: str, program: str,
    dependency: str,
) -> None:
    write(tmp_path / "app" / "main.d", program)
    write(tmp_path / "deps" / "missing.di", dependency)
    common = ("--backend=bytecode", "--no-optimise-image", "-I",
              str(tmp_path / "deps"))
    app = str(tmp_path / "app")
    from_ram = run_sb(*common, app, cwd=tmp_path)
    saved = run_sb(*common, f"--save={tmp_path / 'program.sbc'}", app,
                   cwd=tmp_path)
    assert saved.returncode == 0, output(saved)
    loaded = run_sb(f"--load={tmp_path / 'program.sbc'}", cwd=tmp_path)
    for result in (from_ram, loaded):
        assert result.returncode != 0, output(result)
        assert f"symbol `{symbol}` declared by `{declared}`" in result.stderr, (
            output(result))


# The type information of `noreturn`, which druntime does not define, and an
# object of a class of druntime: a save names each symbol from its
# declaration.
def test_saved_program_with_noreturn_type_information_and_a_druntime_class_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdio: printf;
        enum Never : noreturn* { none = null }
        int main() {
            auto never = (cast(TypeInfo_Pointer) typeid(Never).base).next;
            const name = never.toString;
            printf("%.*s %d\\n", cast(int) name.length, name.ptr,
                cast(int) never.tsize);
            scope exception = new Exception("scoped");
            printf("%.*s\\n", cast(int) exception.msg.length,
                exception.msg.ptr);
            return 3;
        }
        """})


def test_call_of_an_absent_function_names_its_declaration_on_each_backend(
    tmp_path: Path,
) -> None:
    write(tmp_path / "app" / "main.d", """
        module main;
        int absentFunction(int);
        int main() { return absentFunction(1); }
        """)
    for backend in ("interpreter", "bytecode"):
        result = run_sb(f"--backend={backend}", str(tmp_path / "app"),
                        cwd=tmp_path)
        assert result.returncode != 0, output(result)
        assert "declared by `absentFunction`" in result.stderr, (
            backend, output(result))


# Runs a program that calls a function of readline, in a project with the lines
# `libraries` in its recipe.
def run_with_readline(
    tmp_path: Path, backend: str, libraries: str,
) -> subprocess.CompletedProcess[str]:
    write(tmp_path / "app" / "dub.sdl",
          dub_project_recipe("needs-readline") + libraries)
    write(tmp_path / "app" / "source" / "main.d", """
        module main;
        extern(C) void using_history();
        int main() {
            using_history;
            return 4;
        }
        """)
    return run_app(tmp_path, backend)


@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_program_calls_a_library_that_only_the_recipe_names(
    tmp_path: Path, backend: str,
) -> None:
    result = run_with_readline(tmp_path, backend, 'libs "readline"\n')

    assert result.returncode == 4, output(result)


# A native link of this program fails. The REPL uses readline, and a program
# must not find the readline of the REPL.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_program_that_does_not_name_readline_does_not_find_it(
    tmp_path: Path, backend: str,
) -> None:
    result = run_with_readline(tmp_path, backend, "")

    assert result.returncode != 0, output(result)
    assert "cannot resolve the symbol `using_history`" in result.stderr, (
        output(result))


def test_fused_frontend_calls_a_library_that_only_the_recipe_names(
    tmp_path: Path,
) -> None:
    run_with_readline(tmp_path, "bytecode", 'libs "readline"\n')

    result = run_sb("--frontend=fused", "--no-optimise-image",
                    str(tmp_path / "app"), cwd=tmp_path)

    assert result.returncode == 4, output(result)


# The C library `answer`, in the directory `lib` of the project `app`.
def write_answer_library(
    tmp_path: Path, is_shared: bool, value: int = 42,
) -> None:
    library = tmp_path / "app" / "lib"
    source = library / "answer.c"
    write(source, f"int answer(void) {{ return {value}; }}\n")
    if is_shared:
        commands = [["cc", "-shared", "-fPIC", str(source),
                     "-Wl,-soname,libanswer.so",
                     "-o", str(library / "libanswer.so")]]
    else:
        member = str(library / "answer.o")
        commands = [
            ["cc", "-c", "-fPIC", str(source), "-o", member],
            ["ar", "rcs", str(library / "libanswer.a"), member],
        ]
    for command in commands:
        subprocess.run(command, check=True, timeout=60)


def run_with_answer_library(
    tmp_path: Path, backend: str, recipe: str, is_shared: bool, call: str,
) -> subprocess.CompletedProcess[str]:
    write_answer_library(tmp_path, is_shared)
    write(tmp_path / "app" / "dub.sdl",
          dub_project_recipe("names-library") + recipe + "\n")
    write(tmp_path / "app" / "source" / "prog.d", """
        module prog;
        import core.stdc.stdio: printf;
        extern(C) int answer();
        unittest { printf("value %%d\\n", %s); }
        void main() { }
        """ % call)
    return run_app(tmp_path, backend)


# Each way in which a recipe can name a library for the linker. dub links in the
# directory of the project, so a relative path is relative to that.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
@pytest.mark.parametrize("is_shared, recipe", [
    (True, 'libs "answer"\nlflags "-L$PACKAGE_DIR/lib"'
        ' "-rpath=$PACKAGE_DIR/lib"'),
    (True, 'libs "answer"\nlflags "-Llib" "-rpath" "$$ORIGIN/lib"'),
    (True, 'lflags "-l:libanswer.so" "-Llib" "-rpath=$PACKAGE_DIR/lib"'),
    (True, 'lflags "lib/libanswer.so" "-rpath=$PACKAGE_DIR/lib"'),
    (True, 'dflags "-L-lanswer" "-L-Llib" "-L-rpath=$PACKAGE_DIR/lib"'),
    (False, 'libs "answer"\nlflags "-Llib"'),
    (False, 'lflags "lib/libanswer.a"'),
])
def test_program_calls_the_library_that_its_recipe_names(
    tmp_path: Path, backend: str, is_shared: bool, recipe: str,
) -> None:
    result = run_with_answer_library(
        tmp_path, backend, recipe, is_shared, call="answer")

    assert result.returncode == 0, output(result)
    assert "value 42" in guest_lines(result), output(result)


# The dynamic loader looks for the library in the directory of the executable,
# also when no code calls it.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_program_does_not_call_the_library_next_to_its_executable(
    tmp_path: Path, backend: str,
) -> None:
    result = run_with_answer_library(
        tmp_path, backend,
        'libs "answer"\nlflags "-L$PACKAGE_DIR/lib" "-rpath=$$ORIGIN/lib"',
        is_shared=True, call="7")

    assert result.returncode == 0, output(result)
    assert "value 7" in guest_lines(result), output(result)


# These flags say what the executable is. With no library to load, there is no
# code for an image to hold.
@pytest.mark.parametrize("flag", [
    "-static", "-pie", "--version-script=lib/versions.map", "-Llib",
])
def test_linker_flag_that_names_no_library_builds_no_image(
    tmp_path: Path, flag: str,
) -> None:
    write(tmp_path / "app" / "lib" / "versions.map", "{ global: *; };\n")

    result = run_with_answer_library(
        tmp_path, "bytecode", f'lflags "{flag}"', is_shared=True, call="7")

    assert result.returncode == 0, output(result)
    assert "value 7" in guest_lines(result), output(result)
    assert not list((tmp_path / "app").glob(".snakebite/*/images/**/*.so"))


# A flag for the executable has no effect on the libraries of the same project.
@pytest.mark.parametrize("flag", ["-pie", "--version-script=lib/versions.map"])
def test_linker_flag_of_the_executable_is_not_for_the_library(
    tmp_path: Path, flag: str,
) -> None:
    write(tmp_path / "app" / "lib" / "versions.map", "{ local: *; };\n")

    result = run_with_answer_library(
        tmp_path, "bytecode", f'libs "answer"\nlflags "-Llib" "{flag}"',
        is_shared=False, call="answer")

    assert result.returncode == 0, output(result)
    assert "value 42" in guest_lines(result), output(result)


# The C files of a native library, by the name of the object file. The member
# `unused` of a static library is one that no program here needs: it calls a
# function that nothing defines, it has a constructor, and its code is not
# position independent, so a link that takes it fails or prints too much.
NATIVE_OBJECTS = {
    "foo": "int foo(void) { return 1; }",
    "wrap": """
        int __real_foo(void);
        int __wrap_foo(void) { return 98 + __real_foo(); }
        """,
    "unused": """
        #include <stdio.h>
        extern int missing_datum;
        int missing_function(void);
        int foo_unused(void) { return missing_function() + missing_datum; }
        __attribute__((constructor)) void start(void) { puts("unused starts"); }
        """,
    "first": "int first(void) { return 1; } int twice(void) { return 5; }",
    "second": "int second(void) { return 2; } int twice(void) { return 5; }",
    "partial": """
        int missing_function(void);
        int partial(int all) { return all ? missing_function() : 8; }
        """,
    "data": "int datum = 5; __thread int per_thread = 6;",
    "getppid": "int getppid(void) { return 78; }",
}

# The libraries in the directory `lib` of the project, with their members.
STATIC_LIBRARIES = {
    "foo": ["foo", "wrap", "unused"],
    "one": ["foo", "first"],
    "two": ["second", "unused"],
    "clash": ["second"],
    "partial": ["partial"],
    "data": ["data", "unused"],
    "process": ["getppid"],
}
SHARED_LIBRARIES = {"shared": ["foo"], "sharedprocess": ["getppid"]}


def write_native_libraries(library: Path) -> None:
    def run(*command: str) -> None:
        subprocess.run(command, check=True, timeout=60, cwd=library)

    for name, text in NATIVE_OBJECTS.items():
        write(library / f"{name}.c", text)
        position = "-fno-pic" if name == "unused" else "-fPIC"
        run("cc", "-c", position, f"{name}.c", "-o", f"{name}.o")
    for name, members in STATIC_LIBRARIES.items():
        run("ar", "rcs", f"lib{name}.a", *(f"{it}.o" for it in members))
    for name, members in SHARED_LIBRARIES.items():
        run("cc", "-shared", f"-Wl,-soname,lib{name}.so", "-o", f"lib{name}.so",
            *(f"{it}.o" for it in members))
    write(library / "link.rsp", "lib/foo.o\n")
    write(library / "libs.ld", "INPUT(lib/libfoo.a)\n")
    write(library / "answerpackage.pc", f"""
Name: answerpackage
Description: has another name than its library
Version: 1
Libs: -L{library} -lfoo
""".lstrip())


# What a project gives the linker, the declarations of its root module, the
# value that it prints and the text of that value.
@dataclass(frozen=True)
class NativeLink:
    recipe: str
    declarations: str = "extern(C) int foo();"
    value: str = "foo"
    printed: str = "1"


NATIVE_LINKS = {
    "a_name": NativeLink('libs "foo"\nlflags "-Llib"'),
    "a_file_and_a_name": NativeLink(
        'sourceFiles "lib/libfoo.a"\nlibs "foo"\nlflags "-Llib"'),
    "a_path_and_a_name": NativeLink(
        'libs "foo"\nlflags "lib/libfoo.a" "-Llib"'),
    "an_unused_definition_in_two_libraries": NativeLink(
        'libs "one" "two"\nlflags "-Llib"', value="foo"),
    "allowed_definitions": NativeLink(
        'libs "one" "clash"\n'
        'lflags "-Llib" "--allow-multiple-definition"',
        "extern(C) int first(); extern(C) int second();",
        "10 * first + second", "12"),
    "another_function": NativeLink(
        'libs "foo"\nlflags "-Llib" "--wrap=foo"', printed="99"),
    "another_function_through_a_pointer": NativeLink(
        'libs "foo"\nlflags "-Llib" "--wrap=foo"',
        "extern(C) int foo();"
        " int indirect() { auto pointer = &foo; return pointer(); }",
        "indirect", "99"),
    "another_function_through_data": NativeLink(
        'libs "foo"\nlflags "-Llib" "--wrap=foo"',
        "extern(C) int foo(); __gshared pointer = &foo;", "pointer()", "99"),
    "another_name": NativeLink(
        'libs "foo"\nlflags "-Llib" "--defsym=other=foo"',
        "extern(C) int foo(); extern(C) int other();",
        "10 * foo + other", "11"),
    # Some linkers bind every symbol on load by default. This program needs
    # the loader to resolve the missing symbol only if the call runs.
    "a_symbol_that_may_be_missing": NativeLink(
        'libs "partial"\n'
        'lflags "-Llib" "--unresolved-symbols=ignore-all" "-z" "lazy"',
        "extern(C) int partial(int);", "partial(0)", "8"),
    "an_object_file": NativeLink('lflags "lib/foo.o"'),
    "an_object_file_of_the_recipe": NativeLink('sourceFiles "lib/foo.o"'),
    "a_response_file": NativeLink('lflags "@lib/link.rsp"'),
    "a_linker_script": NativeLink('lflags "lib/libs.ld"'),
    "a_directory_for_the_loader": NativeLink(
        'libs "shared"\nlflags "-Llib" "-R$PACKAGE_DIR/lib"'),
    "a_directory_for_the_loader_as_two_arguments": NativeLink(
        'libs "shared"\nlflags "-Llib" "-R" "$PACKAGE_DIR/lib"'),
    "the_directory_of_the_executable": NativeLink(
        'libs "shared"\nlflags "-Llib"\ndflags "-L-rpath=$$ORIGIN/lib"'),
    "a_package_of_pkg_config": NativeLink('libs "answerpackage"'),
    "variables": NativeLink(
        'libs "data"\nlflags "-Llib"',
        "extern(C) extern __gshared int datum; extern(C) extern int per_thread;",
        "10 * datum + per_thread", "56"),
    "a_function_of_the_process": NativeLink(
        'libs "process"\nlflags "-Llib"', "extern(C) int getppid();",
        "getppid", "78"),
    "a_function_of_the_process_in_a_shared_library": NativeLink(
        'libs "sharedprocess"\nlflags "-Llib" "-rpath=$PACKAGE_DIR/lib"',
        "extern(C) int getppid();", "getppid", "78"),
    # The code generator drops the call, so the program names no such symbol.
    "a_call_for_compile_time": NativeLink(
        'libs "foo"\nlflags "-Llib"',
        "extern(C) int foo(); extern(C) int nowhere();"
        " int either() { if (__ctfe) return nowhere(); return foo(); }",
        "either"),
    # The root module defines what another declaration in it names.
    "a_function_of_the_program": NativeLink(
        'libs "foo"\nlflags "-Llib"',
        "extern(C) int foo();"
        ' pragma(mangle, "own_symbol") int defined() { return 3; }'
        ' pragma(mangle, "own_symbol") int declared();',
        "10 * foo + declared", "13"),
    "a_name_for_the_loader": NativeLink(
        'libs "shared"\nlflags "-Llib" "-rpath=$PACKAGE_DIR/lib"',
        "extern(C) int foo();"
        " int loaded() { import core.sys.posix.dlfcn;"
        ' auto pointer = dlsym(dlopen(null, RTLD_LAZY), "getpid");'
        " return pointer is null ? 0 : foo(); }",
        "loaded"),
}


def native_link_project(tmp_path: Path, link: NativeLink) -> Path:
    app = tmp_path / "app"
    write_native_libraries(app / "lib")
    write(app / "dub.sdl",
          dub_project_recipe("native-link") + link.recipe + "\n")
    write(app / "source" / "prog.d", f"""
        module prog;
        import core.stdc.stdio: printf;
        {link.declarations}
        unittest {{ printf("value %d\\n", {link.value}); }}
        void main() {{ }}
        """)
    return app


# How a native link and each way to run a program without one start a project.
LINK_RUNNERS = {
    "native": ["dub", "test", "--compiler=dmd", "-q"],
    "bytecode": ["--backend=bytecode", "--no-optimise-image", "."],
    "interpreter": ["--backend=interpreter", "--no-optimise-image", "."],
    "fused": ["--frontend=fused", "--no-optimise-image", "."],
    "module build": ["--build=module", "."],
}


def run_native_link(
    app: Path, runner: str,
) -> subprocess.CompletedProcess[str]:
    env = os.environ | {"PKG_CONFIG_PATH": str(app / "lib")}
    arguments = LINK_RUNNERS[runner]
    if runner != "native":
        return run_sb(*arguments, cwd=app, env=env)
    return subprocess.run(
        arguments, capture_output=True, check=False, text=True, timeout=300,
        cwd=app, env=env)


# The fused frontend stops at the constructs of these programs, whatever the
# project links.
NOT_IN_FUSED = {"another_function_through_data", "a_function_of_the_program"}


# The linker decides which code a symbol of the program means. It takes from a
# static library only what the program needs, and an argument can give a symbol
# another meaning.
@pytest.mark.parametrize("name, runner", [
    (name, runner) for name in NATIVE_LINKS for runner in LINK_RUNNERS
    if runner != "fused" or name not in NOT_IN_FUSED
])
def test_program_has_the_symbols_of_its_native_link(
    tmp_path: Path, name: str, runner: str,
) -> None:
    link = NATIVE_LINKS[name]
    app = native_link_project(tmp_path, link)

    result = run_native_link(app, runner)

    assert result.returncode == 0, output(result)
    lines = [line for line in guest_lines(result)
             if line.startswith(("value", "unused"))]
    assert lines == [f"value {link.printed}"], output(result)


# A dependency that dub builds calls the function too, and the program calls it
# only through that dependency.
@pytest.mark.parametrize("runner", LINK_RUNNERS)
def test_dependency_has_the_symbols_of_the_native_link(
    tmp_path: Path, runner: str,
) -> None:
    app = native_link_project(tmp_path, NativeLink(
        f'dependency "{dub_name("link-dep")}" path="../dep"\n'
        'libs "foo"\nlflags "-Llib" "--wrap=foo"',
        "import dep;", "throughDependency", "99"))
    write(tmp_path / "dep" / "dub.sdl",
          f'name "{dub_name("link-dep")}"\ntargetType "library"\n')
    write(tmp_path / "dep" / "source" / "dep.d", """
        module dep;
        extern(C) int foo();
        int throughDependency() { return foo(); }
        """)

    result = run_native_link(app, runner)

    assert result.returncode == 0, output(result)
    assert "value 99" in guest_lines(result), output(result)


# A static library of D code that dub does not build. The program calls a
# function, makes an object of a class, uses a struct with a destructor and a
# thread-local variable. The constructor of the module runs because the program
# imports the module.
@pytest.mark.parametrize("runner, uses, printed", [
    *((runner, """
        class Derived : Base { }
        int all() {
            auto base = new Base;
            Base derived = new Derived;
            { auto held = Held(3); }
            return base.value + derived.value + perThread + plain + dropped;
        }
        """, 28) for runner in LINK_RUNNERS if runner != "fused"),
    *((runner, "int all() { return perThread + plain; }", 17)
      for runner in LINK_RUNNERS),
    *((runner, "int all() { return 9; }", 9) for runner in LINK_RUNNERS),
])
def test_program_uses_a_built_library_of_d_code(
    tmp_path: Path, runner: str, uses: str, printed: int,
) -> None:
    app = native_link_project(tmp_path, NativeLink(
        'sourceFiles "lib/libprebuilt.a"\nimportPaths "source" "imports"',
        f"import built.built; {uses}", "all"))
    write(app / "imports" / "built" / "built.d", """
        module built.built;
        import core.stdc.stdio: puts;
        shared static this() { puts("value starts"); }
        class Base { int value() { return 4; } }
        struct Held { int number; ~this() { dropped += number; } }
        __gshared int dropped;
        int perThread = 7;
        int plain() { return 10; }
        """)
    compiler = "dmd" if runner == "native" else IMAGE_COMPILER
    subprocess.run(
        [compiler, "-lib", "-of=lib/libprebuilt.a", "imports/built/built.d"],
        check=True, timeout=60, cwd=app)

    result = run_native_link(app, runner)

    assert result.returncode == 0, output(result)
    lines = [line for line in guest_lines(result) if line.startswith("value")]
    assert lines == ["value starts", f"value {printed}"], output(result)


# A symbol that nothing defines is an error where code uses it (ADR-0009), also
# when the linker decides what the symbols mean.
@pytest.mark.parametrize("runner", ["bytecode", "interpreter", "fused"])
@pytest.mark.parametrize("is_called", [False, True])
def test_missing_symbol_is_an_error_where_code_uses_it(
    tmp_path: Path, runner: str, is_called: bool,
) -> None:
    app = native_link_project(tmp_path, NativeLink(
        'libs "foo"\nlflags "-Llib" "--unresolved-symbols=ignore-all"',
        "extern(C) int foo(); extern(C) int nowhere();"
        f" __gshared bool isCalled = {str(is_called).lower()};"
        " int either() { if (isCalled) return nowhere(); return foo(); }",
        "either"))

    result = run_native_link(app, runner)

    if is_called:
        assert result.returncode != 0, output(result)
        assert "cannot resolve the symbol `nowhere`" in result.stderr
    else:
        assert result.returncode == 0, output(result)
        assert "value 1" in guest_lines(result), output(result)


def test_link_keeps_a_definition_named_undefined(tmp_path: Path) -> None:
    app = native_link_project(tmp_path, NativeLink(
        'libs "foo"\nlflags "-Llib" "--unresolved-symbols=ignore-all" "-z" "lazy"',
        "extern(C) int undefined(); extern(C) int nowhere();"
        " __gshared bool callsMissing;"
        " int either() { return callsMissing ? nowhere() : undefined(); }",
        "either", "29"))
    lib = app / "lib"
    write(lib / "undefined.c", "int undefined(void) { return 29; }\n")
    for command in (["cc", "-fPIC", "-c", "undefined.c"],
                    ["ar", "rcs", "libfoo.a", "undefined.o"]):
        subprocess.run(command, cwd=lib, check=True, timeout=60)

    result = run_native_link(app, "bytecode")

    assert result.returncode == 0, output(result)
    assert "value 29" in guest_lines(result), output(result)


def test_link_can_wrap_an_ldc_weak_declaration(tmp_path: Path) -> None:
    app = native_link_project(tmp_path, NativeLink(
        'sourceFiles "lib/foo.o" "lib/wrap.o"\nlflags "--wrap=foo"',
        "pragma(LDC_extern_weak) extern(C) int foo();", printed="99"))

    result = run_native_link(app, "bytecode")

    assert result.returncode == 0, output(result)
    assert "value 99" in guest_lines(result), output(result)


@pytest.mark.parametrize("runner", ["bytecode", "interpreter", "module build"])
@pytest.mark.parametrize("recipe, printed", [
    pytest.param("", "78", id="undefined"),
    pytest.param('libs "foo" "data"\nlflags "-Llib"', "78", id="archive"),
    pytest.param('sourceFiles "lib/foo.o" "lib/data.o"', "15", id="objects"),
])
def test_link_of_weak_references(
    tmp_path: Path, runner: str, recipe: str, printed: str,
) -> None:
    app = native_link_project(tmp_path, NativeLink(
        recipe, """
        pragma(LDC_extern_weak) extern(C) int foo();
        pragma(LDC_extern_weak) extern(C) extern __gshared int datum;
        int value() {
            return 10 * (&foo is null ? 7 : foo()) + (&datum is null ? 8 : datum);
        }
        """, "value", printed))

    result = run_native_link(app, runner)

    assert result.returncode == 0, output(result)
    assert f"value {printed}" in guest_lines(result), output(result)


@pytest.mark.parametrize("runner", ["bytecode", "interpreter", "module build"])
def test_strong_reference_takes_an_archive_member_used_by_a_weak_reference(
    tmp_path: Path, runner: str,
) -> None:
    app = native_link_project(tmp_path, NativeLink(
        'libs "foo"\nlflags "-Llib"',
        """import strong: strongValue;
        pragma(LDC_extern_weak) extern(C) int foo();
        int value() { return strongValue() + (&foo is null ? 7 : foo()); }
        """, "value", "2"))
    write(app / "source" / "strong.d", """
        module strong;
        extern(C) int foo();
        int strongValue() { return foo(); }
        """)

    result = run_native_link(app, runner)

    assert result.returncode == 0, output(result)
    assert "value 2" in guest_lines(result), output(result)


@pytest.mark.parametrize("runner", ["bytecode", "module build"])
@pytest.mark.parametrize("body", [
    pytest.param("return 77;", id="wrapper"),
    pytest.param("return __real_foo() + 35;", id="calls-original"),
])
def test_link_can_wrap_a_call_to_a_function_of_another_root_module(
    tmp_path: Path, runner: str, body: str,
) -> None:
    app = native_link_project(tmp_path, NativeLink(
        'lflags "lib/librootwrap.a" "--wrap=foo"', printed="77"))
    write(app / "source" / "own.d", """
        module own;
        extern(C) int foo() { return 42; }
        """)
    lib = app / "lib"
    write(lib / "rootwrap.c",
          f"int __real_foo(void); int __wrap_foo(void) {{ {body} }}\n")
    for command in (["cc", "-fPIC", "-c", "rootwrap.c"],
                    ["ar", "rcs", "librootwrap.a", "rootwrap.o"]):
        subprocess.run(command, cwd=lib, check=True, timeout=60)

    result = run_native_link(app, runner)

    assert result.returncode == 0, output(result)
    assert "value 77" in guest_lines(result), output(result)


def test_module_build_reuses_unchanged_root_wrappers(tmp_path: Path) -> None:
    app = native_link_project(tmp_path, NativeLink(
        'sourceFiles "lib/wrap.o"\nlflags "--wrap=foo"',
        "extern(C) int foo();", "foo", "77"))
    write(app / "source" / "own.d", """
        module own;
        extern(C) int foo() { return 42; }
        """)
    lib = app / "lib"

    def make_wrapper(expression: str) -> None:
        write(lib / "wrap.c", f"""
            int __real_foo(void);
            int __wrap_foo(void) {{ return {expression}; }}
            """)
        subprocess.run(["cc", "-fPIC", "-c", "wrap.c"], cwd=lib, check=True,
                       timeout=60)

    def expect(value: int) -> None:
        result = run_native_link(app, "module build")
        assert result.returncode == 0, output(result)
        assert f"value {value}" in guest_lines(result), output(result)

    make_wrapper("__real_foo() + 35")
    expect(77)
    image, = app.glob(".snakebite/*/build/module/image.so")
    built = image.stat().st_mtime_ns
    expect(77)
    assert image.stat().st_mtime_ns == built

    companion = image.with_name("image.so.root-provider")
    companion.unlink()
    expect(77)
    assert companion.is_file()
    assert image.stat().st_mtime_ns != built

    make_wrapper("66")
    expect(66)
    built = image.stat().st_mtime_ns
    expect(66)
    assert image.stat().st_mtime_ns == built

    make_wrapper("__real_foo() + 36")
    expect(78)


def test_module_load_keeps_its_root_image_during_a_rebuild(tmp_path: Path) -> None:
    app = tmp_path / "app"
    recipe = dub_project_recipe("root-image-rebuild")

    def revision(function: str, number: int, increment: int) -> None:
        write(app / "dub.sdl", recipe + 'sourceFiles "lib/wrap.o"\n'
              f'lflags "--wrap={function}"\n')
        write(app / "source" / "own.d", f"""
            module own;
            extern(C) int {function}() {{ return {number}; }}
            """)
        write(app / "source" / "prog.d", f"""
            module prog;
            import core.stdc.stdio: printf;
            extern(C) int {function}();
            unittest {{ printf("value %d\\n", {function}()); }}
            void main() {{}}
            """)
        write(app / "lib" / "wrap.c", f"""
            int __real_{function}(void);
            int __wrap_{function}(void) {{
                return __real_{function}() + {increment};
            }}
            """)
        subprocess.run(["cc", "-fPIC", "-c", "wrap.c"], cwd=app / "lib",
                       check=True, timeout=60)

    # Stop the first process after it opens the old image, while it can still
    # observe a replacement of the provider if it opens that provider late.
    pause_source = tmp_path / "pause.c"
    write(pause_source, r"""
        #define _GNU_SOURCE
        #include <dlfcn.h>
        #include <fcntl.h>
        #include <stdarg.h>
        #include <string.h>
        #include <unistd.h>

        int open64(const char *path, int flags, ...) {
            int (*actual)(const char *, int, ...) = dlsym(RTLD_NEXT, "open64");
            mode_t mode = 0;
            if (flags & O_CREAT) {
                va_list args;
                va_start(args, flags);
                mode = va_arg(args, int);
                va_end(args);
            }
            if ((flags & O_WRONLY) && strstr(path, "/snakebite-roots-") &&
                    strcmp(strrchr(path, '/'), "/image.so") == 0) {
                char resume;
                if (write(STDOUT_FILENO, "paused\n", 7) != 7 ||
                        read(STDIN_FILENO, &resume, 1) != 1)
                    _exit(125);
            }
            return actual(path, flags, mode);
        }
        """)
    pause = tmp_path / "pause.so"
    subprocess.run(["cc", "-shared", "-fPIC", pause_source, "-o", pause],
                   check=True, timeout=60)

    revision("foo", 42, 35)
    warm = run_native_link(app, "module build")
    assert warm.returncode == 0, output(warm)
    assert "value 77" in guest_lines(warm), output(warm)

    command = [sb_path(), *LINK_RUNNERS["module build"]]
    with subprocess.Popen(command, cwd=app, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          env=os.environ | {"LD_PRELOAD": str(pause)},
                          text=True) as old:
        try:
            assert old.stdout is not None
            assert select.select([old.stdout], [], [], 40)[0], (
                "the old run did not reach the image copy")
            assert old.stdout.readline().strip() == "paused"
            revision("bar", 50, 69)
            new = run_native_link(app, "module build")
            assert new.returncode == 0, output(new)
            assert "value 119" in guest_lines(new), output(new)
            old_output, _ = old.communicate("\n", timeout=40)
            assert old.returncode == 0, old_output
            assert "value 77" in old_output.splitlines(), old_output
        finally:
            if old.poll() is None:
                old.kill()


# These runtime paths can give a native caller an entry for a root function.
@pytest.mark.parametrize("runner", [*PROGRAM_BACKENDS, "module build"])
@pytest.mark.parametrize("language, guest, native", [
    pytest.param("c", """
        private struct Hidden { int x, y; }
        extern(C) Hidden guestAnswer() { return Hidden(42, 0); }
        """, """
        struct Hidden { int x, y; };
        struct Hidden guestAnswer(void);
        int nativeCaller(void) { return guestAnswer().x; }
        """, id="private-aggregate"),
    pytest.param("cpp", """
        extern(C++) int guestAnswer() { return 42; }
        """, """
        int guestAnswer();
        extern "C" int nativeCaller() { return guestAnswer(); }
        """, id="cpp-linkage"),
    pytest.param("c", """
        import core.stdc.stdarg: va_arg;
        extern(C) int guestAnswer(int fixed, ...) {
            return fixed + cast(int) va_arg!double(_argptr) + va_arg!int(_argptr);
        }
        """, """
        int guestAnswer(int fixed, ...);
        int nativeCaller(void) { return guestAnswer(20, 10.5, 12); }
        """, id="c-variadic"),
])
def test_native_object_uses_the_root_function_abi(
    tmp_path: Path, runner: str, language: str, guest: str, native: str,
) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl", dub_project_recipe("root-function-abi")
          + 'lflags "lib/native.o"\n')
    write(app / "source" / "prog.d", """
        module prog;
        import core.stdc.stdio: printf;
        extern(C) int nativeCaller();
        unittest { printf("value %d\\n", nativeCaller()); }
        void main() {}
        """ + guest)
    source = app / "lib" / f"native.{language}"
    write(source, native)
    compiler = "cc" if language == "c" else "c++"
    subprocess.run([compiler, "-fPIC", "-c", source.name], cwd=source.parent,
                   check=True, timeout=60)

    result = run_native_link(app, runner)

    assert result.returncode == 0, output(result)
    assert "value 42" in guest_lines(result), output(result)


# A native initializer can call the root through another thread. That thread
# needs the linker addresses before the initializer starts and waits for it.
@pytest.mark.parametrize("runner", ["bytecode", "interpreter", "module build"])
@pytest.mark.parametrize("custom_init", [False, True], ids=["default", "custom"])
def test_root_function_is_available_to_a_native_initializer(
    tmp_path: Path, runner: str, custom_init: bool,
) -> None:
    init_flag = ' "-init=nativeInit"' if custom_init else ""
    app = native_link_project(tmp_path, NativeLink(
        'sourceFiles "lib/early.o"\nlflags "--wrap=foo"' + init_flag,
        """
        import own: Callback, originalAddress;
        extern(C) int foo();
        extern(C) Callback originalFromWrapper();
        int value() {
            assert(originalAddress() is originalFromWrapper());
            assert(&foo !is originalAddress());
            return foo();
        }
        """, "value", "77"))
    write(app / "source" / "own.d", """
        module own;
        extern(C) int nativeAnswer();
        extern(C) int foo() { return nativeAnswer() + 5; }
        alias Callback = extern(C) int function();
        Callback originalAddress() { return &foo; }
        """)
    lib = app / "lib"
    signature = (
        "void nativeInit(int argc, char** argv, char** environment)"
        if custom_init else "__attribute__((constructor)) void nativeInit(void)"
    )
    arguments_check = (
        "assert(argc > 0 && argv && environment);" if custom_init else ""
    )
    write(lib / "early.c", rf"""
        #include <assert.h>
        #include <pthread.h>
        #include <stdio.h>
        int __real_foo(void);
        int nativeAnswer(void) {{ return 37; }}
        static int value;
        static void* worker(void* argument) {{
            value = __real_foo();
            return argument;
        }}
        {signature} {{
            {arguments_check}
            pthread_t thread;
            assert(pthread_create(&thread, NULL, worker, NULL) == 0);
            assert(pthread_join(thread, NULL) == 0);
            printf("constructor %d\n", value);
        }}
        __attribute__((constructor)) static void after(void) {{
            assert(value == 42);
            puts("constructor complete");
        }}
        __attribute__((destructor)) static void finish(void) {{
            assert(__real_foo() == 42);
        }}
        int __wrap_foo(void) {{ return value + 35; }}
        int (*originalFromWrapper(void))(void) {{ return &__real_foo; }}
        """)
    subprocess.run(["cc", "-fPIC", "-c", "early.c"], cwd=lib, check=True,
                   timeout=60)

    result = run_native_link(app, runner)

    assert result.returncode == 0, output(result)
    lines = [line for line in guest_lines(result)
             if line.startswith(("constructor", "value"))]
    assert lines == ["constructor 42", "constructor complete", "value 77"], output(result)


@pytest.mark.parametrize("runner", ["bytecode", "interpreter", "module build"])
def test_native_initializer_can_be_the_only_caller_of_a_root_function(
    tmp_path: Path, runner: str,
) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl", dub_project_recipe("only-native-caller")
          + 'mainSourceFile "source/prog.d"\n'
          + 'sourceFiles "early.o"\ndflags "-betterC"\n')
    write(app / "source" / "prog.d", """
        module prog;
        extern(C) int answer() { return 42; }
        extern(C) int main() { return 0; }
        """)
    write(app / "early.c", r"""
        #include <stdio.h>
        extern int answer(void);
        __attribute__((constructor)) static void early(void) {
            printf("early %d\n", answer());
        }
        """)
    subprocess.run(["cc", "-fPIC", "-c", "early.c"], cwd=app, check=True,
                   timeout=60)

    result = run_native_link(app, runner)

    assert result.returncode == 0, output(result)
    assert "early 42" in guest_lines(result), output(result)


@pytest.mark.parametrize("runner", ["bytecode", "interpreter", "module build"])
def test_dub_dependency_constructor_can_call_the_root(
    tmp_path: Path, runner: str,
) -> None:
    app = tmp_path / "app"
    name = dub_name("constructor-calls-root-dep")
    write(app / "dub.sdl", dub_project_recipe("constructor-calls-root")
          + f'dependency "{name}" path="../dep"\n')
    write(app / "source" / "prog.d", r"""
        module prog;
        import core.stdc.stdio: printf;
        import dep: answer;
        extern(C) int rootAnswer() { return 42; }
        void main() { printf("value %d\n", answer()); }
        """)
    write(tmp_path / "dep" / "dub.sdl", f'name "{name}"\ntargetType "library"\n')
    write(tmp_path / "dep" / "source" / "dep.d", r"""
        module dep;
        import core.stdc.stdio: printf;
        extern(C) int rootAnswer();
        shared static this() { printf("constructor %d\n", rootAnswer()); }
        int answer() { return 17; }
        """)

    result = run_native_link(app, runner)

    assert result.returncode == 0, output(result)
    lines = [line for line in guest_lines(result)
             if line.startswith(("constructor", "value"))]
    assert lines == ["constructor 42", "value 17"], output(result)


@pytest.mark.parametrize("runner", ["bytecode", "interpreter", "module build"])
def test_provider_uses_the_native_origin_from_a_linker_response(
    tmp_path: Path, runner: str,
) -> None:
    app = native_link_project(tmp_path, NativeLink(
        'targetPath "native output"\nsourceFiles "lib/wrap.o"\n'
        'libs "originanswer"\nlflags "-Llib" "@lib/link.rsp"',
        "extern(C) int wrappedAnswer();", "wrappedAnswer"))
    write(app / "source" / "own.d", """
        module own;
        extern(C) int foo() { return 42; }
        """)
    lib = app / "lib"
    write(lib / "wrap.c", """
        int foo(void);
        int origin_answer(void);
        int wrappedAnswer(void) { return foo() + origin_answer(); }
        """)
    subprocess.run(["cc", "-fPIC", "-c", "wrap.c"], cwd=lib, check=True,
                   timeout=60)
    for name, value in [("first", 35), ("second", 40)]:
        write(lib / "origin.c", f"int origin_answer(void) {{ return {value}; }}\n")
        subprocess.run(["cc", "-fPIC", "-shared", "origin.c", "-o",
                        "liboriginanswer.so", "-Wl,-soname,liboriginanswer.so"],
                       cwd=lib, check=True, timeout=60)
        runtime = app / "native output" / "nested path" / name
        runtime.mkdir(parents=True)
        shutil.copy2(lib / "liboriginanswer.so", runtime)
    write(lib / "link.rsp", "@lib/paths.rsp\n")

    def expect(value: int) -> None:
        result = run_native_link(app, runner)
        assert result.returncode == 0, output(result)
        assert f"value {value}" in guest_lines(result), output(result)

    first = "$ORIGIN/nested path/first"
    second = "${ORIGIN}/nested path/second"
    write(lib / "paths.rsp", f"-rpath '{first}:{second}'\n")
    expect(77)
    expect(77)
    write(lib / "paths.rsp", f"-rpath='{second}:{first}'\n")
    expect(82)
    expect(82)


@pytest.mark.parametrize("runner", ["bytecode", "module build"])
def test_native_wrappers_keep_the_guest_function_signature(
    tmp_path: Path, runner: str,
) -> None:
    app = native_link_project(tmp_path, NativeLink(
        'sourceFiles "lib/cwrap.o" "lib/dwrap.o"\nlflags "--wrap=aggregate" "--wrap=reference"',
        """
        import own: Triple;
        extern(C) Triple aggregate(int a, double b, ref int c);
        pragma(mangle, "reference")
        extern(D) ref int selected(ref int a, double b, int c);
        int value() {
            int stored = 4;
            assert(aggregate(1, 2.0, stored) == Triple(36, 2, 8));
            assert(stored == 8);
            selected(stored, 2.0, 3) += 8;
            return stored;
        }
        """, "value", "25"))
    write(app / "source" / "own.d", """
        module own;
        struct Triple { long a, b, c; }
        extern(C) Triple aggregate(int a, double b, ref int c) {
            c += 4;
            return Triple(a, cast(long) b, c);
        }
        pragma(mangle, "reference")
        extern(D) ref int selected(ref int a, double b, int c) {
            a += cast(int) b + c;
            return a;
        }
        """)
    lib = app / "lib"
    write(lib / "cwrap.c", """
        struct Triple { long a, b, c; };
        extern struct Triple __real_aggregate(int, double, int*);
        struct Triple __wrap_aggregate(int a, double b, int* c) {
            struct Triple result = __real_aggregate(a, b, c);
            result.a += 35;
            return result;
        }
        """)
    write(lib / "dwrap.d", """
        module dwrap;
        pragma(mangle, "__real_reference")
        extern(D) ref int original(ref int a, double b, int c);
        pragma(mangle, "__wrap_reference")
        extern(D) ref int wrapper(ref int a, double b, int c) {
            original(a, b, c) += 4;
            return a;
        }
        """)
    subprocess.run(["cc", "-fPIC", "-c", "cwrap.c"], cwd=lib, check=True,
                   timeout=60)
    subprocess.run([IMAGE_COMPILER, "-betterC", "-relocation-model=pic",
                    "-c", "dwrap.d", "-of=dwrap.o"], cwd=lib, check=True,
                   timeout=60)

    result = run_native_link(app, runner)

    assert result.returncode == 0, output(result)
    assert "value 25" in guest_lines(result), output(result)


# The first use of another function of the library needs another image. An edit
# that uses no other symbol does not, and neither does a run with no edit.
@pytest.mark.parametrize("runner", ["bytecode", "fused"])
def test_edit_that_uses_another_symbol_gives_another_image(
    tmp_path: Path, runner: str,
) -> None:
    app = native_link_project(tmp_path, NativeLink(
        'libs "one"\nlflags "-Llib"',
        "extern(C) int foo(); extern(C) int first();"))
    program = app / "source" / "prog.d"

    def images_after(old: str, new: str, value: str) -> set[Path]:
        program.write_text(program.read_text().replace(old, new))
        result = run_native_link(app, runner)
        assert result.returncode == 0, output(result)
        assert f"value {value}" in guest_lines(result), output(result)
        return set(app.glob(".snakebite/*/images/*.so"))

    built = images_after("", "", "1")
    assert len(built) == 1
    assert images_after(", foo)", ", foo + 6)", "7") == built
    assert len(images_after(", foo + 6)", ", first + 8)", "9")) == 2


@pytest.mark.parametrize("runner, recipe, script", [
    pytest.param("module build", 'lflags "lib/libanswer.a"', None, id="path"),
    pytest.param("module build", 'libs "answer"\nlflags "-Llib"', None,
                 id="search-module"),
    pytest.param("bytecode", 'libs "answer"\nlflags "-Llib"', None,
                 id="search-direct"),
    pytest.param("bytecode", 'lflags "lib/inputs.ld"', "INPUT(lib/libanswer.a)\n",
                 id="linker-script"),
])
def test_program_uses_a_rebuilt_library(
    tmp_path: Path, runner: str, recipe: str, script: str | None,
) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl", dub_project_recipe("rebuild-library") + recipe + "\n")
    write(app / "source" / "prog.d", """
        module prog;
        import core.stdc.stdio: printf;
        extern(C) int answer();
        unittest { printf("value %d\\n", answer()); }
        void main() { }
        """)
    if script is not None:
        write(app / "lib" / "inputs.ld", script)

    for value in (41, 52):
        write_answer_library(tmp_path, is_shared=False, value=value)
        result = run_sb(*LINK_RUNNERS[runner][:-1], str(app), cwd=tmp_path)
        assert result.returncode == 0, output(result)
        assert f"value {value}" in guest_lines(result), output(result)


# GNU ld lists the archive, but not its member files, in the link depfile.
@pytest.mark.parametrize("runner", ["bytecode", "module build"])
def test_program_uses_a_rebuilt_thin_archive_member(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, runner: str,
) -> None:
    if shutil.which("ld.bfd") is None:
        pytest.skip("needs the GNU BFD linker")
    if shutil.which("ar") is None:
        pytest.skip("needs ar to create a thin archive")
    use_bfd_linker(tmp_path, monkeypatch)
    app = tmp_path / "app"
    write(app / "dub.sdl", dub_project_recipe("rebuild-thin-archive")
          + 'libs "answer"\nlflags "-Llib"\n')
    write(app / "source" / "prog.d", r"""
        import core.stdc.stdio: printf;
        extern(C) int answer();
        unittest { printf("value %d\n", answer()); }
        """)
    c_file = app / "members with spaces" / "answer.c"
    object_path = c_file.with_suffix(".o").relative_to(app)
    archive = app / "lib" / "libanswer.a"
    archive.parent.mkdir()

    def compile_member(value: int) -> None:
        write(c_file, f"int answer(void) {{ return {value}; }}\n")
        subprocess.run(["cc", "-fPIC", "-c", str(c_file), "-o", object_path],
                       cwd=app, check=True, timeout=60)

    compile_member(41)
    subprocess.run(["ar", "crsT", archive.relative_to(app), object_path],
                   cwd=app, check=True, timeout=60)
    for value in (41, 52):
        if value == 52:
            compile_member(value)
        result = run_native_link(app, runner)
        assert result.returncode == 0, output(result)
        assert f"value {value}" in guest_lines(result), output(result)


# LDC uses `CC` to start the linker through the C compiler. This keeps LDC
# at its installed path, where a module build finds its configuration.
def use_bfd_linker(
    directory: Path,
    monkeypatch: pytest.MonkeyPatch,
    *flags: str,
) -> None:
    driver = directory / "bfd-cc"
    command = shlex.join(["cc", "-fuse-ld=bfd", *flags])
    write(driver, f'#!/bin/sh\nexec {command} "$@"\n')
    driver.chmod(driver.stat().st_mode | stat.S_IXUSR)
    monkeypatch.setenv("CC", str(driver))


@pytest.mark.parametrize("recipe, response", [
    pytest.param('lflags "-znodlopen"', None, id="joined"),
    pytest.param('lflags "@lib/link.rsp"', "-z nodlopen\n", id="response"),
    pytest.param('dflags "-Xcc=-Wl,-z,nodlopen"', None, id="driver"),
])
def test_executable_loader_flag_does_not_prevent_loading_the_image(
    tmp_path: Path, recipe: str, response: str | None,
) -> None:
    app = native_link_project(tmp_path, NativeLink(
        'libs "foo"\nlflags "-Llib"\n' + recipe))
    if response is not None:
        write(app / "lib" / "link.rsp", response)

    result = run_native_link(app, "bytecode")

    assert result.returncode == 0, output(result)
    assert "value 1" in guest_lines(result), output(result)


def test_loader_uses_the_working_directory_of_the_program(tmp_path: Path) -> None:
    app = native_link_project(tmp_path, NativeLink(
        'libs "shared"\nlflags "-Llib" "-rpath=../lib"\nworkingDirectory "data"'))
    (app / "data").mkdir()

    result = run_native_link(app, "bytecode")

    assert result.returncode == 0, output(result)
    assert "value 1" in guest_lines(result), output(result)


def test_never_called_absent_function_that_ffi_cannot_call_runs_on_each_backend(
    tmp_path: Path,
) -> None:
    write(tmp_path / "app" / "main.d", """
        module main;
        extern(Windows) int absentFunction(int, ...);
        int main(string[] args) {
            if (args.length > 5)
                return absentFunction(1, 2);
            return 4;
        }
        """)
    for backend in ("interpreter", "bytecode"):
        result = run_sb(f"--backend={backend}", str(tmp_path / "app"),
                        cwd=tmp_path)
        assert result.returncode == 4, (backend, output(result))


def test_saved_program_with_class_virtual_call_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        class Base { int f() { return 1; } }
        class Derived : Base { override int f() { return 5; } }
        int main() {
            Base b = new Derived;
            return b.f();
        }
        """})


def test_saved_program_with_new_of_struct_and_array_append_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdio: printf;
        struct Point {
            int x = 1;
            int y = 2;
            ~this() { printf("gone %d\\n", x); }
        }
        int main() {
            auto point = new Point;
            auto numbers = new int[](3);
            numbers ~= 4;
            Point[] points;
            points ~= Point(3, 4);
            return point.x + point.y + cast(int) numbers.length
                + cast(int) points.length;
        }
        """})


def test_saved_program_with_catch_of_guest_exception_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        class Failure : Exception {
            this(string message) { super(message); }
        }
        int main() {
            int caught;
            try
                throw new Failure("f");
            catch (Failure e)
                caught = 1;
            catch (Exception e)
                caught = 2;
            try
                throw new Exception("failed");
            catch (Exception e)
                caught += cast(int) e.msg.length;
            return caught;
        }
        """})


def test_saved_program_with_interface_call_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdio: printf;
        interface Shape { int area(); }
        class Square : Shape {
            int side;
            this(int side) { this.side = side; }
            int area() { return side * side; }
            override string toString() { return "square"; }
        }
        int main() {
            Shape shape = new Square(2);
            Object object = cast(Object) shape;
            const name = object.toString;
            const type = typeid(object).name;
            printf("%.*s %.*s\\n", cast(int) name.length, name.ptr,
                cast(int) type.length, type.ptr);
            return shape.area + (cast(Square) object is null ? 100 : 0);
        }
        """})


def test_saved_program_with_class_object_in_static_initialiser_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        class Square {
            int side;
            this(int side) { this.side = side; }
            int area() { return side * side; }
        }
        __gshared Square constant = new Square(3);
        int main() { return constant.area; }
        """})


def test_saved_program_with_static_associative_array_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        immutable int[string] sizes = ["a": 1, "bb": 2];
        __gshared int[int] counts = [7: 70];
        int main() {
            counts[8] = 80;
            int[string] local = ["c": 3];
            return sizes["bb"] + counts[7] + counts[8] + local["c"]
                + cast(int) sizes.length + ("zz" in sizes ? 100 : 0);
        }
        """})


def test_saved_program_with_type_information_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdio: printf;
        struct Point {
            int x = 1;
            int y = 2;
            ~this() { printf("gone %d\\n", x); }
        }
        enum Colour { red, green }
        int main() {
            auto point = new Point;
            Point[] points;
            points ~= Point(3, 4);
            points.length = 0;
            const name = typeid(Point).toString;
            printf("%.*s %.*s %d\\n", cast(int) name.length, name.ptr,
                cast(int) typeid(Colour).toString.length,
                typeid(Colour).toString.ptr,
                cast(int) typeid(const(int)[]).toString.length);
            return point.x + point.y;
        }
        """})


def test_saved_program_with_host_class_object_in_static_initialiser_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        __gshared Exception constant = new Exception("boom");
        int main() {
            auto object = cast(Object) constant;
            return cast(int) constant.msg.length
                + (typeid(object) is typeid(Exception) ? 10 : 0);
        }
        """})


def test_saved_program_with_guest_class_of_host_base_with_interface_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.sync.mutex: Mutex;
        class Guarded : Mutex {}
        int main() {
            auto guarded = new Guarded;
            Object.Monitor monitor = guarded;
            monitor.lock();
            monitor.unlock();
            return 3;
        }
        """})


def test_saved_program_with_guest_class_of_host_base_overriding_some_interface_methods_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.sync.mutex: Mutex;
        import std.stdio: writeln;
        class Guarded : Mutex {
            int locks;
            override void lock() { ++locks; super.lock(); }
        }
        int main() {
            auto g = new Guarded;
            Object.Monitor m = g;
            m.lock(); m.unlock();
            auto dg = &m.lock;
            dg();
            m.unlock();
            writeln(g.locks);
            return g.locks;
        }
        """})


def test_saved_program_with_guest_classes_deriving_a_host_base_with_interface_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.sync.mutex: Mutex;
        import std.stdio: writeln;
        class A : Mutex { override void lock() { writeln("A"); super.lock(); } }
        class B : A { override void unlock() { writeln("B"); super.unlock(); } }
        void use(Object.Monitor m) { m.lock(); m.unlock(); }
        int main() {
            use(new A); use(new B);
            auto b = new B;
            synchronized (b) { writeln("sync"); }
            auto dg = &(cast(Object.Monitor) b).unlock;
            b.lock();
            dg();
            return 0;
        }
        """})


def test_saved_program_with_thread_local_variables_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        int counter = 1;
        int[3] table = [1, 2, 3];
        int* pointer;
        struct Holder { static int count = 5; }
        int next() { static int calls; return ++calls; }
        int main() {
            counter += 2;
            pointer = &table[2];
            next();
            return counter + *pointer + Holder.count + next();
        }
        """})


def test_saved_program_that_writes_static_variables_several_times_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        int threadLocal = 5;
        __gshared int process = 7;
        int writes() {
            process = 11;
            process = process + 1;
            threadLocal = 2;
            process = 13;
            return process + threadLocal;
        }
        int main() { return writes(); }
        """})


def test_saved_program_with_host_thread_local_variables_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import std.getopt: arraySep, optionChar;
        int main() {
            optionChar = '+';
            arraySep = ",";
            return (optionChar == '+') + cast(int) arraySep.length;
        }
        """})


def test_saved_program_with_module_constructors_and_destructors_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {
        "main.d": """
        module main;
        import core.stdc.stdio: printf;
        import other: Other;
        int perThread;
        shared int shared_;
        shared static this() { shared_ = 3; printf("shared start\\n"); }
        static this() { perThread = 5; printf("thread start\\n"); }
        static ~this() { printf("thread end %d\\n", perThread); }
        shared static ~this() { printf("shared end %d\\n", shared_); }
        int main() { return perThread + shared_ + Other.value; }
        """,
        "other.d": """
        module other;
        import core.stdc.stdio: printf;
        struct Other { static int value; }
        shared static this() { printf("other shared start\\n"); }
        static this() { Other.value = 1; printf("other thread start\\n"); }
        static ~this() { printf("other thread end\\n"); }
        shared static ~this() { printf("other shared end\\n"); }
        """,
    })


def test_saved_program_with_unit_tests_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {
        "main.d": """
        module main;
        import core.stdc.stdio: printf;
        unittest { printf("first test\\n"); }
        unittest { printf("second test\\n"); }
        int main() { return 4; }
        """,
        "other.d": """
        module other;
        import core.stdc.stdio: printf;
        unittest { printf("other test\\n"); }
        """,
    })


def test_saved_program_with_destructor_gates_of_a_template_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {
        "main.d": """
        module main;
        import other: Counted;
        int main() {
            Counted!int counted;
            Counted!long other;
            return counted.live + other.live;
        }
        """,
        "other.d": """
        module other;
        import core.stdc.stdio: printf;
        struct Counted(T) {
            static int live = 1;
            static ~this() { printf("gated thread end\\n"); }
            shared static ~this() { printf("gated shared end\\n"); }
        }
        """,
    })


def test_saved_program_with_a_second_thread_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdio: printf;
        import core.thread: Thread;
        int perThread;
        static this() { perThread += 5; printf("thread start %d\\n", perThread); }
        static ~this() { printf("thread end %d\\n", perThread); }
        void work() { perThread += 1; printf("work %d\\n", perThread); }
        int main() {
            auto thread = new Thread(&work);
            thread.start;
            thread.join;
            return perThread;
        }
        """})


def test_saved_program_with_destructor_gate_and_a_second_thread_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdio: printf;
        import core.thread: Thread;
        struct Counted(T) {
            static int live;
            static ~this() { printf("tmpl dtor %d\\n", live); }
        }
        alias C = Counted!int;
        void work() { C.live = 7; printf("work %d\\n", C.live); }
        int main() {
            auto thread = new Thread(&work);
            thread.start;
            thread.join;
            printf("main %d\\n", C.live);
            return C.live;
        }
        """})


def test_saved_program_uses_its_dependency_image_after_the_load_returns(
    tmp_path: Path,
) -> None:
    write(tmp_path / "dependency" / "dub.sdl",
          f'name "{dub_name("saved-image-dep")}"\ntargetType "library"\n')
    write(tmp_path / "dependency" / "source" / "dep.d", """
        module dep;
        int counter = 3;
        int thrice(int x) { return x * 3; }
        """)
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {
        "dub.sdl": dub_project_recipe("saved-image-app")
            + f'dependency "{dub_name("saved-image-dep")}"'
            + ' path="../dependency"\n',
        "source/main.d": """
        module main;
        import core.stdc.stdio: printf;
        import dep: counter, thrice;
        shared static ~this() { counter += 1; printf("end %d\\n", thrice(counter)); }
        int main() { return 0; }
        """,
    })


# A static destructor of a template instance that the dependency and the
# program both use: its gate is the storage that the dependency image holds,
# and the program runs it from the name of that storage.
def test_saved_program_with_a_destructor_gate_of_another_object_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    write(tmp_path / "dependency" / "dub.sdl",
          f'name "{dub_name("saved-gate-dep")}"\ntargetType "library"\n')
    write(tmp_path / "dependency" / "source" / "dep.d", """
        module dep;
        import core.stdc.stdio: printf;
        struct Counted(T) {
            static int count;
            static ~this() { printf("dtor %d\\n", count); }
            static void bump() { ++count; }
        }
        void useDep() { Counted!int.bump(); }
        """)
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {
        "dub.sdl": dub_project_recipe("saved-gate-app")
            + f'dependency "{dub_name("saved-gate-dep")}"'
            + ' path="../dependency"\n',
        "source/main.d": """
        module main;
        import core.stdc.stdio: printf;
        import dep: Counted, useDep;
        int main() {
            useDep();
            Counted!int.bump();
            printf("count %d\\n", Counted!int.count);
            return 0;
        }
        """,
    })


# A template instance that only a speculative check made, such as
# `is(typeof(...))`, has an error in its body that the frontend gagged. The
# native compiler generates no code for it, so the save compiles none.
def test_saved_program_with_a_speculative_template_instance_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdio: printf;
        void check(T)() { T value; value.missing(); }
        enum works(T) = is(typeof(check!T));
        int main() {
            static assert(!works!int);
            printf("done\\n");
            return 0;
        }
        """})


# `caller` compiles its tiny callee to copy it in place of the call. The
# callee passes a function literal in a full expression with a temporary
# that has a destructor, so that compile fails and its cleanup is not
# compiled.
def test_saved_program_with_a_temporary_beside_a_function_literal_in_a_callee_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        struct Data(T) {
            invariant {}
            ~this() {}
            Data!U as(U)() { Data!U result; return result; }
            void enter(void delegate(T)) {}
        }
        void caller(Data!ubyte data) { callee(data); }
        const(char)[] callee(ref Data!ubyte data) {
            const(char)[] result;
            data.as!char.enter((char) {});
            return result;
        }
        int main() {
            Data!ubyte data;
            caller(data);
            return 3;
        }
        """})


# A failed assert reports its message, file and line.
def test_saved_program_with_failed_assert_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        int main(string[] args) {
            assert(args.length == 7);
            return 0;
        }
        """})


# A C-variadic function, called through a pointer of a type with fixed
# parameters, reads the arguments that no named parameter takes.
def test_saved_program_with_c_variadic_function_through_another_type_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdarg: va_arg, va_end, va_list, va_start;
        extern(C) int sum(int count, ...) {
            va_list arguments;
            va_start(arguments, count);
            int total;
            foreach (i; 0 .. count)
                total += va_arg!int(arguments);
            va_end(arguments);
            return total;
        }
        alias Three = extern(C) int function(int, int, int);
        int main() {
            auto three = cast(Three) &sum;
            return three(2, 3, 4);
        }
        """})


# A function with fixed parameters, called through a C-variadic pointer,
# gets the arguments after the named ones.
def test_saved_program_with_fixed_function_through_c_variadic_type_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        extern(C) int add(int a, int b) { return a * 10 + b; }
        alias Variadic = extern(C) int function(int, ...);
        int main() {
            auto variadic = cast(Variadic) &add;
            return variadic(3, 4);
        }
        """})


# C code calls a C-variadic function of the program.
def test_saved_program_with_c_variadic_function_called_by_c_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdarg: va_arg, va_end, va_list, va_start;
        import core.stdc.stdio: printf;
        import core.stdc.stdlib: qsort;
        extern(C) int compare(const(void)* left, ...) {
            va_list arguments;
            va_start(arguments, left);
            auto right = va_arg!(const(void)*)(arguments);
            va_end(arguments);
            return *cast(const(int)*) left - *cast(const(int)*) right;
        }
        alias Comparison =
            extern(C) int function(scope const(void)*, scope const(void)*);
        int main() {
            int[5] numbers = [4, 1, 5, 2, 3];
            qsort(numbers.ptr, numbers.length, int.sizeof,
                  cast(Comparison) &compare);
            foreach (n; numbers)
                printf("%d ", n);
            printf("\\n");
            return 0;
        }
        """})


# Compiled code of a dependency calls a D-variadic function of the program:
# the host hands the callee its `_arguments`.
D_VARIADIC_CALLED_BY_DEPENDENCY = {
    "function_pointer": ("""
        module dep;
        void callIt(void function(...) f) { f(1, "two", 3.0); }
        """, """
        module logic;
        import dep;
        import std.stdio: writeln;
        void show(...) {
            writeln(_arguments.length);
            foreach (type; _arguments) writeln(type);
        }
        unittest { callIt(&show); }
        """),
    "nested_delegate": ("""
        module dep;
        void callIt(void delegate(...) d) { d(1, "two"); }
        """, """
        module logic;
        import dep;
        import std.stdio: writeln;
        unittest {
            int base = 40;
            void show(...) {
                writeln(base + _arguments.length);
                foreach (type; _arguments) writeln(type);
            }
            callIt(&show);
        }
        """),
    "method_delegate": ("""
        module dep;
        void callIt(void delegate(...) d) { d(1, "two"); }
        """, """
        module logic;
        import dep;
        import std.stdio: writeln;
        class C {
            int base = 10;
            void show(...) {
                writeln(base + _arguments.length);
                foreach (type; _arguments) writeln(type);
            }
        }
        unittest { auto c = new C; callIt(&c.show); }
        """),
    "pointer_in_static_data": ("""
        module dep;
        void callIt(void function(...) f) { f(5); }
        """, """
        module logic;
        import dep;
        import std.stdio: writeln;
        void show(...) {
            writeln(_arguments.length);
            foreach (type; _arguments) writeln(type);
        }
        __gshared void function(...) stored = &show;
        struct Holder { void function(...) f = &show; }
        unittest { callIt(stored); Holder holder; callIt(holder.f); }
        """),
    "other_thread": ("""
        module dep;
        import core.thread: Thread;
        void inThread(void function(...) f) {
            auto thread = new Thread({ f(1, 2.0, "three"); });
            thread.start;
            thread.join;
        }
        """, """
        module logic;
        import dep;
        import std.stdio: writeln;
        void show(...) {
            writeln(_arguments.length);
            foreach (type; _arguments) writeln(type);
        }
        unittest { inThread(&show); }
        """),
    "arguments_unread": ("""
        module dep;
        void callIt(void function(...) f) { f(1, "two"); }
        """, """
        module logic;
        import dep;
        import std.stdio: writeln;
        void show(...) { writeln("called"); }
        unittest { callIt(&show); }
        """),
    "only_argptr_read": ("""
        module dep;
        void callIt(void function(...) f) { f(1, 2); }
        """, """
        module logic;
        import dep;
        import core.stdc.stdarg: va_arg;
        import std.stdio: writeln;
        void show(...) {
            const a = va_arg!int(_argptr);
            const b = va_arg!int(_argptr);
            writeln(a + b);
        }
        unittest { callIt(&show); }
        """),
}


@pytest.mark.parametrize("scenario", sorted(D_VARIADIC_CALLED_BY_DEPENDENCY))
def test_saved_program_with_d_variadic_function_called_by_dependency_runs_as_the_compiled_program(
    tmp_path: Path, scenario: str,
) -> None:
    dependency, program = D_VARIADIC_CALLED_BY_DEPENDENCY[scenario]
    write(tmp_path / "dep" / "dub.sdl",
          f'name "{dub_name("dep")}"\ntargetType "library"\n')
    write(tmp_path / "dep" / "source" / "dep.d", dependency)
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {
        "dub.sdl": f'name "{dub_name("app")}"\ntargetType "library"\n'
                   f'dependency "{dub_name("dep")}" path="../dep"\n',
        "source/logic.d": program,
    })


# A call whose result nothing reads, made while the arguments of another
# call evaluate, does not overwrite the arguments already in place.
def test_saved_program_with_discarded_result_among_arguments_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdio: printf;
        struct Big {
            long[64] v;
            Big opUnary(string op: "++")() {
                foreach (ref x; v)
                    x += 7;
                printf("increment\\n");
                return this;
            }
        }
        long outer(long a, long b, long c) {
            printf("outer\\n");
            return a * 100 + b * 10 + c;
        }
        int main() {
            Big big;
            printf("%lld\\n", outer(1, (big++).v[0], 3));
            return 0;
        }
        """})


# A closure holds a variable with its declared alignment.
def test_saved_program_with_aligned_variable_in_closure_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdio: printf;
        struct Wide { align(64) long x; }
        int delegate() make(int n) {
            Wide w;
            w.x = n;
            printf("%d\\n", cast(int) ((cast(size_t) &w) % Wide.alignof));
            return () => cast(int) w.x;
        }
        int delegate() small(int n) {
            char c = cast(char) n;
            return () => c;
        }
        int main() {
            int total;
            foreach (i; 0 .. 8) {
                total += small(i)();
                total += make(i)();
            }
            return total;
        }
        """})


# An exception destroys the temporary of the expression that it leaves.
def test_saved_program_with_temporary_destroyed_by_exception_runs_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    assert_saved_program_runs_as_the_compiled_program(tmp_path, {"main.d": """
        module main;
        import core.stdc.stdio: printf;
        struct S { int n; ~this() { printf("destroy %d\\n", n); } }
        S make(int n) { return S(n); }
        int boom() { throw new Exception("boom"); }
        int main() {
            try {
                return make(1).n + boom();
            } catch (Exception e) {
                printf("caught\\n");
                return 2;
            }
        }
        """})


# A save never writes a file for a program that does not compile: it fails,
# and no file is left.
def test_save_of_program_that_does_not_compile_fails_and_writes_no_file(
    tmp_path: Path,
) -> None:
    write(tmp_path / "app" / "main.d", """
        module main;
        int main() { return undefinedName + 2; }
        """)
    target = tmp_path / "program.sbc"
    saved = run_sb("--backend=bytecode", "--no-optimise-image",
                   f"--save={target}", str(tmp_path / "app"), cwd=tmp_path)
    assert saved.returncode != 0, output(saved)
    assert "undefined identifier `undefinedName`" in saved.stderr, output(saved)
    assert not target.exists()
    assert not Path(f"{target}.partial").exists()


# A file belongs to the build that wrote it: another build refuses it before
# it reads more, and runs nothing.
def test_load_of_file_from_another_build_fails_and_runs_nothing(
    tmp_path: Path,
) -> None:
    write(tmp_path / "app" / "main.d", """
        module main;
        int main() { return 3; }
        """)
    target = tmp_path / "program.sbc"
    saved = run_sb("--backend=bytecode", "--no-optimise-image",
                   f"--save={target}", str(tmp_path / "app"), cwd=tmp_path)
    assert saved.returncode == 0, output(saved)

    contents = bytearray(target.read_bytes())
    magic_and_length = len(b"snakebite-program-v1\n") + 8
    contents[magic_and_length] ^= 1
    target.write_bytes(contents)

    loaded = run_sb(f"--load={target}", cwd=tmp_path)
    assert loaded.returncode == 1, output(loaded)
    assert "another build" in loaded.stderr, output(loaded)


# The offset of the first of the two memory sizes of a program file: after
# the magic text, the build key and the image path of the header.
def memory_size_offset(contents: bytes) -> int:
    offset = len(b"snakebite-program-v1\n")
    for _ in range(2):
        length = int.from_bytes(contents[offset:offset + 8], "little")
        offset += 8 + length
    return offset


# The bytes of a program file whose program ends early: the file is cut in
# half, or it gives a memory size that the rest of the file cannot fill.
def cut_in_half(contents: bytes) -> bytes:
    return contents[:len(contents) // 2]


def too_much_memory(contents: bytes) -> bytes:
    offset = memory_size_offset(contents)
    return (contents[:offset] + (1 << 62).to_bytes(8, "little")
            + contents[offset + 8:])


# A file that ends before its program does is refused, and nothing runs.
@pytest.mark.parametrize("damage", [cut_in_half, too_much_memory])
def test_load_of_file_that_ends_early_fails_and_runs_nothing(
    tmp_path: Path, damage: Callable[[bytes], bytes],
) -> None:
    write(tmp_path / "app" / "main.d", """
        module main;
        import core.stdc.stdio: puts;
        int main() { puts("ran"); return 3; }
        """)
    target = tmp_path / "program.sbc"
    saved = run_sb("--backend=bytecode", "--no-optimise-image",
                   f"--save={target}", str(tmp_path / "app"), cwd=tmp_path)
    assert saved.returncode == 0, output(saved)

    target.write_bytes(damage(target.read_bytes()))

    loaded = run_sb(f"--load={target}", cwd=tmp_path)
    assert loaded.returncode == 1, output(loaded)
    assert "ends before" in loaded.stderr, output(loaded)
    assert "ran" not in loaded.stdout, output(loaded)


def test_load_of_file_with_an_invalid_name_kind_fails_and_runs_nothing(
    tmp_path: Path,
) -> None:
    write(tmp_path / "app" / "main.d", """
        module main;
        extern(C) extern __gshared int optind;
        int main() { return optind + 41; }
        """)
    target = tmp_path / "program.sbc"
    saved = run_sb("--backend=bytecode", "--no-optimise-image",
                   f"--save={target}", str(tmp_path / "app"), cwd=tmp_path)
    assert saved.returncode == 0, output(saved)

    contents = bytearray(target.read_bytes())
    symbol = b"optind"
    last_symbol = len(symbol).to_bytes(8, "little") + symbol
    count_offset = contents.index(last_symbol) + len(last_symbol)
    kind_offset = count_offset + 8
    assert int.from_bytes(contents[count_offset:kind_offset], "little") > 0
    assert contents[kind_offset] == 0
    contents[kind_offset] = 255
    target.write_bytes(contents)

    loaded = run_sb(f"--load={target}", cwd=tmp_path)
    assert loaded.returncode == 1, output(loaded)
    assert "the program file holds names that do not match" in loaded.stderr


# A program from `--load` runs as an executable does: its first argument is
# the path that `--load` names, and it runs where `sb` started.
def test_loaded_program_gets_its_name_and_directory_as_an_executable(
    tmp_path: Path,
) -> None:
    write(tmp_path / "app" / "main.d", """
        module main;
        import core.stdc.stdio: printf;
        import std.file: getcwd;
        void main(string[] args) {
            const cwd = getcwd;
            printf("%.*s in %.*s\\n", cast(int) args[0].length, args[0].ptr,
                cast(int) cwd.length, cwd.ptr);
        }
        """)
    saved = run_sb("--backend=bytecode", "--no-optimise-image",
                   "--save=program.sbc", str(tmp_path / "app"), cwd=tmp_path)
    assert saved.returncode == 0, output(saved)
    elsewhere = tmp_path / "elsewhere"
    elsewhere.mkdir()

    loaded = run_sb("--load=../program.sbc", cwd=elsewhere)
    assert loaded.returncode == 0, output(loaded)
    assert guest_lines(loaded) == [f"../program.sbc in {elsewhere.resolve()}"]


# A program file that cannot seek, such as a pipe, has no size to check the
# counts of the file against: the load refuses it, and nothing runs.
def test_load_of_pipe_fails_and_runs_nothing(tmp_path: Path) -> None:
    write(tmp_path / "app" / "main.d", """
        module main;
        import core.stdc.stdio: puts;
        int main() { puts("ran"); return 3; }
        """)
    target = tmp_path / "program.sbc"
    saved = run_sb("--backend=bytecode", "--no-optimise-image",
                   f"--save={target}", str(tmp_path / "app"), cwd=tmp_path)
    assert saved.returncode == 0, output(saved)

    loaded = subprocess.run(
        [sb_path(), "--load=/dev/stdin"], input=target.read_bytes(),
        capture_output=True, check=False, timeout=120, cwd=tmp_path)
    stderr = loaded.stderr.decode()
    assert loaded.returncode == 1, stderr
    assert "has no size" in stderr, stderr
    assert b"ran" not in loaded.stdout, stderr


# A dub project with no dependency, whose recipe gives an import path, a
# string import path and a version. The program prints on stdout and on
# stderr what the three give. `declarations` are more declarations of the
# root module.
def write_build_project(
    tmp_path: Path, name: str, declarations: str = "",
) -> Path:
    app = tmp_path / "app"
    write(app / "dub.sdl", dub_project_recipe(name)
          + 'importPaths "source" "../lib"\n'
          + 'stringImportPaths "views"\n'
          + 'versions "Flavour"\n')
    write(app / "source" / "calc.d", f"""
        module calc;
        import core.stdc.stdio: fprintf, printf, stderr;
        import outside: answer;
        {declarations}
        version (Flavour) enum flavour = "flavoured";
        else enum flavour = "plain";
        enum text = import("text.txt");
        unittest {{
            printf("%.*s %d %.*s\\n", cast(int) flavour.length, flavour.ptr,
                answer, cast(int) text.length, text.ptr);
            fprintf(stderr, "on stderr\\n");
        }}
        """)
    write(tmp_path / "lib" / "outside.d", """
        module outside;
        enum answer = 42;
        """)
    write(app / "views" / "text.txt", "viewed")
    return app


def touch(path: Path) -> None:
    os.utime(path)


def assert_runs_as_bin_sb(
    built: subprocess.CompletedProcess[str],
    direct: subprocess.CompletedProcess[str],
) -> None:
    assert built.returncode == direct.returncode, output(built)
    assert guest_lines(built) == guest_lines(direct), output(built)
    assert built.stderr == direct.stderr, output(built)


# `--build=project` gives the result of `bin/sb DIR`: on the first run, on a
# run with no change and on a run after a touch of a root file.
def test_build_project_runs_as_bin_sb(tmp_path: Path) -> None:
    app = write_build_project(tmp_path, "build-project-runs")

    for change in (None, None, app / "source" / "calc.d"):
        if change is not None:
            touch(change)
        built = run_sb("--build=project", str(app), cwd=tmp_path)
        direct = run_sb(str(app), cwd=tmp_path)
        assert_runs_as_bin_sb(built, direct)
        assert "flavoured 42 viewed" in guest_lines(built), output(built)


# `--build=project` starts the program as `bin/sb DIR` does: the name of the
# project directory is its first argument, and it runs in the
# `workingDirectory` of the recipe, on the first run and on a run with no
# change.
def test_build_project_starts_the_program_as_bin_sb(tmp_path: Path) -> None:
    app = write_build_project(tmp_path, "build-project-start", """
        unittest {
            import core.runtime: Runtime;
            import std.file: getcwd;
            const name = Runtime.args[0], cwd = getcwd;
            printf("%.*s in %.*s\\n", cast(int) name.length, name.ptr,
                cast(int) cwd.length, cwd.ptr);
        }
        """)
    with (app / "dub.sdl").open("a") as recipe:
        recipe.write('workingDirectory "views"\n')

    for _ in range(2):
        built = run_sb("--build=project", str(app), cwd=tmp_path)
        direct = run_sb(str(app), cwd=tmp_path)
        assert_runs_as_bin_sb(built, direct)
        assert f"app in {(app / 'views').resolve()}" in guest_lines(built), \
            output(built)


# A state directory from before the working directory was written: the
# `build.ninja` is up to date and the file is missing. The run writes it again
# and the program runs in the `workingDirectory` of the recipe.
def test_build_project_writes_missing_working_directory_again(
    tmp_path: Path,
) -> None:
    app = write_build_project(tmp_path, "build-project-old-state", """
        unittest {
            import std.file: getcwd;
            const cwd = getcwd;
            printf("in %.*s\\n", cast(int) cwd.length, cwd.ptr);
        }
        """)
    with (app / "dub.sdl").open("a") as recipe:
        recipe.write('workingDirectory "views"\n')
    first = run_sb("--build=project", str(app), cwd=tmp_path)
    assert first.returncode == 0, output(first)
    states = list(tmp_path.rglob("working-directory"))
    assert len(states) == 1, states
    states[0].unlink()

    again = run_sb("--build=project", str(app), cwd=tmp_path)
    assert again.returncode == 0, output(again)
    assert f"in {(app / 'views').resolve()}" in guest_lines(again), \
        output(again)


# The frontend runs, and prints the message of the `pragma(msg)`, only in a
# compile, and a compile starts only after a change of what it reads: a root
# file, an imported file, a string import file, the list of root files, the
# recipe values, or the `sb` executable. A touch of the recipe that does not
# change its values starts none.
def test_build_project_compiles_only_after_a_change(tmp_path: Path) -> None:
    message = "the frontend ran"
    app = write_build_project(tmp_path, "build-project-changes",
                              f'pragma(msg, "{message}");')
    sb = tmp_path / "sb"
    shutil.copy2(sb_path(), sb)

    def compiles() -> int:
        result = subprocess.run(
            [str(sb), "--build=project", str(app)], capture_output=True,
            check=False, text=True, timeout=120, cwd=tmp_path)
        assert result.returncode == 0, output(result)
        return output(result).count(message)

    assert compiles() == 1
    assert compiles() == 0
    touch(app / "dub.sdl")
    assert compiles() == 0
    for changed in (app / "source" / "calc.d", tmp_path / "lib" / "outside.d",
                    app / "views" / "text.txt"):
        touch(changed)
        assert compiles() == 1, changed
    write(app / "source" / "extra.d", "module extra;\n")
    assert compiles() == 1
    with (app / "dub.sdl").open("a", encoding="utf-8") as recipe:
        recipe.write('versions "Another"\n')
    assert compiles() == 1
    touch(sb)
    assert compiles() == 1
    assert compiles() == 0


# No process reads the dub recipe on a run with no change: the recipe is
# replaced by text that is no recipe, with its old modification time, and the
# run gives the result of the first run. With a new time on the recipe, the
# run reads it.
def test_build_project_without_a_change_reads_no_recipe(
    tmp_path: Path,
) -> None:
    app = write_build_project(tmp_path, "build-project-no-recipe")
    recipe = app / "dub.sdl"
    valid = recipe.read_text()
    first = run_sb("--build=project", str(app), cwd=tmp_path)
    assert first.returncode == 0, output(first)

    old = recipe.stat()
    recipe.write_text("this is no recipe {{{\n")
    os.utime(recipe, ns=(old.st_atime_ns, old.st_mtime_ns))
    again = run_sb("--build=project", str(app), cwd=tmp_path)
    assert_runs_as_bin_sb(again, first)

    recipe.write_text(valid.replace('versions "Flavour"\n', ""))
    read = run_sb("--build=project", str(app), cwd=tmp_path)
    assert "plain 42 viewed" in guest_lines(read), output(read)


# The generated test runner of dub is in a directory of dub's cache that the
# recipe step makes, and that directory is an import path of the build. A run
# after the cache lost the directory makes it again; the run after that must
# read no recipe.
def test_build_project_after_a_new_test_runner_reads_no_recipe(
    tmp_path: Path,
) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl", 'name "build-project-runner"\ntargetType "library"\n')
    write(app / "source" / "calc.d", """
        module calc;
        import core.stdc.stdio: printf;
        unittest { printf("calc ran\\n"); }
        """)
    dub_home = tmp_path / "dub-home"
    env = {**os.environ, "DPATH": str(dub_home)}

    def build() -> subprocess.CompletedProcess[str]:
        return run_sb("--build=project", str(app), cwd=tmp_path, env=env)

    first = build()
    assert first.returncode == 0, output(first)
    assert "calc ran" in guest_lines(first), output(first)
    runners = list(dub_home.rglob("dub_test_root.d"))
    assert runners, output(first)

    for runner in runners:
        shutil.rmtree(runner.parent)
    touch(app / "dub.sdl")
    assert_runs_as_bin_sb(build(), first)

    recipe = app / "dub.sdl"
    old = recipe.stat()
    recipe.write_text("this is no recipe {{{\n")
    os.utime(recipe, ns=(old.st_atime_ns, old.st_mtime_ns))
    assert_runs_as_bin_sb(build(), first)


# Runs at the same time on one project, after a touch of a root file, all give
# the result of `bin/sb DIR`: the build files are one project state, and one
# run changes them at a time.
def test_build_project_runs_at_the_same_time_as_bin_sb(
    tmp_path: Path,
) -> None:
    app = write_build_project(tmp_path, "build-project-concurrent")
    direct = run_sb(str(app), cwd=tmp_path)
    assert direct.returncode == 0, output(direct)

    def together() -> None:
        runs = [
            subprocess.Popen(
                [sb_path(), "--build=project", str(app)],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                cwd=tmp_path)
            for _ in range(4)
        ]
        for run in runs:
            stdout, stderr = run.communicate(timeout=240)
            built = subprocess.CompletedProcess(
                run.args, run.returncode, stdout, stderr)
            assert_runs_as_bin_sb(built, direct)

    together()
    for changed in (app / "source" / "calc.d", app / "dub.sdl",
                    app / "source" / "calc.d"):
        touch(changed)
        together()


# A dub package `name` in `directory` whose function `answer` returns
# `answer`, with a struct, a template, a class, an exception class, a
# thread-local and a shared variable and a template with a static variable.
def write_dependency(directory: Path, name: str, answer: int) -> None:
    write(directory / "dub.sdl",
          f'name "{dub_name(name)}"\ntargetType "library"\n')
    write(directory / "source" / "dep.d", """
        module dep;
        int answer() { return ANSWER; }
        struct Point { int x, y; int sum() const { return x + y; } }
        T twice(T)(T value) { return value * 2; }

        class Animal {
            int legs() const { return 4; }
            string name() const { return "animal"; }
        }
        class DepError : Exception {
            int code;
            this(int code) { super("dep"); this.code = code; }
        }
        void fail(int code) { throw new DepError(code); }

        int perThread = 1;
        shared int everywhere = 100;
        int bumpPerThread() { return perThread += 2; }
        int bumpEverywhere() {
            import core.atomic: atomicOp;
            return atomicOp!"+="(everywhere, 200);
        }

        int counted(T)() { static int count; return ++count; }
        int countedInDep() { return counted!int(); }
        """.replace("ANSWER", str(answer)))


# A dub project whose root package depends on the dub package in `dep` by
# path. The root code calls the function of the dependency, a member function
# of its struct and an instance of its template; uses a class of the
# dependency, extends it and catches its exception class; reads and writes its
# thread-local and shared variables, which the dependency also writes; and
# instantiates the template with a static variable that the dependency also
# instantiates.
def write_build_project_with_dependency(tmp_path: Path, name: str) -> Path:
    write_dependency(tmp_path / "dep", name + "-dep", 42)
    app = tmp_path / "app"
    write(app / "dub.sdl",
          f'name "{dub_name(name)}"\ntargetType "library"\n'
          + f'dependency "{dub_name(name + "-dep")}" path="../dep"\n')
    write(app / "source" / "app.d", """
        module app;
        import core.atomic: atomicLoad, atomicOp;
        import core.stdc.stdio: printf;
        import dep;
        class Dog : Animal {
            override string name() const { return "dog"; }
        }
        unittest {
            printf("%d %d %d\\n", answer, Point(3, 4).sum, twice(21));

            const Animal animal = new Animal, dog = new Dog;
            printf("%.*s %d %.*s %d\\n",
                cast(int) animal.name.length, animal.name.ptr, animal.legs,
                cast(int) dog.name.length, dog.name.ptr, dog.legs);
            try
                fail(7);
            catch (DepError error)
                printf("caught %d\\n", error.code);

            perThread += 10;
            const thread = bumpPerThread;
            atomicOp!"+="(everywhere, 1000);
            const shared_ = bumpEverywhere;
            printf("%d %d %d %d\\n", thread, perThread, shared_,
                atomicLoad(everywhere));

            const first = counted!int(), second = countedInDep;
            printf("%d %d\\n", first, second);
        }
        """)
    return app


# The lines that the program of `write_build_project_with_dependency` prints
# when `answer` returns `answer`.
def dependency_lines(answer: int) -> list[str]:
    return [f"{answer} 7 42", "animal 4 dog 4", "caught 7", "13 13 1300 1300",
            "1 2"]


def assert_prints_dependency_lines(
    result: subprocess.CompletedProcess[str], answer: int,
) -> None:
    for line in dependency_lines(answer):
        assert line in guest_lines(result), output(result)


# `--build=project` gives the result of `bin/sb DIR` for a project with a
# dub dependency: on the first run, on a run with no change, on a run after a
# touch of a root file and on a run after a touch of a source file of the
# dependency.
def test_build_project_with_a_dependency_runs_as_bin_sb(
    tmp_path: Path,
) -> None:
    app = write_build_project_with_dependency(tmp_path, "build-project-dep")

    for change in (None, None, app / "source" / "app.d",
                   tmp_path / "dep" / "source" / "dep.d"):
        if change is not None:
            touch(change)
        built = run_sb("--build=project", str(app), cwd=tmp_path)
        direct = run_sb(str(app), cwd=tmp_path)
        assert_runs_as_bin_sb(built, direct)
        assert_prints_dependency_lines(built, 42)


# The run after a run that builds the dependencies has no change and reads
# no recipe, as in `test_build_project_without_a_change_reads_no_recipe`:
# dub's build of the dependencies changes no input of `build.ninja`.
def test_build_project_after_a_dependency_build_reads_no_recipe(
    tmp_path: Path,
) -> None:
    app = write_build_project_with_dependency(
        tmp_path, "build-project-dep-no-recipe")
    recipe = app / "dub.sdl"
    valid = recipe.read_text()

    def run_without_recipe() -> subprocess.CompletedProcess[str]:
        old = recipe.stat()
        recipe.write_text("this is no recipe {{{\n")
        os.utime(recipe, ns=(old.st_atime_ns, old.st_mtime_ns))
        result = run_sb("--build=project", str(app), cwd=tmp_path)
        recipe.write_text(valid)
        os.utime(recipe, ns=(old.st_atime_ns, old.st_mtime_ns))
        return result

    first = run_sb("--build=project", str(app), cwd=tmp_path)
    assert_prints_dependency_lines(first, 42)
    assert_runs_as_bin_sb(run_without_recipe(), first)

    touch(tmp_path / "dep" / "source" / "dep.d")
    assert_runs_as_bin_sb(
        run_sb("--build=project", str(app), cwd=tmp_path), first)
    assert_runs_as_bin_sb(run_without_recipe(), first)


# A changed function body in the dependency changes the output of the next
# run.
def test_build_project_runs_a_changed_dependency(tmp_path: Path) -> None:
    app = write_build_project_with_dependency(
        tmp_path, "build-project-changed-dep")
    first = run_sb("--build=project", str(app), cwd=tmp_path)
    assert_prints_dependency_lines(first, 42)

    write_dependency(tmp_path / "dep", "build-project-changed-dep-dep", 43)
    built = run_sb("--build=project", str(app), cwd=tmp_path)
    direct = run_sb(str(app), cwd=tmp_path)
    assert_runs_as_bin_sb(built, direct)
    assert_prints_dependency_lines(built, 43)


# An object file `pre.o` in `directory`, made with the host compiler, that
# defines `prebuilt`, which returns `value`.
def write_prebuilt_object(directory: Path, value: int) -> Path:
    write(directory / "pre.d", f"""
        module pre;
        extern (C) int prebuilt() {{ return {value}; }}
        """)
    subprocess.run([IMAGE_COMPILER, "-c", "pre.d", "-of=pre.o"],
                   capture_output=True, check=True, text=True, cwd=directory)
    (directory / "pre.d").unlink()
    return directory / "pre.o"


# A dependency whose recipe names an object file that dub does not build
# (`sourceFiles "pre.o"`) gives the result of `bin/sb DIR`: on the first run,
# on a run with no change and on a run after a touch of a root file.
def test_build_project_with_a_prebuilt_object_of_a_dependency(
    tmp_path: Path,
) -> None:
    dep = tmp_path / "dep"
    write(dep / "dub.sdl",
          f'name "{dub_name("build-project-prebuilt-dep")}"\n'
          + 'targetType "library"\nsourceFiles "pre.o"\n')
    write(dep / "source" / "dep.d", """
        module dep;
        extern (C) int prebuilt();
        int answer() { return prebuilt + 1; }
        """)
    write_prebuilt_object(dep, 41)
    app = tmp_path / "app"
    write(app / "dub.sdl",
          f'name "{dub_name("build-project-prebuilt")}"\ntargetType "library"\n'
          + f'dependency "{dub_name("build-project-prebuilt-dep")}" '
          + 'path="../dep"\n')
    write(app / "source" / "app.d", """
        module app;
        import core.stdc.stdio: printf;
        import dep: answer;
        unittest { printf("prebuilt %d\\n", answer); }
        """)

    assert_prebuilt_runs_as_bin_sb(tmp_path, app)


# A root package with no dependency whose recipe names an object file that
# dub does not build gives the result of `bin/sb DIR`.
def test_build_project_with_a_prebuilt_object_of_the_root_package(
    tmp_path: Path,
) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl",
          f'name "{dub_name("build-project-prebuilt-root")}"\n'
          + 'targetType "library"\nsourceFiles "pre.o"\n')
    write(app / "source" / "app.d", """
        module app;
        import core.stdc.stdio: printf;
        extern (C) int prebuilt();
        unittest { printf("prebuilt %d\\n", prebuilt + 1); }
        """)
    write_prebuilt_object(app, 41)
    assert_prebuilt_runs_as_bin_sb(tmp_path, app)


# The runs of the prebuilt tests: the first run, a run with no change and a
# run after a touch of a root file each give the result of `bin/sb DIR`.
def assert_prebuilt_runs_as_bin_sb(tmp_path: Path, app: Path) -> None:
    for change in (None, None, app / "source" / "app.d"):
        if change is not None:
            touch(change)
        built = run_sb("--build=project", str(app), cwd=tmp_path)
        direct = run_sb(str(app), cwd=tmp_path)
        assert_runs_as_bin_sb(built, direct)
        assert "prebuilt 42" in guest_lines(built), output(built)


# A changed recipe changes the next run also when the recipe has commands
# that dub runs before and after it generates the build.
def test_build_project_reads_a_changed_recipe_with_generate_commands(
    tmp_path: Path,
) -> None:
    app = write_build_project(tmp_path, "build-project-generate-commands")
    recipe = app / "dub.sdl"
    recipe.write_text(recipe.read_text()
                      + 'preGenerateCommands "true"\n'
                      + 'postGenerateCommands "true"\n')
    first = run_sb("--build=project", str(app), cwd=tmp_path)
    assert "flavoured 42 viewed" in guest_lines(first), output(first)

    recipe.write_text(recipe.read_text().replace('versions "Flavour"\n', ""))
    built = run_sb("--build=project", str(app), cwd=tmp_path)
    direct = run_sb(str(app), cwd=tmp_path)
    assert_runs_as_bin_sb(built, direct)
    assert "plain 42 viewed" in guest_lines(built), output(built)


# A `dub.selections.json` that is made after the first run is no input of
# `build.ninja`: reggae names the file only when it exists. The next run gives
# the result of the first run. After a touch of the recipe, which is an
# input, the run uses the copy of the dependency that the file selects, as
# `bin/sb DIR` does.
def test_build_project_reads_a_new_selections_file_with_the_recipe(
    tmp_path: Path,
) -> None:
    app = write_build_project_with_dependency(
        tmp_path, "build-project-selections")
    write_dependency(tmp_path / "other", "build-project-selections-dep", 43)
    first = run_sb("--build=project", str(app), cwd=tmp_path)
    assert "42 7 42" in guest_lines(first), output(first)

    write(app / "dub.selections.json", json.dumps({
        "fileVersion": 1,
        "versions": {
            dub_name("build-project-selections-dep"): {"path": "../other"},
        },
    }))
    assert_runs_as_bin_sb(
        run_sb("--build=project", str(app), cwd=tmp_path), first)

    touch(app / "dub.sdl")
    built = run_sb("--build=project", str(app), cwd=tmp_path)
    direct = run_sb(str(app), cwd=tmp_path)
    assert_runs_as_bin_sb(built, direct)
    assert "43 7 42" in guest_lines(built), output(built)


# A configuration file of the host compiler that is made in the project
# directory after the first run is no input of `build.ninja`, as reggae names
# none: the next run gives the result of the first run. After a touch of the
# recipe, `build.ninja` names the new file and the compile reads it, as in
# `bin/sb DIR`; this one gives no import path. After the file is removed and
# the recipe is touched, the run gives the result of the first run again.
def test_build_project_reads_a_new_compiler_configuration_with_the_recipe(
    tmp_path: Path,
) -> None:
    app = write_build_project(tmp_path, "build-project-configuration")
    recipe = app / "dub.sdl"
    first = run_sb("--build=project", str(app), cwd=tmp_path)
    assert first.returncode == 0, output(first)

    configurations = {
        app / "ldc2.conf": "default: { switches = []; };\n",
        app / "dmd.conf": "[Environment]\nDFLAGS=\n",
    }
    for path, text in configurations.items():
        write(path, text)
    assert_runs_as_bin_sb(
        run_sb("--build=project", str(app), cwd=tmp_path), first)

    touch(recipe)
    built = run_sb("--build=project", str(app), cwd=tmp_path)
    direct = run_sb(str(app), cwd=tmp_path)
    assert direct.returncode == 1, output(direct)
    assert "gives no import path" in direct.stderr, output(direct)
    assert built.returncode == 1, output(built)
    assert direct.stderr in built.stderr, output(built)

    for path in configurations:
        path.unlink()
    touch(recipe)
    assert_runs_as_bin_sb(
        run_sb("--build=project", str(app), cwd=tmp_path), first)


# The configuration of `IMAGE_COMPILER` that it reads outside the project.
def host_image_compiler_configuration(directory: Path) -> Path:
    write(directory / "empty.d", "module empty;\n")
    verbose = subprocess.run(
        [IMAGE_COMPILER, "-v", "-c", "-o-", "empty.d"],
        capture_output=True, check=True, text=True, cwd=directory)
    line = next(line for line in verbose.stdout.splitlines()
                if line.startswith("config "))
    return Path(line.split()[1])


# A configuration of the host compiler in the project directory that exists
# at the first run and is then removed: the next runs give the result of
# `bin/sb DIR`, with no change of the recipe.
def test_build_project_runs_after_a_removed_compiler_configuration(
    tmp_path: Path,
) -> None:
    app = write_build_project_with_dependency(
        tmp_path, "build-project-removed-configuration")
    host = host_image_compiler_configuration(tmp_path)
    configuration = app / f"{IMAGE_COMPILER}.conf"
    if host.is_dir():
        shutil.copytree(host, configuration)
    else:
        shutil.copy(host, configuration)
    first = run_sb("--build=project", str(app), cwd=tmp_path)
    assert_prints_dependency_lines(first, 42)

    if configuration.is_dir():
        shutil.rmtree(configuration)
    else:
        configuration.unlink()
    for _ in range(2):
        built = run_sb("--build=project", str(app), cwd=tmp_path)
        direct = run_sb(str(app), cwd=tmp_path)
        assert_runs_as_bin_sb(built, direct)
        assert_prints_dependency_lines(built, 42)


# `DFLAGS` set and `LFLAGS` not set: the first `--build=project` run succeeds,
# and the flag of `DFLAGS` reaches the compile.
def test_build_project_runs_with_dflags_and_no_lflags(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    app = write_build_project(tmp_path, "build-project-dflags", """
        version (FromDflags) enum source = "from DFLAGS";
        else enum source = "not from DFLAGS";
        unittest {
            printf("%.*s\\n", cast(int) source.length, source.ptr);
        }
        """)
    monkeypatch.delenv("LFLAGS", raising=False)

    built = run_sb("--build=project", str(app), cwd=tmp_path,
                   env={"DFLAGS": "-version=FromDflags"})

    assert built.returncode == 0, output(built)
    assert "from DFLAGS" in guest_lines(built), output(built)


# A compile error ends the run with status 1 and the error text of
# `bin/sb DIR`. The run after the correction gives the result of `bin/sb DIR`.
def test_build_project_compile_error_reports_as_bin_sb(tmp_path: Path) -> None:
    app = write_build_project(tmp_path, "build-project-error",
                              "int broken() { return undefinedName; }")

    built = run_sb("--build=project", str(app), cwd=tmp_path)
    direct = run_sb(str(app), cwd=tmp_path)
    assert direct.returncode == 1, output(direct)
    assert built.returncode == 1, output(built)
    assert "undefinedName" in direct.stderr, output(direct)
    assert direct.stderr in built.stderr, output(built)

    root = app / "source" / "calc.d"
    root.write_text(root.read_text().replace("undefinedName", "3"))
    built = run_sb("--build=project", str(app), cwd=tmp_path)
    direct = run_sb(str(app), cwd=tmp_path)
    assert_runs_as_bin_sb(built, direct)


# `--build=module` compiles each source file alone and runs the files as one
# program: a unit test of one module calls a function of another and reads
# its constant, and the module constructor runs. The result is that of native
# code built the same way. Native code fixes no order of the constructors and
# unit tests of modules that do not import each other: the lines are a set.
# An edit of the constant gives the new number. A compile of a module reads
# the modules that it imports, and the frontend prints the message of a
# `pragma(msg)` of each module that it reads: the number of messages of `b` is
# the number of compiles that read `b`. The test runner module of dub imports
# `a` and `b`. An edit of `b` starts the compiles of `b`, of `a`, which
# imports `b`, and of the runner; an edit of `a` starts those of `a` and of
# the runner, and not that of `b`.
def test_build_module_runs_as_native_code_built_by_module(
    tmp_path: Path,
) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl",
          f'name "{dub_name("build-module-runs")}"\ntargetType "library"\n')
    write(app / "source" / "a.d", """
        module a;
        import b;
        import std.stdio: writeln;
        unittest {
            writeln("a test");
            writeln(twice(21) * factor);
        }
        """)

    message = "the frontend read b"
    for factor in (2, 3):
        write(app / "source" / "b.d", f"""
            module b;
            import std.stdio: writeln;
            enum factor = {factor};
            int twice(int x) {{ return 2 * x; }}
            shared static this() {{ writeln("b ctor"); }}
            unittest {{ writeln("b test"); }}
            pragma(msg, "{message}");
            """)
        native = subprocess.run(
            ["dub", "test", "--compiler=dmd", "--build-mode=singleFile", "-q"],
            capture_output=True, check=False, text=True, timeout=300, cwd=app)
        assert native.returncode == 0, output(native)
        built = run_sb("--build=module", str(app), cwd=tmp_path)
        assert built.returncode == 0, output(built)
        lines = [line for line in guest_lines(built) if line != message]
        assert sorted(lines) == sorted(native.stdout.splitlines()), \
            output(built)
        assert str(42 * factor) in lines, output(built)

    def messages() -> int:
        result = run_sb("--build=module", str(app), cwd=tmp_path)
        assert result.returncode == 0, output(result)
        return output(result).count(message)

    assert messages() == 0
    touch(app / "source" / "b.d")
    assert messages() == 3
    touch(app / "source" / "a.d")
    assert messages() == 2


# With `--build=module`, a call from one module to a function that a
# different module defines gives what native code built one module at a time
# gives: when the declaration that the call uses has other parameters or
# another hidden `this` than the definition, the definition reads its
# parameters from the registers that the caller fills. The call also reaches a
# definition that needs a closure, a D-variadic definition that reads its
# extra arguments, a function that a template mixin declares and a function
# that a string mixin declares: native code defines each of them in the object
# of the module that mixes it in.
def test_build_module_call_to_a_name_runs_as_native_code(
    tmp_path: Path,
) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl",
          f'name "{dub_name("build-module-names")}"\ntargetType "library"\n')
    write(app / "source" / "b.d", """
        module b;
        import core.vararg;
        extern(C) int addc(int a, int b) { return a + b; }
        extern(C) long widec(long a, long b) { return a * 1000 + b; }
        struct S {
            long v;
            pragma(mangle, "ctxf") extern(C) long f(long x) { return x; }
        }
        extern(C) long ctxg(long a, long b) { return b; }
        int delegate() keep(int x) { return () => x; }
        int total(int first, ...) {
            int sum = first;
            foreach (i; 0 .. _arguments.length)
                sum += va_arg!int(_argptr);
            return sum;
        }
        mixin template Twice() { int twice(int x) { return 2 * x; } }
        mixin Twice;
        mixin("int thrice(int x) { return 3 * x; }");
        """)
    write(app / "source" / "a.d", """
        module a;
        import b: keep, thrice, total, twice;
        import std.stdio: writeln;
        extern(C) int addc(long, long);
        extern(C) long widec(int, int);
        extern(C) long ctxf(long, long);
        struct T { pragma(mangle, "ctxg") extern(C) long g(long); }
        unittest {
            writeln(addc(40, 2));
            writeln(widec(3, 4));
            writeln(ctxf(1, 2));
            T t;
            writeln(t.g(7));
            writeln(keep(5)());
            writeln(total(1, 2, 3));
            writeln(twice(4));
            writeln(thrice(4));
        }
        """)
    native = subprocess.run(
        ["dub", "test", "--compiler=dmd", "--build-mode=singleFile", "-q"],
        capture_output=True, check=False, text=True, timeout=300, cwd=app)
    assert native.returncode == 0, output(native)
    expected = ["42", "3004", "2", "7", "5", "6", "8", "12"]
    assert native.stdout.splitlines() == expected, output(native)
    built = run_sb("--build=module", str(app), cwd=tmp_path)
    assert built.returncode == 0, output(built)
    assert guest_lines(built) == native.stdout.splitlines(), output(built)


# With `--build=module`, data that one module defines and another module uses
# are one datum, as in native code built one module at a time: a `__gshared`
# variable that both modules read and write, a thread-local variable of which
# each thread has its own copy, the class information, the vtable and the
# initial image of a class that only the other module uses, the type
# information of a struct, an enum and a union, and a `__gshared` variable that
# a template mixin declares.
def test_build_module_data_of_another_module_run_as_native_code(
    tmp_path: Path,
) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl",
          f'name "{dub_name("build-module-data")}"\ntargetType "library"\n')
    write(app / "source" / "b.d", """
        module b;
        __gshared int total = 10;
        int perThread = 1;
        class Base { int value() { return 0; } }
        class C : Base {
            int x;
            this(int x) { this.x = x; }
            override int value() { return x; }
        }
        struct S { int a = 7; long b = 9; }
        enum E { x = 3, y }
        union U { int i; float f; }
        mixin template Held() { __gshared int held = 11; }
        mixin Held;
        void bump() { total += 1; }
        int totalInB() { return total; }
        int perThreadInB() { return perThread; }
        TypeInfo structInfoInB() { return typeid(S); }
        TypeInfo enumInfoInB() { return typeid(E); }
        TypeInfo unionInfoInB() { return typeid(U); }
        """)
    write(app / "source" / "a.d", """
        module a;
        import b;
        import core.thread: Thread;
        import std.stdio: writeln;
        unittest {
            total += 5;
            bump;
            writeln(total, " ", totalInB);
            perThread = 2;
            int other;
            auto thread = new Thread({
                other = perThread;
                perThread = 3;
                other = other * 10 + perThreadInB;
            });
            thread.start;
            thread.join;
            writeln(perThread, " ", perThreadInB, " ", other);
            Base base = new C(5);
            writeln(base.value);
            auto c = cast(C) base;
            writeln(c !is null, " ", c.x, " ", typeid(base).name);
            writeln(typeid(base) is typeid(C));
            writeln(typeid(S).name, " ", typeid(S) is structInfoInB);
            writeln(S.init.a, " ", S.init.b, " ", typeid(S).initializer.length);
            writeln(typeid(E), " ", typeid(E) is enumInfoInB);
            writeln(typeid(U), " ", typeid(U) is unionInfoInB);
            writeln(held);
        }
        """)
    expected = [
        "16 16",
        "2 2 13",
        "5",
        "true 5 b.C",
        "true",
        "b.S true",
        "7 9 16",
        "b.E true",
        "b.U true",
        "11",
    ]
    native = subprocess.run(
        ["dub", "test", "--compiler=dmd", "--build-mode=singleFile", "-q"],
        capture_output=True, check=False, text=True, timeout=300, cwd=app)
    assert native.returncode == 0, output(native)
    assert native.stdout.splitlines() == expected, output(native)
    built = run_sb("--build=module", str(app), cwd=tmp_path)
    assert built.returncode == 0, output(built)
    assert guest_lines(built) == expected, output(built)


# The text of a template function with a static variable, and of a class
# template with a unit test, that the tests of `--build=module` and of
# `--build=package` put in a guest module.
GUEST_COUNTER_TEMPLATE = """
        int f(T)(T step) {
            static int counter;
            counter += step;
            return counter;
        }
"""
GUEST_BOX_TEMPLATE = """
        class Box(T) {
            T value;
            unittest {
                import std.stdio: writeln;
                writeln("test inside Box");
            }
        }
"""


# With `--build=module`, a template instance that several modules make exists
# one time in the program, as in native code built one module at a time: the
# calls of `f!int` from `a`, `b` and `t`, the module that declares `f`, count
# on one static variable; `&f!int` is one address, also in a static
# initialiser; the type information of `Box!int` and of `Shared!int` is one
# object each; and `Shared!int.value` is one variable. A program's own copy of
# an instance that the Phobos library in the process also holds is the one
# that runs, through a pointer and in a direct call: the copy of the program
# was built with assertions on. The unit test inside `Box` does not run: dmd
# parses the body of a unit test only in a root module, and the compile of `t`
# makes no instance of `Box`. That line states behaviour that the program had
# before one copy of an instance was kept. The expected lines are those of
# `dub test --compiler=dmd --build-mode=singleFile`.
def test_build_module_template_instance_exists_one_time(
    tmp_path: Path,
) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl",
          f'name "{dub_name("build-module-instances")}"\n'
          'targetType "library"\n')
    write(app / "source" / "t.d", f"""
        module t;
        {GUEST_COUNTER_TEMPLATE}
        int countInT() {{ return f(1); }}
        struct Shared(T) {{
            __gshared T value;
        }}
        {GUEST_BOX_TEMPLATE}
        """)
    write(app / "source" / "a.d", """
        module a;
        import t;
        int countInA() { return f(1); }
        int function(int) addressInA() { return &f!int; }
        __gshared int function(int) heldInA = &f!int;
        TypeInfo boxInA() { return typeid(Box!int); }
        TypeInfo sharedInA() { return typeid(Shared!int); }
        void setSharedInA(int value) { Shared!int.value = value; }
        """)
    write(app / "source" / "b.d", """
        module b;
        import a;
        import t;
        import core.exception: AssertError;
        import std.range.primitives: front;
        import std.stdio: writeln;
        unittest {
            writeln(countInA);
            writeln(f(1));
            writeln(countInT);
            writeln(countInA);
            writeln(addressInA is &f!int);
            writeln(heldInA is &f!int);
            writeln(boxInA is typeid(Box!int));
            writeln(sharedInA is typeid(Shared!int));
            setSharedInA(42);
            writeln(Shared!int.value);
            try {
                auto pointer = &front!char;
                pointer("");
                writeln("no assert through a pointer");
            } catch (AssertError) writeln("assert through a pointer");
            try {
                front("");
                writeln("no assert in a direct call");
            } catch (AssertError) writeln("assert in a direct call");
        }
        """)
    expected = [
        "1",
        "2",
        "3",
        "4",
        "true",
        "true",
        "true",
        "true",
        "42",
        "assert through a pointer",
        "assert in a direct call",
    ]
    native = subprocess.run(
        ["dub", "test", "--compiler=dmd", "--build-mode=singleFile", "-q"],
        capture_output=True, check=False, text=True, timeout=300, cwd=app)
    assert native.returncode == 0, output(native)
    assert native.stdout.splitlines() == expected, output(native)
    built = run_sb("--build=module", str(app), cwd=tmp_path)
    assert built.returncode == 0, output(built)
    assert guest_lines(built) == expected, output(built)


# `--build=module` gives the result of `bin/sb DIR` for the project of
# `write_build_project_with_dependency` with a second module: on the first
# run, on a run with no change, on a run after a touch of a root file and on a
# run after a touch of a source file of the dependency. `plusOne` has inline
# assembler, so no backend executes its instance and the dependency image
# holds it: the compiles of `app` and of `other` each need `plusOne!int`.
# Native code fixes no order of the unit tests of modules that do not import
# each other: the lines are a set.
def test_build_module_with_a_dependency_runs_as_bin_sb(
    tmp_path: Path,
) -> None:
    app = write_build_project_with_dependency(tmp_path, "build-module-dep")
    write(tmp_path / "dep" / "source" / "depnative.d", """
        module depnative;
        T plusOne(T)(T value) { asm { nop; } return value + 1; }
        """)
    root = app / "source" / "app.d"
    root.write_text(root.read_text() + """
        unittest {
            import depnative: plusOne;
            printf("app %d\\n", plusOne(1));
        }
        """)
    write(app / "source" / "other.d", """
        module other;
        import core.stdc.stdio: printf;
        import depnative: plusOne;
        unittest { printf("other %d\\n", plusOne(41)); }
        """)

    for change in (None, None, root, tmp_path / "dep" / "source" / "dep.d"):
        if change is not None:
            touch(change)
        built = run_sb("--build=module", str(app), cwd=tmp_path)
        direct = run_sb(str(app), cwd=tmp_path)
        assert built.returncode == direct.returncode, output(built)
        assert sorted(guest_lines(built)) == sorted(guest_lines(direct)), \
            output(built)
        assert built.stderr == direct.stderr, output(built)
        assert_prints_dependency_lines(built, 42)
        assert "app 2" in guest_lines(built), output(built)
        assert "other 42" in guest_lines(built), output(built)


# `--build=package` compiles the source files of each directory (a D package)
# in one compile and runs the files as one program. The modules of `p` and of
# `q` call functions and use data and templates of their own package and of
# the other one. The unit test inside `Box` runs: `p.a` makes `Box!int`, and
# `p.b`, which declares `Box`, is a root module of the same compile. `q.c` and
# `q.d` both make `f!int` in one compile, and its static variable is one
# variable. The expected lines are those of a native build of each package
# (reggae 0.18.0, `reggae -b ninja --dc=dmd`, then `ninja ut`), which agree as
# a set with `dub test --build-mode=allAtOnce`; a native build of each module
# does not run the unit test inside `Box`. Native code fixes no order of the
# constructors and unit tests of modules that do not import each other: the
# lines are a set. The frontend prints the message of a `pragma(msg)` of each
# module that a compile reads. The compile of `p` reads `p.b` and `q.c`, that
# of `q` reads `q.c`, `q.d` and `p.b`, and the test runner module of dub
# imports all modules. An edit of `q.d` starts the compiles of `q` and of the
# runner, and not that of `p`; an edit of `p.a` starts those of `p` and of the
# runner, and not that of `q`.
def test_build_package_runs_as_native_code_built_by_package(
    tmp_path: Path,
) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl",
          f'name "{dub_name("build-package-runs")}"\ntargetType "library"\n')
    write(app / "source" / "p" / "a.d", """
        module p.a;
        import p.b: Box, factor, twiceInP;
        import q.c: plusInQ, sum, total;
        import std.stdio: writeln;
        shared static this() { writeln("p.a ctor"); }
        unittest {
            auto box = new Box!int;
            writeln("p.a ", plusInQ(total), " ", twiceInP(factor), " ",
                sum(2, 3));
        }
        """)
    write(app / "source" / "q" / "c.d", f"""
        module q.c;
        __gshared int total = 10;
        int plusInQ(int x) {{ return x + 1; }}
        T sum(T)(T a, T b) {{ return a + b; }}
        {GUEST_COUNTER_TEMPLATE}
        int countInC() {{ return f(1); }}
        """)
    message_of_p = "the frontend read p.b"
    message_of_q = "the frontend read q.d"
    write(app / "source" / "q" / "d.d", f"""
        module q.d;
        import p.b: twiceInP;
        import q.c: countInC, f, plusInQ, total;
        import std.stdio: writeln;
        shared static this() {{ writeln("q.d ctor"); }}
        int countInD() {{ return f(1); }}
        unittest {{
            writeln("q.d ", countInC, " ", countInD, " ", f(1), " ",
                twiceInP(total), " ", plusInQ(1));
        }}
        pragma(msg, "{message_of_q}");
        """)

    def without_messages(
        result: subprocess.CompletedProcess[str],
    ) -> list[str]:
        return [line for line in guest_lines(result)
                if line not in (message_of_p, message_of_q)]

    for factor in (2, 3):
        write(app / "source" / "p" / "b.d", f"""
            module p.b;
            __gshared int factor = {factor};
            T twiceInP(T)(T x) {{ return 2 * x; }}
            {GUEST_BOX_TEMPLATE}
            pragma(msg, "{message_of_p}");
            """)
        expected = [
            "p.a ctor",
            "q.d ctor",
            f"p.a 11 {2 * factor} 5",
            "test inside Box",
            "q.d 1 2 3 20 2",
        ]
        built = run_sb("--build=package", str(app), cwd=tmp_path)
        direct = run_sb(str(app), cwd=tmp_path)
        assert built.returncode == 0, output(built)
        assert direct.returncode == 0, output(direct)
        assert sorted(without_messages(built)) == sorted(expected), \
            output(built)
        assert sorted(without_messages(direct)) == sorted(expected), \
            output(direct)

    def messages() -> tuple[int, int]:
        result = run_sb("--build=package", str(app), cwd=tmp_path)
        assert result.returncode == 0, output(result)
        return output(result).count(message_of_p), \
            output(result).count(message_of_q)

    assert messages() == (0, 0)
    touch(app / "source" / "q" / "d.d")
    assert messages() == (2, 2)
    touch(app / "source" / "p" / "a.d")
    assert messages() == (2, 1)


# With `--build=module`, two definitions of one symbol that are not template
# instances are an error that names the symbol, and no unit test runs: a
# native link that fails gives no program. The native reference is the link of
# ldc2, the compiler that builds `bin/sb`; ADR-0021 says why dmd is not the
# reference here.
@pytest.mark.parametrize(
    "symbol, definition_in_a, definition_in_b",
    [
        (
            "same",
            "extern(C) int same() { return 1; }",
            "extern(C) int same() { return 2; }",
        ),
        (
            "sameDatum",
            "extern(C) __gshared int sameDatum = 1;",
            "extern(C) __gshared int sameDatum = 2;",
        ),
        ("_Dmain", "void main() {}", ""),
    ],
)
def test_build_module_two_definitions_of_one_symbol_are_an_error(
    tmp_path: Path, symbol: str, definition_in_a: str, definition_in_b: str,
) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl",
          dub_library("build-module-two-definitions")())
    unittest_source = (
        'unittest { import std.stdio: writeln; writeln("a test"); }')
    write(app / "source" / "a.d",
          f"module a;\n{definition_in_a}\n{unittest_source}\n")
    write(app / "source" / "b.d", f"module b;\n{definition_in_b}\n")

    native = subprocess.run(
        ["dub", "test", "--compiler=ldc2", "--build-mode=singleFile", "-q"],
        capture_output=True, check=False, text=True, timeout=300, cwd=app)
    assert native.returncode != 0, output(native)
    assert symbol in native.stdout + native.stderr, output(native)
    built = run_sb("--build=module", str(app), cwd=tmp_path)

    assert built.returncode == 1, output(built)
    assert f"multiple definition of the symbol `{symbol}`" in built.stderr, \
        output(built)
    assert "a test" not in built.stdout, output(built)


# A program saved with the perf map on names its JIT code in the perf map
# after a load as the same program compiled and run from RAM does.
def test_loaded_program_names_jit_code_as_the_compiled_program(
    tmp_path: Path,
) -> None:
    write(tmp_path / "app" / "main.d", """
        module main;
        int step(int s, int i) { return s ^ i; }
        int main() {
            int one = 1; int n = 3000000; int i = 0; int s = 0;
            while (i != n) { s = step(s, i); i += one; }
            return s;
        }
        """)
    app = str(tmp_path / "app")
    target = tmp_path / "program.sbc"
    saved = run_sb("--backend=bytecode", "--no-optimise-image",
                   "--jit-perf-map", f"--save={target}", app, cwd=tmp_path)
    assert saved.returncode == 0, output(saved)

    def mapped_names(*args: str) -> set[str]:
        child = subprocess.Popen(
            [sb_path(), "--jit-perf-map", *args], cwd=tmp_path,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        stdout, _ = child.communicate(timeout=120)
        path = Path(f"/tmp/perf-{child.pid}.map")
        try:
            assert child.returncode == 0, stdout
            return {line.split(maxsplit=2)[2]
                    for line in path.read_text().splitlines()}
        finally:
            path.unlink(missing_ok=True)

    from_ram = mapped_names("--backend=bytecode", "--no-optimise-image", app)
    assert from_ram
    assert mapped_names(f"--load={target}") == from_ram


# A long run of guest instructions in one function, with asserts and
# exceptions between them, finishes within a small native stack. A VM that
# grows the native stack for each guest instruction overflows it.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_long_guest_loops_run_in_a_small_native_stack(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import std.stdio: writeln;

        void main() {
            long sum;
            foreach (i; 0 .. 3_000_000)
                sum += i % 7;
            foreach (i; 0 .. 1_000_000) {
                assert(i >= 0);
                sum += i % 5;
            }
            foreach (i; 0 .. 1_000_000) {
                try {
                    if (i % 1000 == 999)
                        throw new Exception("tick");
                    sum += i % 3;
                } catch (Exception) {
                    sum -= 1;
                }
            }
            writeln(sum);
        }
        """,
    )

    one_mebibyte = 1 << 20
    result = run_sb(
        f"--backend={backend}", "--no-optimise-image", str(tmp_path / "app"),
        cwd=tmp_path, stack_bytes=one_mebibyte,
    )

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == ["11997994"]


# Guest recursion that is not a tail call finishes within a small native
# stack: the depth of the guest calls does not set the native stack use.
# This guards the optimised build only: `bin/sb` is the LDC -O build, where a
# lost tail call between handlers would overflow the 1 MiB stack. `bin/ut` is a
# debug build and does not chain handlers.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_deep_guest_recursion_runs_in_a_small_native_stack(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import std.stdio: writeln;

        long depth(long n) {
            if (n == 0)
                return 0;
            return 1 + depth(n - 1);
        }

        long total;

        void countDown(long n) {
            if (n == 0)
                return;
            total += 1;
            countDown(n - 1);
            total += 0;
        }

        void main() {
            writeln(depth(100_000));
            countDown(100_000);
            writeln(total);
        }
        """,
    )

    one_mebibyte = 1 << 20
    result = run_sb(
        f"--backend={backend}", "--no-optimise-image", str(tmp_path / "app"),
        cwd=tmp_path, stack_bytes=one_mebibyte,
    )

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == ["100000", "100000"]


# A `pragma(crt_constructor)` function runs before every module constructor,
# and a `pragma(crt_destructor)` function runs after every module destructor.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_crt_functions_surround_the_module_phases(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdio: puts;
        pragma(crt_destructor) void crtDestructor() { puts("crt destructor"); }
        shared static ~this() { puts("shared destructor"); }
        static ~this() { puts("thread destructor"); }
        shared static this() { puts("shared constructor"); }
        static this() { puts("thread constructor"); }
        pragma(crt_constructor) void crtConstructor() { puts("crt constructor"); }
        void main() { puts("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == [
        "crt constructor", "shared constructor", "thread constructor",
        "main",
        "thread destructor", "shared destructor", "crt destructor",
    ]


# In a module the `crt_constructor` functions run in declaration order and
# the `crt_destructor` functions in the reverse order.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_crt_functions_of_a_module_run_in_declaration_order(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdio: puts;
        pragma(crt_constructor) void first() { puts("first"); }
        pragma(crt_destructor) void third() { puts("third"); }
        pragma(crt_constructor) void second() { puts("second"); }
        pragma(crt_destructor) void fourth() { puts("fourth"); }
        void main() { puts("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == [
        "first", "second", "main", "fourth", "third",
    ]


# The `crt_constructor` functions of several modules run in the order of the
# modules on the command line, not in import order. The `crt_destructor`
# functions run in the reverse order.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_crt_functions_of_modules_follow_module_order(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "a_main.d",
        """
        module a_main;
        import z_library;
        import core.stdc.stdio: puts;
        pragma(crt_constructor) void crtConstructor() { puts("main crt constructor"); }
        pragma(crt_destructor) void crtDestructor() { puts("main crt destructor"); }
        shared static this() { puts("main shared constructor"); }
        void main() { puts("main"); }
        """,
    )
    write(
        tmp_path / "app" / "z_library.d",
        """
        module z_library;
        import core.stdc.stdio: puts;
        pragma(crt_constructor) void crtConstructor() { puts("library crt constructor"); }
        pragma(crt_destructor) void crtDestructor() { puts("library crt destructor"); }
        shared static this() { puts("library shared constructor"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == [
        "main crt constructor", "library crt constructor",
        "library shared constructor", "main shared constructor",
        "main",
        "library crt destructor", "main crt destructor",
    ]


@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_crt_functions_surround_the_unittests(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdio: puts;
        pragma(crt_constructor) void crtConstructor() { puts("crt constructor"); }
        pragma(crt_destructor) void crtDestructor() { puts("crt destructor"); }
        shared static ~this() { puts("shared destructor"); }
        unittest { puts("unittest"); }
        void main() { puts("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert [
        line for line in guest_lines(result) if line != "main"
    ] == [
        "crt constructor", "unittest", "shared destructor", "crt destructor",
    ]


@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_exit_runs_crt_destructors(tmp_path: Path, backend: str) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdio: puts;
        import core.stdc.stdlib: exit;
        pragma(crt_constructor) void crtConstructor() { puts("crt constructor"); }
        pragma(crt_destructor) void crtDestructor() { puts("crt destructor"); }
        shared static ~this() { puts("shared destructor"); }
        void main() { puts("main"); exit(5); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 5, output(result)
    lines = guest_lines(result)
    assert lines[:2] == ["crt constructor", "main"]
    assert sorted(lines[2:]) == ["crt destructor", "shared destructor"]


@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_crt_destructor_runs_after_main_throws(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdio: puts;
        pragma(crt_destructor) void crtDestructor() { puts("crt destructor"); }
        shared static ~this() { puts("shared destructor"); }
        void main() { puts("main"); throw new Exception("main failed"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 1, output(result)
    assert "main failed" in result.stderr
    assert guest_lines(result) == [
        "main", "shared destructor", "crt destructor",
    ]


# A failed module constructor skips the module destructors, but the
# `crt_destructor` functions still run: they do not belong to druntime.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_crt_destructor_runs_after_a_failed_module_constructor(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdio: puts;
        pragma(crt_constructor) void crtConstructor() { puts("crt constructor"); }
        pragma(crt_destructor) void crtDestructor() { puts("crt destructor"); }
        shared static ~this() { puts("shared destructor"); }
        shared static this() { throw new Exception("constructor failed"); }
        void main() { puts("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 1, output(result)
    assert "constructor failed" in result.stderr
    assert guest_lines(result) == ["crt constructor", "crt destructor"]


# A cycle between module constructors stops druntime before it runs a module
# constructor. The crt functions are not druntime's, so they still run.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_crt_functions_run_when_module_constructors_have_a_cycle(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import other;
        import core.stdc.stdio: puts;
        pragma(crt_constructor) void crtConstructor() { puts("crt constructor"); }
        pragma(crt_destructor) void crtDestructor() { puts("crt destructor"); }
        shared static this() { puts("main shared constructor"); }
        void main() { puts("main"); }
        """,
    )
    write(
        tmp_path / "app" / "other.d",
        """
        module other;
        import main;
        shared static this() {}
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 1, output(result)
    assert guest_lines(result) == ["crt constructor", "crt destructor"]


# `exit` in a `crt_constructor` function ends the program before druntime
# runs a module constructor, so no module destructor runs.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_exit_in_a_crt_constructor_runs_no_module_destructor(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdio: puts;
        import core.stdc.stdlib: exit;
        pragma(crt_constructor) void crtConstructor() { puts("crt constructor"); exit(3); }
        pragma(crt_destructor) void crtDestructor() { puts("crt destructor"); }
        shared static ~this() { puts("shared destructor"); }
        static ~this() { puts("thread destructor"); }
        void main() { puts("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 3, output(result)
    assert guest_lines(result) == ["crt constructor", "crt destructor"]


# Compiled D has no stable result here: the throw comes before druntime
# starts, so there is no GC for the exception. Only the backends have a row.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_crt_destructors_run_when_a_later_crt_constructor_throws(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdio: puts;
        pragma(crt_constructor) void first() { puts("first crt constructor"); }
        pragma(crt_constructor) void second() { throw new Exception("second failed"); }
        pragma(crt_destructor) void crtDestructor() { puts("crt destructor"); }
        shared static ~this() { puts("shared destructor"); }
        void main() { puts("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 1, output(result)
    assert "second failed" in result.stderr
    assert guest_lines(result) == ["first crt constructor", "crt destructor"]


# The functions of a template instance and of a mixin are crt functions of
# the module that instantiates them. The instance comes after the functions
# declared in the module.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_crt_functions_of_a_template_instance_and_a_mixin_run(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdio: puts;
        template Hook(string text) {
            pragma(crt_constructor) void hook() { puts(text.ptr); }
        }
        alias instance = Hook!"instance";
        mixin template Hooks() {
            pragma(crt_constructor) void mixed() { puts("mixin"); }
            pragma(crt_destructor) void mixedDestructor() { puts("mixin destructor"); }
        }
        mixin Hooks;
        pragma(crt_constructor) void declared() { puts("declared"); }
        void main() { puts("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == [
        "mixin", "declared", "instance", "main", "mixin destructor",
    ]


@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_crt_function_with_a_mangle_pragma_runs(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdio: puts;
        pragma(crt_constructor)
        pragma(mangle, "renamed_crt_constructor")
        extern(C) void crtConstructor() { puts("crt constructor"); }
        void main() { puts("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == ["crt constructor", "main"]


# A thread-local variable that a `crt_constructor` function sets keeps its
# value on the main thread.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_crt_constructor_sets_a_thread_local_variable(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdio: printf;
        int value = 5;
        pragma(crt_constructor) void crtConstructor() { value = 7; }
        static this() { printf("thread constructor %d\\n", value); }
        void main() { printf("main %d\\n", value); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)
    assert guest_lines(result) == ["thread constructor 7", "main 7"]


# A string import is not a lexer literal, so dmd gives it no zero code unit
# after the file's text unless the backend adds one. `native` is the compiled
# D that the two backends must agree with.
@pytest.mark.parametrize("backend", ["native", *FILE_BACKENDS])
def test_string_import_is_followed_by_zero(
    tmp_path: Path, backend: str,
) -> None:
    write(tmp_path / "strings" / "payload.txt", "payload")
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        unittest {
            immutable text = import("payload.txt");
            assert(text.length == 7);
            assert(text.ptr[text.length] == 0);
        }
        """,
    )

    if backend == "native":
        command = [
            "dmd", "-unittest", "-main", f"-J{tmp_path / 'strings'}", "-run",
            str(tmp_path / "app" / "main.d"),
        ]
        result = subprocess.run(
            command, capture_output=True, check=False, text=True,
            cwd=tmp_path, timeout=120,
        )
    else:
        result = run_sb(
            f"--backend={backend}", "--no-optimise-image",
            "--string-import-path=strings", str(tmp_path / "app"),
            cwd=tmp_path,
        )

    assert result.returncode == 0, result.stdout + result.stderr


@pytest.mark.parametrize("backend", BACKENDS)
def test_fetch_keeps_package_name(tmp_path: Path, backend: str) -> None:
    result = run_with_dub_home(
        tmp_path, f"--backend={backend}", "absent-package@1.2.3",
    )

    assert result.returncode == 1
    assert (
        "No package absent-package was found matching the dependency 1.2.3"
        in output(result)
    )


# A package already in the local dub cache must resolve without a fetch:
# without a version, a fetch always asks the registry. The registry of the
# test holds a newer version, so a fetch shows as a second version on disk.
def test_package_on_disk_does_not_fetch(tmp_path: Path) -> None:
    name = dub_name("cached")
    package = tmp_path / "home" / "packages" / name / "1.0.0" / name
    write_fetchable_package(package, name)
    publish_package(tmp_path, name, "2.0.0")

    result = run_with_dub_home(tmp_path, name)

    assert result.returncode == 0, output(result)
    assert [path.name for path in (package.parent.parent).iterdir()] == ["1.0.0"]


# A package missing from the local dub cache is fetched once, then used.
def test_package_missing_fetches_then_describes(tmp_path: Path) -> None:
    name = dub_name("missing")
    publish_package(tmp_path, name, "1.0.0")

    result = run_with_dub_home(tmp_path, name)

    assert result.returncode == 0, output(result)
    assert (tmp_path / "home" / "packages" / name / "1.0.0" / name).is_dir()


# A package that cannot be fetched reports what dub said about it.
def test_fetch_failure_reports_dub_output(tmp_path: Path) -> None:
    result = run_with_dub_home(tmp_path, "absent")

    assert result.returncode == 1
    assert (
        "No package absent was found matching the dependency *"
    ) in output(result)


# A dependency of the project that is not on disk is fetched, as `dub test`
# does, and the project then runs.
@pytest.mark.parametrize("backend", BACKENDS)
def test_missing_dependency_is_fetched(tmp_path: Path, backend: str) -> None:
    dependency = dub_name("fetched-dependency")
    publish_package(tmp_path, dependency, "1.0.0", library=True)
    app = tmp_path / "app"
    write(
        app / "dub.sdl",
        dub_project_recipe("missing-dependency")
        + f'dependency "{dependency}" version="~>1.0"\n',
    )
    write(
        app / "source" / "app.d",
        "module app;\nimport dependency_module;\n"
        "unittest { assert(answer == 42); }\nvoid main() {}\n",
    )

    result = run_with_dub_home(tmp_path, f"--backend={backend}", str(app))

    assert result.returncode == 0, output(result)
    assert (tmp_path / "home" / "packages" / dependency / "1.0.0" / dependency).is_dir()


# The root package has no target, so there is nothing to build, but its
# sources still run their unit tests.
@pytest.mark.parametrize("backend", BACKENDS)
def test_target_type_none_runs_unit_tests(tmp_path: Path, backend: str) -> None:
    app = tmp_path / "app"
    write(
        app / "dub.sdl",
        f'name "{dub_name("no-target")}"\ntargetType "none"\n',
    )
    write(
        app / "source" / "app.d",
        "module app;\nunittest { assert(1 + 1 == 2); }\n",
    )

    result = run_sb(f"--backend={backend}", str(app), cwd=tmp_path)

    assert result.returncode == 0, output(result)


def write_fetchable_package(directory: Path, name: str, library: bool = False) -> None:
    if library:
        write(
            directory / "dub.sdl",
            f'name "{name}"\nversion "1.0.0"\ntargetType "library"\n',
        )
        write(
            directory / "source" / "dependency_module.d",
            "module dependency_module;\nint answer() { return 42; }\n",
        )
        return
    write(
        directory / "dub.sdl",
        f'name "{name}"\nversion "1.0.0"\ntargetType "library"\n'
        'configuration "unittest" {\n    targetType "executable"\n}\n',
    )
    write(
        directory / "source" / "main.d",
        "module main;\nint main() { return 0; }\n",
    )


# Puts the package in the registry that `run_with_dub_home` gives to dub.
def publish_package(
    directory: Path, name: str, version: str, library: bool = False,
) -> None:
    root = directory / "source" / name
    package = root / f"{name}-{version}"
    write_fetchable_package(package, name, library)
    write(
        package / "dub.sdl",
        (package / "dub.sdl").read_text().replace('version "1.0.0"', f'version "{version}"'),
    )
    registry = directory / "registry"
    registry.mkdir(exist_ok=True)
    shutil.make_archive(str(registry / f"{name}-{version}"), "zip", root)


# The dub home is in the test directory, so the packages that dub finds are
# the ones that the test made. Its settings skip the standard registry and
# name the registry of the test, a directory: no test reaches the network.
def run_with_dub_home(
    directory: Path, *args: str, env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    outside = directory / "outside"
    outside.mkdir(exist_ok=True)
    registry = directory / "registry"
    registry.mkdir(exist_ok=True)
    write(
        directory / "home" / "settings.json",
        json.dumps({
            "skipRegistry": "standard",
            "registryUrls": [f"file://{registry}"],
        }),
    )
    return run_sb(
        *args, cwd=outside, env={"DUB_HOME": str(directory / "home"), **(env or {})},
    )


C_ROOT_SOURCE = """
#include <string.h>
struct Point { int x; int y; };
struct Point origin = {1, 2};
int numbers[3] = {4, 5, 6};
int total(int x) {
    int pair[2] = {x, 3};
    return pair[0] + pair[1] + (int) strlen("ab");
}
"""


# A C file is a root module of a dub project (`sourceFiles`): the C
# preprocessor runs on it, and its initialisers reach the backend. The
# native row is the same files built by dmd, whose own unittest run is the
# expected result.
@pytest.mark.parametrize("backend", ["native", "interpreter", "bytecode"])
@pytest.mark.parametrize(
    "total, expected_status", [(9, 0), (8, 1)], ids=["agrees", "disagrees"],
)
def test_c_root_module(
    tmp_path: Path, backend: str, total: int, expected_status: int,
) -> None:
    write(
        tmp_path / "app" / "dub.sdl",
        dub_project_recipe("c-root") + 'sourceFiles "source/lib.c"\n',
    )
    write(tmp_path / "app" / "source" / "lib.c", C_ROOT_SOURCE)
    write(
        tmp_path / "app" / "source" / "main.d",
        f"""
        module main;
        import lib;
        unittest {{
            assert(total(4) == {total});
            assert(origin.y == 2);
            assert(numbers[2] == 6);
        }}
        int main() {{ return 0; }}
        """,
    )

    if backend == "native":
        result = run_native(tmp_path / "app")
    else:
        result = run_sb(
            f"--backend={backend}", "--no-optimise-image",
            str(tmp_path / "app"), cwd=tmp_path,
        )

    assert (result.returncode != 0) == (expected_status != 0), output(result)


def run_native(
    directory: Path,
    flags: list[str] | None = None,
    sources: list[str] | None = None,
) -> subprocess.CompletedProcess[str]:
    program = directory / "native-program"
    build = subprocess.run(
        ["dmd", "-unittest", f"-of={program}", *(flags or []),
         *(sources or ["source/main.d", "source/lib.c"])],
        capture_output=True, check=False, text=True, cwd=directory,
    )
    assert build.returncode == 0, output(build)
    return subprocess.run(
        [str(program)], capture_output=True, check=False, text=True,
        cwd=directory,
    )


def run_backend(
    backend: str, directory: Path, cwd: Path, env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    return run_sb(
        f"--backend={backend}", "--no-optimise-image", str(directory),
        cwd=cwd, env=env,
    )


# `-P` flags in `dflags` go to the C preprocessor, as `dmd -P` sends them:
# a macro and an include directory are the usual configuration of a C
# project.
@pytest.mark.parametrize("backend", ["native", "interpreter", "bytecode"])
@pytest.mark.parametrize(
    "expected, expected_status", [(1242, 0), (1243, 1)],
    ids=["agrees", "disagrees"],
)
def test_c_preprocessor_flags_from_dflags(
    tmp_path: Path, backend: str, expected: int, expected_status: int,
) -> None:
    flags = ["-P-DVALUE=42", "-P-Iinc"]
    app = tmp_path / "app"
    write(
        app / "dub.sdl",
        dub_project_recipe("c-flags")
        + 'sourceFiles "source/lib.c"\n'
        + "".join(f'dflags "{flag}"\n' for flag in flags),
    )
    write(app / "source" / "local.h", "#define LOCAL 200\n")
    write(app / "inc" / "outer.h", "#define OUTER 1000\n")
    write(
        app / "source" / "lib.c",
        """
        #include "local.h"
        #include "outer.h"
        #ifndef VALUE
        #define VALUE 1
        #endif
        int value(void) { return VALUE + LOCAL + OUTER; }
        """,
    )
    write(
        app / "source" / "main.d",
        f"""
        module main;
        import lib;
        unittest {{ assert(value() == {expected}); }}
        int main() {{ return 0; }}
        """,
    )

    if backend == "native":
        result = run_native(app, flags)
    else:
        result = run_backend(backend, app, tmp_path)

    assert (result.returncode != 0) == (expected_status != 0), output(result)


# A fault of the guest ends the process with the signal that compiled D dies
# of, after one line on standard error. The faulting statement is not on the
# first line of its function: the line names the statement.
FAULTS = [
    ("null pointer read",
     "module main;\n"
     "int load(int* pointer) {\n"
     "    int unused = 1;\n"
     "    return *pointer;\n"
     "}\n"
     "int main() { int* pointer; return load(pointer); }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.load"),
    ("null struct pointer field read",
     "module main; struct Pair { int first; int second; }\n"
     "int load(Pair* pair) {\n"
     "    int unused = 1;\n"
     "    return pair.second;\n"
     "}\n"
     "int main() { Pair* pair; return load(pair); }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.load"),
    ("null struct pointer field write",
     "module main; struct Pair { int first; int second; }\n"
     "int store(Pair* pair) {\n"
     "    int unused = 1;\n"
     "    pair.second = unused;\n"
     "    return 0;\n"
     "}\n"
     "int main() { Pair* pair; return store(pair); }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.store"),
    ("null struct pointer field test",
     "module main; struct Pair { int first; int second; }\n"
     "int test(Pair* pair) {\n"
     "    int unused = 1;\n"
     "    if (pair.second < unused) return 1;\n"
     "    return 0;\n"
     "}\n"
     "int main() { Pair* pair; return test(pair); }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.test"),
    ("integer division by zero",
     "module main;\n"
     "int divide(int dividend, int divisor) {\n"
     "    int unused = 1;\n"
     "    return dividend / divisor;\n"
     "}\n"
     "int main() { int zero; return divide(1, zero); }\n",
     -signal.SIGFPE, "fatal: integer division by zero or overflow",
     "main.divide"),
    ("call through a null function pointer",
     "module main;\n"
     "int call(int function() callee) {\n"
     "    int unused = 1;\n"
     "    return callee();\n"
     "}\n"
     "int main() { int function() callee; return call(callee); }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.call"),
    ("call through a null delegate",
     "module main;\n"
     "int call(int delegate() callee) {\n"
     "    int unused = 1;\n"
     "    return callee();\n"
     "}\n"
     "int main() { int delegate() callee; return call(callee); }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.call"),
    ("throw of a null reference",
     "module main;\n"
     "void raise(Throwable thrown) {\n"
     "    int unused = 1;\n"
     "    throw thrown;\n"
     "}\n"
     "int main() { Throwable thrown; raise(thrown); return 0; }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.raise"),
    ("getter on a null receiver",
     "module main;\n"
     "struct S {\n"
     "    int field;\n"
     "    int get() { return field; }\n"
     "}\n"
     "int main() { S good; good.get(); S* none; return none.get(); }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.S.get"),
    ("setter on a null receiver",
     "module main;\n"
     "struct S {\n"
     "    int field;\n"
     "    void set(int value) { field = value; }\n"
     "}\n"
     "int main() { S good; good.set(1); S* none; none.set(2); return 0; }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.S.set"),
    ("getter on an invalid receiver",
     "module main;\n"
     "struct S {\n"
     "    int field;\n"
     "    int get() { return field; }\n"
     "}\n"
     "int main() {\n"
     "    S good;\n"
     "    good.get();\n"
     "    S* bad = cast(S*) 0x8000;\n"
     "    return bad.get();\n"
     "}\n",
     -signal.SIGSEGV, "fatal: invalid memory access", "main.S.get"),
    ("setter on an invalid receiver",
     "module main;\n"
     "struct S {\n"
     "    int field;\n"
     "    void set(int value) { field = value; }\n"
     "}\n"
     "int main() {\n"
     "    S good;\n"
     "    good.set(1);\n"
     "    S* bad = cast(S*) 0x8000;\n"
     "    bad.set(2);\n"
     "    return 0;\n"
     "}\n",
     -signal.SIGSEGV, "fatal: invalid memory access", "main.S.set"),
    ("fault in a native function that the guest calls with its words",
     "module main; import core.stdc.string: strlen;\n"
     "size_t load(const(char)* text) {\n"
     "    size_t unused = 1;\n"
     "    return strlen(text) + unused;\n"
     "}\n"
     "int main() { return cast(int) load(null); }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.load"),
    ("fault in the body of a function that is one return",
     "module main;\n"
     "int load(int* pointer, int added) {\n"
     "    // the body is one statement, so a call takes its short path\n"
     "    return *pointer + added;\n"
     "}\n"
     "int main() {\n"
     "    int value = 1;\n"
     "    load(&value, 1);\n"
     "    int* none;\n"
     "    return load(none, 1);\n"
     "}\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.load"),
    ("fault in the first statement of a callee of an evaluated caller",
     "module main;\n"
     "int load(int* pointer) {\n"
     "    // the callee names itself, not its caller that the evaluator ran\n"
     "    return *pointer;\n"
     "}\n"
     "int main() {\n"
     "    int value = 1;\n"
     "    switch (value) { default: break; }\n"
     "    load(&value);\n"
     "    int* none;\n"
     "    return load(none);\n"
     "}\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.load"),
    ("fault in the body of a try statement",
     "module main;\n"
     "int load(int* pointer) {\n"
     "    try {\n"
     "        return *pointer;\n"
     "    } finally { pointer = null; }\n"
     "}\n"
     "int main() { int* pointer; return load(pointer); }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.load"),
    ("fault in a catch handler",
     "module main;\n"
     "int load(int* pointer) {\n"
     "    try throw new Exception(\"caught\"); catch (Exception) {\n"
     "        return *pointer;\n"
     "    }\n"
     "}\n"
     "int main() { int* pointer; return load(pointer); }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.load"),
    ("throw of a null object",
     "module main;\n"
     "void fail(Exception e) {\n"
     "    int unused = 1;\n"
     "    throw e;\n"
     "}\n"
     "int main() { fail(null); return 0; }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.fail"),
    ("fault in a finally body",
     "module main;\n"
     "int load(int* pointer) {\n"
     "    int value; try value = 1; finally {\n"
     "        value += *pointer;\n"
     "    }\n"
     "    return value;\n"
     "}\n"
     "int main() { int* pointer; return load(pointer); }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.load"),
    ("fault after a catch of a throw through calls",
     "module main;\n"
     "int thrower(int x) { if (x) throw new Exception(\"x\"); return x; }\n"
     "int through(int x) { int below = thrower(x); return below + 1; }\n"
     "int load(int* p) { int v = through(0); try v = through(1);"
     " catch (Exception) {} return v + *p; }\n"
     "int main() { int* pointer; return load(pointer); }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.load"),
    ("fault in a finally body after a throw through calls",
     "module main;\n"
     "int thrower(int x) { if (x) throw new Exception(\"x\"); return x; }\n"
     "int through(int x) { int below = thrower(x); return below + 1; }\n"
     "int load(int* p) { int v = through(0); try v = through(1);"
     " finally { v += *p; } return v; }\n"
     "int main() { int* pointer; return load(pointer); }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.load"),
    ("fault after a catch of a throw past an evaluated statement",
     "module main;\n"
     "int thrower(int x) { if (x) throw new Exception(\"x\"); return x; }\n"
     "int through(int x) { int y = x;"
     " switch (y) { case 0: y = 2; break; default: break; }"
     " int below = thrower(x); return below + y; }\n"
     "int load(int* p) { int v = through(0); try v = through(1);"
     " catch (Exception) {} return v + *p; }\n"
     "int main() { int* pointer; return load(pointer); }\n",
     -signal.SIGSEGV, "fatal: null pointer dereference", "main.load"),
]


@pytest.mark.parametrize("backend", FILE_BACKENDS)
@pytest.mark.parametrize(
    "source,status,message,function", [fault[1:] for fault in FAULTS],
    ids=[fault[0] for fault in FAULTS],
)
def test_guest_fault_ends_the_process_with_the_signal(
    tmp_path: Path, backend: str, source: str, status: int, message: str,
    function: str,
) -> None:
    write(tmp_path / "app" / "main.d", source)

    result = run_sb(f"--backend={backend}", str(tmp_path / "app"), cwd=tmp_path)

    assert result.returncode == status, output(result)
    position = f"main.d(4): {message}, in {function}"
    assert result.stderr == (
        position if backend == "interpreter" else message
    ) + "\n", output(result)


# A fault in native code that the guest calls names the line of the call, on
# the path that the tree runs and on the one that the old walker runs (a
# function with a closure).
NATIVE_FAULTS = [
    ("function run by the tree",
     "module main;\n"
     "import core.stdc.string: strlen;\n"
     "int len(const(char)* s) {\n"
     "    int unused = 1;\n"
     "    return cast(int) strlen(s);\n"
     "}\n"
     "int main() { return len(null); }\n",
     5),
    ("function run by the old walker",
     "module main;\n"
     "import core.stdc.string: strlen;\n"
     "int len(const(char)* s) {\n"
     "    int x = 1;\n"
     "    auto d = () => x;\n"
     "    return cast(int) strlen(s) + d();\n"
     "}\n"
     "int main() { return len(null); }\n",
     6),
]


@pytest.mark.parametrize(
    "source,line", [fault[1:] for fault in NATIVE_FAULTS],
    ids=[fault[0] for fault in NATIVE_FAULTS],
)
def test_guest_fault_in_native_code_names_the_line_of_the_call(
    tmp_path: Path, source: str, line: int,
) -> None:
    write(tmp_path / "app" / "main.d", source)

    result = run_sb("--backend=interpreter", str(tmp_path / "app"), cwd=tmp_path)

    assert result.returncode == -signal.SIGSEGV, output(result)
    assert result.stderr == (
        f"main.d({line}): fatal: null pointer dereference, in main.len\n"
    ), output(result)


# `int.min / -1` and `int.min % -1` trap in compiled D, whatever form the
# operation takes. The interpreter does not trap on them yet.
OVERFLOWING_DIVISIONS = [
    ("division",
     "int fault(int lowest, int minusOne) { return lowest / minusOne; }"),
    ("modulo",
     "int fault(int lowest, int minusOne) { return lowest % minusOne; }"),
    ("division assignment to a local",
     "int fault(int lowest, int minusOne) {\n"
     "    int value = lowest;\n"
     "    value /= minusOne;\n"
     "    return value;\n"
     "}"),
    ("modulo assignment to a local",
     "int fault(int lowest, int minusOne) {\n"
     "    int value = lowest;\n"
     "    value %= minusOne;\n"
     "    return value;\n"
     "}"),
    ("division assignment to a field",
     "struct S { int v; }\n"
     "int fault(int lowest, int minusOne) {\n"
     "    S s = S(lowest);\n"
     "    s.v /= minusOne;\n"
     "    return s.v;\n"
     "}"),
    ("modulo assignment to a field",
     "struct S { int v; }\n"
     "int fault(int lowest, int minusOne) {\n"
     "    S s = S(lowest);\n"
     "    s.v %= minusOne;\n"
     "    return s.v;\n"
     "}"),
]


@pytest.mark.parametrize(
    "function", [case[1] for case in OVERFLOWING_DIVISIONS],
    ids=[case[0] for case in OVERFLOWING_DIVISIONS],
)
def test_bytecode_signed_int_overflowing_division_traps(
    tmp_path: Path, function: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        "module main;\n" + function + "\n"
        "int main() { return fault(int.min, -1); }\n",
    )

    result = run_sb("--backend=bytecode", str(tmp_path / "app"), cwd=tmp_path)

    assert result.returncode == -signal.SIGFPE, output(result)
    assert result.stderr == (
        "fatal: integer division by zero or overflow\n"
    ), output(result)


@pytest.mark.parametrize(
    "operand_type,constant", [("int", False), ("long", False), ("int", True)],
)
@pytest.mark.parametrize("operator", ["/", "%"])
@pytest.mark.parametrize("divisor", [0, -1])
def test_bytecode_hot_signed_division_traps(
    tmp_path: Path, operand_type: str, constant: bool, operator: str,
    divisor: int,
) -> None:
    fault_path = f"if (divisor != 3) return value {operator} {divisor};"
    write(
        tmp_path / "app" / "main.d",
        f"""
        module main;
        {operand_type} divide({operand_type} value, {operand_type} divisor) {{
            assert(value != 0);
            {fault_path if constant else ""}
            return value {operator} divisor;
        }}
        int main() {{
            foreach (_; 0 .. 300)
                if (divide(5, 3) != {1 if operator == "/" else 2})
                    return 1;
            return cast(int) divide({operand_type}.min, {divisor});
        }}
        """,
    )
    result = run_sb("--backend=bytecode", str(tmp_path / "app"), cwd=tmp_path)
    assert result.returncode == -signal.SIGFPE, output(result)
    assert result.stderr == (
        "fatal: integer division by zero or overflow\n"
    ), output(result)


@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_virtual_call_on_null_receiver_evaluates_arguments_first(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        "module main;\n"
        "import core.stdc.stdio;\n"
        "class C { int value(int a) { return a; } }\n"
        "int side() { fprintf(stderr, \"side\\n\"); return 1; }\n"
        "int main() { C receiver; return receiver.value(side()); }\n",
    )

    result = run_sb(f"--backend={backend}", str(tmp_path / "app"), cwd=tmp_path)

    assert result.returncode == -signal.SIGSEGV, output(result)
    assert result.stderr.startswith("side\n"), output(result)


def write_unlisted_c_project(app: Path) -> None:
    write(app / "dub.sdl", dub_project_recipe("c-unlisted"))
    write(app / "source" / "lib.c", "int add(int a, int b) { return a + b; }\n")
    write(
        app / "source" / "main.d",
        """
        module main;
        import lib;
        unittest { assert(add(40, 2) == 42); }
        int main() { return 0; }
        """,
    )


# A dub build compiles the sources the recipe lists, and a C module that a D
# module imports but the recipe does not list is not one of them: the link
# fails, and a run must fail the same way, not succeed.
@pytest.mark.parametrize("backend", ["native", "interpreter", "bytecode"])
def test_imported_c_file_not_in_recipe_does_not_link(
    tmp_path: Path, backend: str,
) -> None:
    app = tmp_path / "app"
    write_unlisted_c_project(app)

    if backend == "native":
        result = subprocess.run(
            ["dub", "test", "-q", "--compiler=dmd"],
            capture_output=True, check=False, text=True, cwd=app,
        )
        assert "undefined reference" in output(result)
    else:
        result = run_backend(backend, app, tmp_path)
        assert "cannot resolve the symbol `add`" in output(result)

    assert result.returncode != 0, output(result)


# Without a recipe the build is `dmd -i`, which compiles the imported C
# file with the program.
@pytest.mark.parametrize("backend", ["native", "interpreter", "bytecode"])
def test_imported_c_file_in_bare_directory_links(
    tmp_path: Path, backend: str,
) -> None:
    app = tmp_path / "app"
    write(app / "lib.c", "int add(int a, int b) { return a + b; }\n")
    write(
        app / "main.d",
        """
        module main;
        import lib;
        unittest { assert(add(40, 2) == 42); }
        int main() { return 0; }
        """,
    )

    if backend == "native":
        build = subprocess.run(
            ["dmd", "-i", "-unittest", "-ofnative-program", "main.d"],
            capture_output=True, check=False, text=True, cwd=app,
        )
        assert build.returncode == 0, output(build)
        result = subprocess.run(
            [str(app / "native-program")], capture_output=True, check=False,
            text=True, cwd=app,
        )
    else:
        result = run_backend(backend, app, tmp_path)

    assert result.returncode == 0, output(result)


# A `main` in a C module is the entry of the process: druntime does not
# start, so no unittest runs, and the status is the one `main` returns.
@pytest.mark.parametrize("backend", ["native", "interpreter", "bytecode"])
def test_c_main_is_the_program_entry(tmp_path: Path, backend: str) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl", dub_project_recipe("c-main") + 'sourceFiles "source/lib.c"\n')
    write(
        app / "source" / "lib.c",
        """
        #include <stdio.h>
        int main(int argc, char **argv) {
            printf("c main %d\\n", argc);
            return 3;
        }
        """,
    )
    write(
        app / "source" / "main.d",
        """
        module app;
        import core.stdc.stdio: puts;
        unittest { puts("unittest ran"); }
        """,
    )

    if backend == "native":
        result = run_native(app, sources=["source/main.d", "source/lib.c"])
    else:
        result = run_backend(backend, app, tmp_path)

    assert result.returncode == 3, output(result)
    assert "c main 1" in result.stdout
    assert "unittest ran" not in output(result)


# One message says why the C file did not compile, however many times the
# frontend reaches for it.
@pytest.mark.parametrize("backend", ["interpreter", "bytecode"])
def test_missing_c_preprocessor_is_reported_once(
    tmp_path: Path, backend: str,
) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl", dub_project_recipe("c-no-cpp") + 'sourceFiles "source/lib.c"\n')
    write(app / "source" / "lib.c", "int add(int a, int b) { return a + b; }\n")
    write(app / "source" / "main.d", "module main;\nimport lib;\nunittest { assert(add(1, 2) == 3); }\n")

    result = run_backend(backend, app, tmp_path, {"CPPCMD": "/nonexistent/cpp"})

    assert result.returncode != 0, output(result)
    assert output(result).count("cannot run the C preprocessor") == 1
    assert "No such file or directory" in output(result)


# The GC forbids an allocation while it runs a finalizer, so a guest
# destructor that allocates fails the way compiled D does. Each case runs in
# a process of its own: the error leaves the process that collected unsafe
# for the next test. CTFE cannot run `GC.collect`.
FINALIZER_BACKENDS = ["native", "interpreter", "bytecode"]


@pytest.mark.parametrize("backend", FINALIZER_BACKENDS)
@pytest.mark.parametrize(
    "destructor",
    [
        "auto p = new int; *p = 1;",
        "int[] a; a ~= 1; total += a.length;",
        "int x = dead; total += call(() => x);",
        'throw new Exception("boom");',
    ],
    ids=["new", "append", "closure", "throw-new"],
)
def test_destructor_that_allocates_fails_in_finalizer(
    tmp_path: Path, backend: str, destructor: str,
) -> None:
    source = f"""
        module main;
        __gshared int dead;
        __gshared long total;
        int call(int delegate() d) {{ return d(); }}
        class B {{ ~this() {{ {destructor} ++dead; }} }}
        pragma(inline, false) void make() {{
            foreach (n; 0 .. 2000)
                new B;
        }}
        unittest {{
            import core.memory: GC;
            make;
            GC.collect;
            GC.collect;
        }}
        int main() {{ return 0; }}
    """
    write(tmp_path / "app" / "dub.sdl", dub_project_recipe("finalizer"))
    write(tmp_path / "app" / "source" / "main.d", source)

    if backend == "native":
        result = subprocess.run(
            ["dmd", "-unittest", "-of=native", "source/main.d"],
            capture_output=True, check=False, text=True,
            cwd=tmp_path / "app",
        )
        assert result.returncode == 0, output(result)
        result = subprocess.run(
            [str(tmp_path / "app" / "native")],
            capture_output=True, check=False, text=True,
            cwd=tmp_path / "app",
        )
    else:
        result = run_sb(
            f"--backend={backend}", "--no-optimise-image",
            str(tmp_path / "app"), cwd=tmp_path,
        )

    assert result.returncode != 0, output(result)
    assert "InvalidMemoryOperationError" in output(result)


# A destructor that throws an exception which exists already allocates
# nothing, and druntime reports the exception as a `FinalizeError`.
@pytest.mark.parametrize("backend", FINALIZER_BACKENDS)
def test_destructor_that_throws_existing_exception_gives_finalize_error(
    tmp_path: Path, backend: str,
) -> None:
    source = """
        module main;
        __gshared Exception existing;
        class B { ~this() { throw existing; } }
        pragma(inline, false) void make() {
            foreach (n; 0 .. 2000)
                new B;
        }
        unittest {
            import core.memory: GC;
            existing = new Exception("existing");
            make;
            GC.collect;
            GC.collect;
        }
        int main() { return 0; }
    """
    write(tmp_path / "app" / "dub.sdl", dub_project_recipe("finalizer"))
    write(tmp_path / "app" / "source" / "main.d", source)

    if backend == "native":
        result = subprocess.run(
            ["dmd", "-unittest", "-of=native", "source/main.d"],
            capture_output=True, check=False, text=True,
            cwd=tmp_path / "app",
        )
        assert result.returncode == 0, output(result)
        result = subprocess.run(
            [str(tmp_path / "app" / "native")],
            capture_output=True, check=False, text=True,
            cwd=tmp_path / "app",
        )
    else:
        result = run_sb(
            f"--backend={backend}", "--no-optimise-image",
            str(tmp_path / "app"), cwd=tmp_path,
        )

    assert result.returncode != 0, output(result)
    assert "FinalizeError" in output(result)


# An opaque class has no size. Taking its type information must not crash.
# A native build does not link this program.
@pytest.mark.parametrize("backend", ["interpreter", "bytecode"])
def test_type_information_of_opaque_class(
    tmp_path: Path, backend: str,
) -> None:
    source = """
        module main;
        import core.stdc.stdio: printf;
        import core.stdc.stdlib: qsort;
        __gshared int never;
        extern(C++) class Opaque;
        __gshared Opaque opaque;
        int work(int x) {
            if (x == never + 12345) {
                Opaque[] all;
                all ~= opaque;
                x += cast(int) all.length;
            }
            return x + 1;
        }
        class C { int f(int x) { return work(x); } }
        extern(C) int cmp(const void* a, const void* b) {
            return work(*cast(int*) a) - work(*cast(int*) b);
        }
        unittest {
            auto c = new C;
            int[4] v = [4, 2, 3, 1];
            qsort(v.ptr, 4, 4, &cmp);
            printf("ok %d %d%d%d%d\\n", c.f(1), v[0], v[1], v[2], v[3]);
        }
        int main() { return 0; }
    """
    write(tmp_path / "app" / "dub.sdl", dub_project_recipe("opaque-class"))
    write(tmp_path / "app" / "source" / "main.d", source)

    result = run_sb(
        f"--backend={backend}", "--no-optimise-image",
        str(tmp_path / "app"), cwd=tmp_path,
    )

    assert result.returncode == 0, output(result)
    assert "ok 2 1234" in output(result)


# What the GC finalizer needs from a destructor that compiled D allows: no
# allocation and no lock. Each shape is one construct in the destructor of a
# class. All the shapes of one backend run in one small process, where a
# collection is cheap, and the process of a defect that hangs ends at the
# timeout of `run_sb`. A shape is `(declarations, destructor body, statement
# that makes garbage, statement that collects)`; the last two have a default,
# and a body of `None` means that the declarations define the class `B`.
# 2000 dead objects are the deterministic form that a conservative GC allows:
# a stale stack word keeps at most a few alive.
class FinalizerShape(NamedTuple):
    declarations: str
    body: str | None = ""
    make: str = "new B;"
    collect: str = "GC.collect; GC.collect;"


FINALIZER_SHAPES: dict[str, tuple[str | None, ...]] = {
    "aaindex": (
        "__gshared int[int] aa; shared static this() { aa = [1: 1, 2: "
        "2]; }",
        "total += aa[2];",
    ),
    "aalookup": (
        '__gshared int[string] aa; shared static this() { aa = ["one": '
        '1, "two": 2]; }',
        'if (auto p = "two" in aa) total += *p; total += aa.length;',
    ),
    "aliasthis": (
        "struct W { int v; alias v this; }",
        "W w = W(3); int i = w; total += i;",
    ),
    "alloca_": (
        "import core.stdc.stdlib: alloca;",
        "auto p = cast(int*) alloca(16); *p = 3; total += *p;",
    ),
    "arrayops": (
        "",
        "int[4] a = [1,2,3,4]; int[4] b = [4,3,2,1]; int[4] c; c[] = "
        "a[] + b[]; total += c[0];",
    ),
    "arreq": (
        "__gshared int[] a1 = [1,2,3]; __gshared int[] a2 = [1,2,3];",
        "if (a1 == a2) total += 1; if (a1 < [9]) total += 0;",
    ),
    "arreq2": (
        "__gshared int[] a1 = [1,2,3]; __gshared int[] a2 = [1,2,3];",
        "if (a1 == a2) total += 1;",
    ),
    "asg_dbl": (
        "",
        "double d; d = 2.5; total += cast(long) d;",
    ),
    "asg_field": (
        "",
        "id = dead; total += 1;",
    ),
    "asg_gshared": (
        "__gshared int g;",
        "g = dead; total += 1;",
    ),
    "asg_index": (
        "__gshared int[4] g;",
        "g[1] = 2; total += g[1];",
    ),
    "asg_local": (
        "",
        "int a; a = dead; total += a + 1;",
    ),
    "asg_ptr": (
        "__gshared int g;",
        "int* p = &g; *p = 3; total += 1;",
    ),
    "asg_ref": (
        "",
        "Object o; o = this; total += o !is null;",
    ),
    "asg_str": (
        '__gshared string gs = "ab";',
        "string s; s = gs; total += s.length;",
    ),
    "asg_struct": (
        "struct P { int x, y; }",
        "P a = P(1, 2); P b; b = a; total += b.y;",
    ),
    "assertok": (
        "",
        'assert(dead >= 0, "neg"); total += 1;',
    ),
    "atomic": (
        "import core.atomic; shared int ctr;",
        'atomicOp!"+="(ctr, 1); total += atomicLoad(ctr);',
    ),
    "bitfield_class": (
        "class H { uint a : 3; uint b : 5; } __gshared H h; "
        "shared static this() { h = new H; }",
        "h.b = 9; total += h.b;",
    ),
    "bitfield_struct": (
        "struct F { uint a : 3; uint b : 5; } __gshared F gf;",
        "F f; f.a = 3; f.b = 9; total += f.a + f.b; gf.a = 1; ++gf.b;",
    ),
    "boundsok": (
        "__gshared int[] data = [1,2,3];",
        "total += data[dead % 3];",
    ),
    "breakfinally": (
        "",
        "foreach (i; 0 .. 3) { scope(exit) total += 1; if (i == 1) "
        "break; }",
    ),
    "callchain_loop": (
        "int inner(int n) { return n + 1; }\nint outer(int n) { return "
        "inner(n) + inner(n + 1); }",
        "int sum; foreach (i; 0 .. 10) sum += outer(i); total += sum;",
    ),
    "classinfo": (
        "",
        "total += this.classinfo.name.length;",
    ),
    "compare_strings": (
        '__gshared string name = "abc";',
        'if (name == "abc") ++total;',
    ),
    "contract": (
        "int f(int x) in (x >= 0) out (r; r > 0) { return x + 1; }",
        "total += f(dead);",
    ),
    "compound_fields": (
        "struct Owner { byte pad = 9; double d = 1.5; long l = 20; "
        "double run() { d += 0.5; l <<= 1; return d + l; } }",
        "Owner owner; auto result = owner.run; assert(result == 42.0); "
        "total += cast(long) result;",
    ),
    "inherited_class_contracts": (
        "class Base { int limit = 7; int f(int x) "
        "in { ++total; assert(x < limit); } "
        "out (r) { ++total; assert(r == x * limit); } "
        "do { return x * limit; } } "
        "class Derived: Base { override int f(int x) in (x > 0) "
        "do { return x * limit; } } __gshared Base target; "
        "shared static this() { target = new Derived; }",
        "auto before = total; auto result = target.f(3); "
        "assert(result == 21); assert(total == before + 2); "
        "total += result;",
    ),
    "inherited_interface_contracts": (
        "interface First { int a(); } interface Second { int f(int x) "
        "in { record(); assert(x == g()); } "
        "out (r) { record(); assert(r == g() * 2); } "
        "int g(); void record(); } class Impl: First, Second { "
        "int value = 7; int a() { return 1; } "
        "int g() { return value; } void record() { ++total; } "
        "int f(int x) in (x > 0) do { return x * 2; } } "
        "__gshared Second target; "
        "shared static this() { target = new Impl; }",
        "auto before = total; auto result = target.f(7); "
        "assert(result == 14); assert(total == before + 2); "
        "total += result;",
    ),
    "copyctor": (
        "struct P { int x; this(int v) { x = v; } this(ref return "
        "scope P o) { x = o.x + 1; } }",
        "P a = P(1); P b = a; total += b.x;",
    ),
    "cstring": (
        "import core.stdc.string: strlen, memcmp;",
        'total += strlen("hello") + (memcmp("ab".ptr, "ab".ptr, 2) == '
        "0);",
    ),
    "ctfeguard": (
        "int f(int x) { if (__ctfe) return x; return x + 1; }",
        "total += f(1);",
    ),
    "cvar": (
        "import core.stdc.stdarg; int sumv(int n, ...) { va_list ap; "
        "va_start(ap, n); int s; foreach (i; 0 .. n) s += "
        "va_arg!int(ap); va_end(ap); return s; }",
        "total += sumv(3, 1, 2, 3);",
    ),
    "delegfield": (
        "struct Cb { int delegate(int) d; } __gshared Cb cb; class Tgt "
        "{ int k = 2; int m(int x) { return x * k; } } shared static "
        "this() { cb.d = &(new Tgt).m; }",
        "total += cb.d(3);",
    ),
    "dgcall": (
        "class T { int m(int x) { return x + 1; } } __gshared int "
        "delegate(int) dg; shared static this() { dg = &(new T).m; }",
        "total += dg(1);",
    ),
    "dowhile": (
        "",
        "int i; do { ++i; } while (i < 4); while (i > 0) { --i; total "
        "+= 1; }",
    ),
    "dstring": (
        "",
        'wstring w = "ab"w; dstring d = "abc"d; total += w.length + '
        'd.length; foreach (dchar c; "hé") total += 1;',
    ),
    "dyncast": (
        "class X {} class Y : X { int v = 4; } __gshared X gx; shared "
        "static this() { gx = new Y; }",
        "if (auto y = cast(Y) gx) total += y.v;",
    ),
    "enumval": (
        "enum Color : ubyte { r = 1, g, b } enum table = [1, 2, 3];",
        "Color c = Color.g; total += c;",
    ),
    "finalswitch": (
        "enum E { a, b, c } int pick(E e) { final switch (e) with (E) "
        "{ case a: return 1; case b: return 2; case c: return 3; } }",
        "total += pick(cast(E)(dead % 3));",
    ),
    "floatm": (
        "import core.stdc.math: sqrt;",
        "double d = sqrt(16.0) * 1.5; total += cast(long) d;",
    ),
    "fnptr2": (
        "int f1(int x) { return x + 1; } __gshared int function(int) "
        "fp = &f1;",
        "total += fp(1); auto q = &f1; total += q(2);",
    ),
    "fnptrcall": (
        "int f1(int x) { return x + 1; } __gshared int function(int) "
        "fp; shared static this() { fp = &f1; }",
        "total += fp(1);",
    ),
    "forloop": (
        "",
        "for (int i = 0; i < 3; i++) total += i + 1;",
    ),
    "gcquery": (
        "import core.memory: GC;",
        "total += 1; auto p = cast(void*) this; total += (p !is null);",
    ),
    "gotocase": (
        "",
        "switch (dead & 1) { case 0: total += 1; goto case 1; case 1: "
        "total += 1; break; default: }",
    ),
    "gotofinally": (
        "",
        "foreach (i; 0 .. 2) { try { if (i == 1) goto done; } finally "
        "{ total += 1; } } done:",
    ),
    "gotolbl": (
        "",
        "int i; again: ++i; if (i < 3) goto again; outer: foreach (a; "
        "0 .. 3) foreach (b; 0 .. 3) { if (b == 1) continue outer; if "
        "(a == 2) break outer; total += 1; } total += i;",
    ),
    "guest_callback_to_native": (
        "import core.stdc.stdlib: qsort;\nextern(C) int compare(const "
        "void* a, const void* b) { return *cast(int*) a - *cast(int*) "
        "b; }",
        "int[3] values = [3, 1, 2]; qsort(values.ptr, 3, int.sizeof, "
        "&compare); total += values[0];",
    ),
    "idcompare": (
        "",
        "Object o = this; if (o is this) total += 1; if (o !is null) "
        "total += 1;",
    ),
    "iface": (
        "interface I { int f(); } final class K : I { int f() { return "
        "3; } } __gshared I gi; shared static this() { gi = new K; }",
        "total += gi.f;",
    ),
    "immtable": (
        "static immutable int[5] table = [10, 20, 30, 40, 50]; static "
        'immutable string[3] names = ["a", "bb", "ccc"];',
        "total += table[dead % 5] + names[dead % 3].length;",
    ),
    "incfield": (
        "",
        "++id; id += 2; total += id;",
    ),
    "init_only": (
        "",
        "int a = dead; Object o = this; total += a + 1;",
    ),
    "interface_call": (
        "interface I { int value(); }\nclass Impl : I { int value() { "
        "return 2; } }\n__gshared Impl impl;\nshared static this() { "
        "impl = new Impl; }",
        "I i = impl; total += i.value;",
    ),
    "invariant_": (
        "class Inv { int v = 1; invariant { assert(v == 1); } int "
        "get() { return v; } } __gshared Inv gi; shared static this() "
        "{ gi = new Inv; }",
        "total += gi.get;",
    ),
    "lazyp": (
        "int pick(bool b, lazy int v) { return b ? v : 0; }",
        "total += pick(true, dead + 1);",
    ),
    "memberdtor": (
        "struct M { int v = 3; ~this() { total += v; } } class H { M "
        "m; ~this() { total += 1; } } __gshared int made; void mk() { "
        "foreach (i; 0 .. 10) new H; }",
        "total += 1;",
    ),
    "memfnptr": (
        "struct S { int v; int get() { return v; } }",
        "S s = S(7); auto d = &s.get; total += d();",
    ),
    "memset_": (
        "import core.stdc.string: memset;",
        "ubyte[16] b = void; memset(b.ptr, 1, 16); total += b[3];",
    ),
    "nested_function": (
        "",
        "int n = 2; int inner() { return n + 1; } total += inner();",
    ),
    "nestedclass": (
        "class Outer { int v = 2; class Inner { int get() { return v; "
        "} } Inner mk() { return new Inner; } } __gshared Outer.Inner "
        "gin; shared static this() { gin = (new Outer).mk; }",
        "total += gin.get;",
    ),
    "nesteddg": (
        "int apply(scope int delegate(int) d) { return d(2); }",
        "int base = 5; int add(int x) { return x + base; } total += "
        "apply(&add);",
    ),
    "neststruct": (
        "struct In { int v; ~this() { total += v; } } struct Out { In "
        "a; In b; ~this() { total += 1; } }",
        "{ auto o = Out(In(1), In(2)); }",
    ),
    "opapply": (
        "struct C { int opApply(scope int delegate(int) d) { foreach "
        "(i; 0 .. 3) if (auto r = d(i + 1)) return r; return 0; } }",
        "C c; foreach (x; c) total += x;",
    ),
    "opassign": (
        "struct P { int x; void opAssign(P o) { x = o.x + 1; } }",
        "P a = P(1); P b; b = a; total += b.x;",
    ),
    "placement": (
        "struct P { int x; this(int v) { x = v; } }",
        "P s = void; new (s) P(3); total += s.x;",
    ),
    "postblit": (
        "struct P { int x; this(this) { total += 1; } ~this() { total "
        "+= 1; } } P same(P p) { return p; }",
        "P a = P(1); P b = a; P c = same(b); total += c.x;",
    ),
    "ptrarith": (
        "__gshared int[4] g = [1,2,3,4];",
        "auto p = g.ptr; p += 2; total += *p + p[-1];",
    ),
    "ptrfield": (
        "struct N { int v; } __gshared N gn;",
        "auto p = &gn; p.v = 4; total += p.v;",
    ),
    "ptrmember": (
        "struct N { int v; N* next; } __gshared N* head; shared static "
        "this() { head = new N(1, new N(2, null)); }",
        "for (auto n = head; n; n = n.next) total += n.v;",
    ),
    "rangefe": (
        "struct R { int i, n; bool empty() const { return i >= n; } "
        "int front() const { return i; } void popFront() { ++i; } }",
        "foreach (x; R(1, 5)) total += x;",
    ),
    "refout": (
        "ref int pick(return ref int a) { return a; } void setit(out "
        "int o) { o = 4; }",
        "int a = 1; pick(a) += 2; int o; setit(o); total += a + o;",
    ),
    "retfinally": (
        "int g(int i) { try { if (i) return 1; } finally { total += 1; "
        "} return 0; }",
        "total += g(1);",
    ),
    "retstruct": (
        "struct P { int x, y; } P mk(int a) { P p; p.x = a; p.y = a; "
        "return p; }",
        "total += mk(2).y;",
    ),
    "sarr": (
        "",
        "int[8] a = [1,2,3,4,5,6,7,8]; int[8] b = a; b[] += 2; foreach "
        "(x; b) total += x;",
    ),
    "scopeclass": (
        "class Q { int v = 2; ~this() { total += 1; } }",
        "scope q = new Q; total += q.v;",
    ),
    "scopeguards": (
        "",
        "scope(exit) total += 1; scope(success) total += 1; { "
        "scope(failure) total += 100; total += 1; }",
    ),
    "slices": (
        "__gshared int[] data = [1,2,3,4,5,6];",
        "auto s = data[1 .. 4]; foreach (x; s) total += x; total += "
        "s.length;",
    ),
    "snprintf": (
        "import core.stdc.stdio: snprintf;",
        'char[32] buf; total += snprintf(buf.ptr, buf.length, "%d-%s", '
        'dead, "x".ptr);',
    ),
    "staticctor": (
        "__gshared int gs; int tl; static this() { tl = 5; }",
        "total += 1;",
    ),
    "staticlocal": (
        "int next() { static int n; return ++n; } int nextg() { "
        "__gshared int n; return ++n; }",
        "total += next + nextg;",
    ),
    "stdalgo": (
        "import std.algorithm.comparison: max, min;",
        "total += max(1, min(5, dead + 2));",
    ),
    "strswitch": (
        '__gshared string key = "beta"; int sw(string s) { switch (s) '
        '{ case "alpha": return 1; case "beta": return 2; default: '
        "return 0; } }",
        "total += sw(key);",
    ),
    "base_class": (
        "class Base { ~this() { ++total; } } "
        "class B : Base { ~this() { ++dead; } }",
        None,
    ),
    "collecting_thread": (
        "",
        "++total;",
        "new B;",
        "import core.thread: Thread; auto collector = new Thread({ "
        "GC.collect; GC.collect; }); collector.start; collector.join;",
    ),
    "heap_struct": (
        "struct S { int value; ~this() { ++total; ++dead; } }",
        None,
        "auto s = new S(1); assert(s.value == 1);",
    ),
    "struct_field": (
        "struct Part { ~this() { ++total; } } "
        "class B { Part part; ~this() { ++dead; } }",
        None,
    ),
    "thread_local_first_touch": (
        "int threadLocalDead;",
        "++threadLocalDead; ++total;",
    ),
    "struct_array": (
        "struct S { int value; ~this() { ++total; ++dead; } }",
        None,
        "auto array = new S[4]; assert(array.length == 4);",
    ),
    "struct_locals_with_destructors": (
        "struct S { int value; ~this() { ++total; } }",
        "S[3] locals; total += locals[0].value;",
    ),
    "structeq": (
        "struct P { int x; string s; }",
        'auto a = P(1, "q"); auto b = P(1, "q"); if (a == b) total += '
        "1;",
    ),
    "structmethodtmpl": (
        'struct V { int x; V opBinary(string op : "+")(V o) { return '
        "V(x + o.x); } int opIndex(size_t i) { return x + cast(int) i; "
        "} int opCall(int k) { return x * k; } }",
        "auto v = V(1) + V(2); total += v[1] + v(2);",
    ),
    "superdtor": (
        "class Base { ~this() { total += 1; } } class D2 : Base { "
        "~this() { total += 2; } } void more() { foreach (i; 0 .. 4) "
        "new D2; } shared static this() { more; }",
        "total += 1;",
    ),
    "ternary": (
        "",
        "total += dead > 5 ? 1 : 2;",
    ),
    "ternstr": (
        '__gshared string s1 = "a", s2 = "bc";',
        "auto s = dead % 2 ? s1 : s2; total += s.length; if (s is s1) "
        'total += 1; if (s == "bc") total += 1;',
    ),
    "tlsstruct": (
        "struct T { int a; long b; } T tl;",
        "++tl.a; total += tl.a;",
    ),
    "tlsvar": (
        "int tl; static this() { tl = 0; }",
        "++tl; total += tl;",
    ),
    "tmplfirst": (
        "T twice(T)(T x) { return x + x; } T pick(T)(T a, T b) { "
        "return a > b ? a : b; }",
        "total += twice(3L) + pick!short(1, 2);",
    ),
    "tohash": (
        "",
        "total += (hashOf(dead) & 1) + 1;",
    ),
    "trycatch_scopeexit": (
        "",
        "scope(exit) ++total; try { if (total < 0) throw new "
        'Exception("never"); } catch (Exception) { }',
    ),
    "typeidname": (
        "",
        "total += typeid(this).name.length;",
    ),
    "typesafevar": (
        "int sum(int[] xs...) { int s; foreach (x; xs) s += x; return "
        "s; }",
        "total += sum(1, 2, 3);",
    ),
    "union_": (
        "union U { int i; float f; ubyte[4] b; }",
        "U u; u.f = 1.0f; total += u.b[3];",
    ),
    "whileasg": (
        "",
        "int i = 3; while (i) { i = i - 1; total += 1; }",
    ),
    "withstmt": (
        "struct P { int x, y; }",
        "P p = P(1, 2); with (p) total += x + y;",
    ),
    "write_gshared": (
        "",
        "total += 1;",
    ),
}


def finalizer_shape_source(name: str, value: tuple[str | None, ...]) -> str:
    shape = FinalizerShape(*value)
    destructor = "" if shape.body is None else f"""
        class B {{
            int id;
            ~this() {{ {shape.body} ++dead; }}
        }}"""
    return f"""
        module shape_{name};
        __gshared int dead;
        __gshared long total;
        {shape.declarations}{destructor}
        pragma(inline, false) void make() {{
            foreach (n; 0 .. 2000) {{
                {shape.make}
            }}
        }}
        public bool finalizes() {{
            import core.memory: GC;
            make;
            {shape.collect}
            return dead > 1000 && total > 0;
        }}
    """


# Runs the named shapes in one process. A hang gives the output that the
# process had written so far, marked as a timeout.
def run_finalizer_shapes(
    backend: str, names: list[str], app: Path,
) -> tuple[str, bool]:
    write(app / "dub.sdl", dub_project_recipe("finalizer"))
    for name in names:
        write(
            app / "source" / f"shape_{name}.d",
            finalizer_shape_source(name, FINALIZER_SHAPES[name]),
        )
    imports = "".join(f"import shape_{name};\n" for name in names)
    reports = "".join(
        f'fprintf(stderr, "{name} %s\\n", shape_{name}.finalizes '
        '? "ok".ptr : "failed".ptr);\n'
        for name in names
    )
    write(
        app / "source" / "main.d",
        "module main;\nimport core.stdc.stdio: fprintf, stderr;\n"
        + imports + "unittest {\n" + reports + "}\nint main() { return 0; }\n",
    )

    try:
        if backend == "native":
            result = subprocess.run(
                ["dmd", "-unittest", "-of=native", *sorted(
                    str(path.relative_to(app))
                    for path in (app / "source").glob("*.d")
                )],
                capture_output=True, check=False, text=True, cwd=app,
            )
            assert result.returncode == 0, output(result)
            result = subprocess.run(
                [str(app / "native")], capture_output=True, check=False,
                text=True, cwd=app, timeout=FINALIZER_TIMEOUT_SECONDS,
            )
        else:
            result = run_sb(
                f"--backend={backend}", "--no-optimise-image", str(app),
                cwd=app.parent, timeout_seconds=FINALIZER_TIMEOUT_SECONDS,
            )
    except subprocess.TimeoutExpired as timeout:
        def decoded(data: str | bytes | None) -> str:
            if data is None:
                return ""
            return data if isinstance(data, str) else data.decode(
                errors="replace")

        return (
            decoded(timeout.stdout) + decoded(timeout.stderr)
            + f"\ntimed out after {FINALIZER_TIMEOUT_SECONDS} s\n"
        ), False
    return output(result), True


FINALIZER_TIMEOUT_SECONDS = 300


class FinalizerShapes:
    def __init__(self, backend: str, root: Path) -> None:
        self.backend = backend
        self._root = root
        self._alone: dict[str, str] = {}
        self.text, self.completed = run_finalizer_shapes(
            backend, list(FINALIZER_SHAPES), root / "all" / "app",
        )

    # The combined run is the fast path. When it did not finish, a shape
    # without a report runs alone, so that one defect makes one test red.
    def verdict(self, shape: str) -> str:
        lines = self.text.splitlines()
        if f"{shape} ok" in lines or f"{shape} failed" in lines:
            return self.text
        if self.completed:
            return self.text
        if shape not in self._alone:
            self._alone[shape], _ = run_finalizer_shapes(
                self.backend, [shape], self._root / shape / "app",
            )
        return self._alone[shape]


@pytest.fixture(scope="module", params=FINALIZER_BACKENDS)
def finalizer_shapes(
    request: pytest.FixtureRequest, tmp_path_factory: pytest.TempPathFactory,
) -> FinalizerShapes:
    return FinalizerShapes(
        request.param,
        tmp_path_factory.mktemp(f"finalizer-{request.param}"),
    )


@pytest.mark.xdist_group("finalizer-shapes")
@pytest.mark.parametrize("shape", sorted(FINALIZER_SHAPES))
def test_destructor_shape_runs_in_finalizer(
    finalizer_shapes: FinalizerShapes, shape: str,
) -> None:
    text = finalizer_shapes.verdict(shape)

    assert f"{shape} ok" in text.splitlines(), (
        f"{finalizer_shapes.backend}:\n{text[-3000:]}"
    )


# A dub recipe whose unittest configuration is an executable: dub's own
# synthetic unittest configuration would put a generated stub with its
# own `main` first, and a program takes the first root `main` it finds.
def dub_project_recipe(name: str) -> str:
    return (
        f'name "{dub_name(name)}"\ntargetType "library"\n'
        'configuration "unittest" {\n    targetType "executable"\n}\n'
    )


# The `dub test` row of `bin/bench` runs the tests with the program
# arguments, as the other rows give them to `main`.
@pytest.mark.parametrize("backend", ["dmd", "bytecode"])
def test_bench_gives_program_arguments_to_every_row(
    tmp_path: Path, backend: str,
) -> None:
    write(tmp_path / "app" / "dub.sdl", dub_project_recipe("bench-arguments"))
    write(
        tmp_path / "app" / "source" / "app.d",
        """
        module app;
        import core.runtime: Runtime;
        unittest {
            assert(Runtime.args.length == 2 && Runtime.args[1] == "x");
        }
        int main(string[] args) { return args.length == 2 ? 0 : 1; }
        """,
    )

    result = run_bench(
        str(tmp_path / "app"), f"--backend={backend}", "--runs=1",
        "--warmup=0", "--", "x", cwd=tmp_path,
    )

    assert result.returncode == 0, output(result)


# Loading std makes the frontend large while the executable does no work.
# Native RAM must exclude that frontend; backend RAM must include the
# frontend that stays loaded, without accumulating repeated runs.
@pytest.mark.parametrize("backend", ["dmd", *BACKENDS])
@pytest.mark.parametrize("dub_project", [False, True])
def test_bench_ram_scope(
    tmp_path: Path, backend: str, dub_project: bool,
) -> None:
    app = tmp_path / "app"
    if dub_project:
        write(app / "dub.sdl", dub_project_recipe("bench-ram"))
    source = app / "source" if dub_project else app
    write(source / "app.d", "module app; import std; void main() {}")
    peaks = []
    for warmup, runs in ((0, 1), (2, 4)):
        result = run_bench(
            str(app), f"--backend={backend}", f"--runs={runs}",
            f"--warmup={warmup}", cwd=tmp_path,
        )
        assert result.returncode == 0, output(result)
        row_name = "dub" if backend == "dmd" and dub_project else backend
        table = re.sub(r"\x1b\[[0-9;]*m", "", result.stdout)
        row = next(line for line in table.splitlines()
                   if line.startswith(row_name + " ") and "PASS" in line)
        match = re.search(r"([0-9.]+) (MiB|KiB|B)$", row)
        assert match, row
        scales = {"MiB": 1024 * 1024, "KiB": 1024, "B": 1}
        peaks.append(float(match[1]) * scales[match[2]])
    if backend == "dmd":
        assert max(peaks) < 32 * 1024 * 1024, peaks
    else:
        assert min(peaks) > 64 * 1024 * 1024, peaks
    assert max(peaks) < min(peaks) * 1.25 + 4 * 1024 * 1024, peaks


# A later run can fail even when the timing run printed passing counts.
# CTFE cannot call lstat64 from std.file.exists (verified on this fixture).
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_bench_reports_memory_run_failure(tmp_path: Path, backend: str) -> None:
    app = tmp_path / "app"
    write(app / "dub.sdl", dub_project_recipe("bench-ram-failure"))
    write(app / "source" / "app.d", """
        module app;
        import std.file: exists, write;
        import std.stdio: writeln;
        int main() {
            if (exists("ran")) return 1;
            write("ran", "done");
            writeln("1 test(s) run, 0 failed");
            return 0;
        }
    """)
    result = run_bench(
        str(app), f"--backend={backend}", "--runs=1", "--warmup=0",
        cwd=tmp_path,
    )
    assert result.returncode != 0, output(result)
    assert "memory run failed" in result.stderr, output(result)
    assert "1/1" in result.stdout, output(result)
    assert "FAIL" in result.stdout, output(result)


# A throw from a `crt_destructor` function makes the program fail. Compiled D
# aborts there, so only the backends have a row.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_throw_from_a_crt_destructor_fails_the_program(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdio: puts;
        pragma(crt_destructor) void crtDestructor() { throw new Exception("destructor failed"); }
        void main() { puts("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert "destructor failed" in result.stderr
    assert result.returncode == 1, output(result)


def write_cpp_exception_project(tmp_path: Path) -> None:
    write(
        tmp_path / "app" / "dub.sdl",
        dub_project_recipe("cpp-exception")
        + f'dependency "{dub_name("cpp-exception-dep")}"'
        + ' path="../dependency"\n',
    )
    write(
        tmp_path / "app" / "source" / "main.d",
        """
        module main;
        import core.stdc.stdio: fflush, printf, stdout;
        import dep: throwsFromCpp;
        int main() {
            printf("about to throw\\n");
            fflush(stdout);
            try {
                throwsFromCpp;
            } catch (Throwable) {
                printf("caught\\n");
                return 3;
            }
            return 0;
        }
        """,
    )
    write(
        tmp_path / "dependency" / "dub.sdl",
        f'name "{dub_name("cpp-exception-dep")}"\n'
        'targetType "staticLibrary"\n'
        'preBuildCommands "c++ -c -fPIC $PACKAGE_DIR/throws.cpp'
        ' -o $PACKAGE_DIR/throws.o"\n'
        'sourceFiles "throws.o"\nlibs "stdc++"\n',
    )
    write(
        tmp_path / "dependency" / "throws.cpp",
        """
        #include <stdexcept>
        void throwsFromCpp() { throw std::runtime_error("boom"); }
        """,
    )
    write(
        tmp_path / "dependency" / "source" / "dep.d",
        "module dep;\nextern(C++) void throwsFromCpp();\n",
    )


# A C++ exception that unwinds past every frame of the program ends the
# process as it ends compiled D: nothing catches or translates it, and a D
# `catch (Throwable)` never matches a foreign exception. Compiled D dies of
# `SIGABRT` here, and only a process shows that. The dependency compiles its
# own C++ source into an object file that the image links.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_cpp_exception_terminates_the_process_uncaught(
    tmp_path: Path, backend: str,
) -> None:
    if shutil.which("c++") is None:
        pytest.skip("no C++ compiler is on PATH")

    write_cpp_exception_project(tmp_path)

    result = run_app(tmp_path, backend)

    assert "about to throw" in result.stdout, output(result)
    assert "caught" not in result.stdout, output(result)
    assert "std::runtime_error" in result.stderr, output(result)
    assert result.returncode == -signal.SIGABRT, output(result)


# GNU ld with `--as-needed` drops a library that no object before it needs. Only
# the root code needs this one, so the image has to refer to its symbol. `CC`
# forces that linker here, whatever the machine's default is.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_library_stays_with_a_linker_that_drops_libraries(
    tmp_path: Path, backend: str, monkeypatch: pytest.MonkeyPatch,
) -> None:
    if shutil.which("ld.bfd") is None:
        pytest.skip("no GNU ld on PATH")

    use_bfd_linker(tmp_path, monkeypatch, "-Wl,--as-needed")

    result = run_with_answer_library(
        tmp_path, backend,
        'libs "answer"\nlflags "-Llib" "-rpath=$PACKAGE_DIR/lib"',
        is_shared=True, call="answer")

    assert result.returncode == 0, output(result)
    assert "value 42" in guest_lines(result), output(result)


# `exit` in a module destructor ends druntime's destructor phase. The
# `crt_destructor` functions are not druntime's, so they still run.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_crt_destructor_runs_after_exit_in_a_module_destructor(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module main;
        import core.stdc.stdio: puts;
        import core.stdc.stdlib: exit;
        pragma(crt_constructor) void crtConstructor() { puts("crt constructor"); }
        pragma(crt_destructor) void crtDestructor() { puts("crt destructor"); }
        shared static ~this() { puts("shared destructor"); exit(5); }
        void main() { puts("main"); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 5, output(result)
    assert guest_lines(result) == [
        "crt constructor", "main", "shared destructor", "crt destructor",
    ]


# A guest program that calls a native dependency: the dependency's template
# instances and functions are built into an image the backends call, and
# each shape states what the program's `main` returns. A shape without
# `imports` is a dub project in `app`; with `imports` it is a bare `app`
# directory that imports from `deps`. `optimised` leaves the image
# optimisation on, which is the default of `bin/sb`.
class ImageShape(NamedTuple):
    files: dict[str, str | Callable[[], str]]
    backends: tuple[str, ...] = tuple(BACKENDS)
    imports: bool = False
    optimised: bool = False
    status: int = 0
    arguments: tuple[str, ...] = ()


def dub_app_recipe(name: str, settings: str = "") -> str:
    return (
        f'name "{dub_name(name)}"\ntargetType "library"\n{settings}'
        'configuration "unittest" {\n    targetType "executable"\n}\n'
    )


def dub_library(name: str) -> Callable[[], str]:
    return lambda: f'name "{dub_name(name)}"\ntargetType "library"\n'


def dub_dependency(name: str) -> str:
    return f'dependency "{dub_name(name)}" path="../dependency"\n'


def snippet_shape(code: str, result: int, backends: tuple[str, ...]) -> ImageShape:
    return ImageShape(
        {
            "app/root.d": (
                "module root;\n" + code
                + f"\nint main() {{ return answer == {result} ? 0 : 1; }}\n"
            ),
        },
        backends=backends,
    )


# CTFE cannot call native code, so the shapes and C projects that need a
# dependency image run on the other backends only.
NATIVE_AND_BACKENDS = ("native", *BACKENDS)
NATIVE_AND_FILE_BACKENDS = ("native", *FILE_BACKENDS)

IMAGE_SHAPES: dict[str, ImageShape] = {
    # The frontend accepts a delegate type as callable. Image compilation
    # must not call the lambda that this template uses to define a type.
    "template_yielding_type": snippet_shape("""
        import std.traits: SetFunctionAttributes;
        int answer() {
            return SetFunctionAttributes!(int delegate(), `D`, 0).sizeof
                == (int delegate()).sizeof;
        }
        """, 1, NATIVE_AND_BACKENDS),
    # Two overloads of one template share the name `answer!int`.
    "overloaded_template": ImageShape(
        {
            "deps/overloads.d": """
                module overloads;
                template answer(T) {
                    T answer() { return 17; }
                    T answer(T value) { return value + 1; }
                }
                int invoke(string moduleName)() {
                    mixin("import " ~ moduleName ~ ";");
                    return mixin(moduleName ~ ".rootAnswer()");
                }
                """,
            "app/root.d": """
                module root;
                import overloads;
                int rootAnswer() { return 31; }
                int main() {
                    assert(answer!int() == 17);
                    assert(answer!int(23) == 24);
                    assert(invoke!(__MODULE__)() == 31);
                    return 0;
                }
                """,
        },
        imports=True,
    ),
    # Only the guest's own call instantiates `doubled!int`.
    "template_instantiated_only_by_guest": ImageShape(
        {
            "deps/only_guest.d": """
                module only_guest;
                auto doubled(T)(T x) { return cast(T) (x + x); }
                """,
            "app/root.d": """
                module root;
                import only_guest;
                int main() { return doubled(21) == 42 ? 0 : 1; }
                """,
        },
        imports=True,
    ),
    # `&pick!(string)` binds to the more specialised array overload; the
    # call `pick("hello")` must still reach the scalar overload.
    "overload_partial_ordering": ImageShape(
        {
            "deps/ordering.d": """
                module ordering;
                size_t pick(S)(S value) { return 1; }
                size_t pick(S : C[], C)(S[] values) { return 2; }
                """,
            "app/root.d": """
                module root;
                import ordering;
                int main() { assert(pick("hello") == 1); return 0; }
                """,
        },
        imports=True,
        optimised=True,
    ),
    # A nested function that captures a local escapes through the returned
    # `Wrapped!f`, so `only!false` has a heap closure frame.
    "closure_across_the_barrier": ImageShape(
        {
            "deps/closure_dep.d": """
                module closure_dep;
                struct Wrapped(alias pred) {
                    int value;
                    int get() { return pred(value); }
                }
                auto only(bool exact)(int base) {
                    int captured = base;
                    int f(int x) {
                        static if (exact)
                            return x * captured;
                        else
                            return x + captured;
                    }
                    return Wrapped!f(5);
                }
                """,
            "app/root.d": """
                module root;
                import closure_dep;
                int main() { assert(only!false(10).get() == 15); return 0; }
                """,
        },
        backends=tuple(FILE_BACKENDS),
        imports=True,
        optimised=True,
    ),
    "narrow_template_arguments": ImageShape(
        {
            "deps/narrow.d": """
                module narrow;
                struct Selection(ushort value) { int member = value; }
                int read(T)(T value) { return value.member; }
                int number(short value)() { return value; }
                int literal(string value)() { return value == "!cast(ushort)1u"; }
                """,
            "app/root.d": """
                module root;
                import narrow;
                int main() {
                    assert(read(Selection!1()) == 1);
                    assert(number!(-2)() == -2);
                    assert(literal!"!cast(ushort)1u"() == 1);
                    return 0;
                }
                """,
        },
        imports=True,
    ),
    "atomic_fetch_add_in_a_project": ImageShape(
        {
            "app/root.d": """
                module root;
                import core.atomic: atomicFetchAdd;
                int main() {
                    shared int value = 17;
                    assert(atomicFetchAdd(value, 4) == 17);
                    assert(value == 21);
                    return 0;
                }
                """,
        },
        backends=NATIVE_AND_FILE_BACKENDS,
    ),
    # A dependency's `__gshared` variable lives in the native image: native
    # and interpreted code share one storage.
    "dependency_global": ImageShape(
        {
            "app/dub.sdl": lambda: f"""
                name "{dub_name("global-app")}"
                targetType "library"
                targetName "global-app"
                {dub_dependency("global-dependency")}
                configuration "unittest" {{
                    targetType "executable"
                }}
                """,
            "dependency/dub.sdl": lambda: f"""
                name "{dub_name("global-dependency")}"
                targetType "staticLibrary"
                """,
            "dependency/source/global_dependency.d": """
                module global_dependency;
                __gshared int counter = 0;
                void bump() { ++counter; }
                struct Settings {
                    static string path = "default";
                    static void setPath(string value) { path = value; }
                }
                """,
            "app/source/global_app.d": """
                module global_app;
                import global_dependency;
                int main() {
                    if (counter != 0) return 1;
                    bump();
                    if (counter != 1) return 2;
                    if (Settings.path != "default") return 3;
                    Settings.setPath("changed");
                    if (Settings.path != "changed") return 4;
                    return 0;
                }
                """,
        },
        backends=tuple(FILE_BACKENDS),
    ),
    # The interpreted reader on a new thread sees that thread's own copy of
    # the dependency's thread-local variable.
    "dependency_thread_local_per_thread": ImageShape(
        {
            "app/dub.sdl": lambda: f"""
                name "{dub_name("global-app")}"
                targetType "library"
                targetName "global-app"
                {dub_dependency("global-dependency")}
                configuration "unittest" {{
                    targetType "executable"
                }}
                """,
            "dependency/dub.sdl": lambda: f"""
                name "{dub_name("global-dependency")}"
                targetType "staticLibrary"
                """,
            "dependency/source/global_dependency.d": """
                module global_dependency;
                import core.thread: Thread;
                struct Settings {
                    static string path = "default";
                    static void setPath(string value) { path = value; }
                }
                string readOnNewThread(string delegate() read) {
                    string seen;
                    auto thread = new Thread({ seen = read(); });
                    thread.start;
                    thread.join;
                    return seen;
                }
                """,
            "app/source/global_app.d": """
                module global_app;
                import global_dependency;
                int main() {
                    Settings.setPath("changed");
                    if (Settings.path != "changed") return 1;
                    if (readOnNewThread(() => Settings.path) != "default")
                        return 2;
                    if (Settings.path != "changed") return 3;
                    return 0;
                }
                """,
        },
        backends=tuple(FILE_BACKENDS),
    ),
    # The native base declares a second virtual method whose return type
    # dmd must infer and that the guest never calls.
    "subclass_of_native_class_with_inferred_virtual_method": ImageShape(
        {
            "dependency/dub.sdl": dub_library("vtable-dep"),
            "dependency/source/vtable_dep.d": """
                module vtable_dep;
                import std.algorithm.iteration: filter;

                class Base {
                    private int _value;
                    this(int value) { _value = value; }
                    int value() { return _value; }
                    auto positives(int[] xs) {
                        return xs.filter!(x => x > 0);
                    }
                }
                """,
            "app/dub.sdl": lambda: dub_app_recipe(
                "vtable-app", dub_dependency("vtable-dep"),
            ),
            "app/source/vtable_app.d": """
                module vtable_app;
                import vtable_dep;

                class Derived : Base {
                    this(int value) { super(value); }
                    override int value() { return super.value() + 1; }
                }

                int main() {
                    auto derived = new Derived(41);
                    return derived.value() == 42 ? 0 : 1;
                }
                """,
        },
    ),
    "address_of_native_inferred_free_function": ImageShape(
        {
            "dependency/dub.sdl": dub_library("fnptr-dep"),
            "dependency/source/fnptr_dep.d": """
                module fnptr_dep;
                auto increment(int x) { return x + 1; }
                """,
            "app/dub.sdl": lambda: dub_app_recipe(
                "fnptr-app", dub_dependency("fnptr-dep"),
            ),
            "app/source/fnptr_app.d": """
                module fnptr_app;
                import fnptr_dep;
                int main() {
                    auto fp = &increment;
                    return fp(41) == 42 ? 0 : 1;
                }
                """,
        },
    ),
    # The call passes the `TypeInfo` tuple before the declared parameters
    # and the extra arguments after them, as compiled D does.
    "new_native_class_with_variadic_constructor": ImageShape(
        {
            "dependency/dub.sdl":
                dub_library("variadic-ctor-dep"),
            "dependency/source/variadic_ctor_dep.d": """
                module variadic_ctor_dep;
                import core.vararg;

                class Summer {
                    int total;
                    this(int first, ...) {
                        total = first;
                        foreach (type; _arguments) {
                            assert(type == typeid(int));
                            total += va_arg!int(_argptr);
                        }
                    }
                }
                """,
            "app/dub.sdl": lambda: dub_app_recipe(
                "variadic-ctor-app",
                dub_dependency("variadic-ctor-dep"),
            ),
            "app/source/variadic_ctor_app.d": """
                module variadic_ctor_app;
                import variadic_ctor_dep;

                int main() {
                    auto summer = new Summer(1, 2, 3);
                    return summer.total == 6 ? 0 : 1;
                }
                """,
        },
        backends=tuple(FILE_BACKENDS),
    ),
    "new_native_struct_with_variadic_constructor": ImageShape(
        {
            "dependency/dub.sdl":
                dub_library("variadic-struct-ctor-dep"),
            "dependency/source/variadic_struct_ctor_dep.d": """
                module variadic_struct_ctor_dep;
                import core.vararg;

                struct Summer {
                    int total;
                    this(int first, ...) {
                        total = first;
                        foreach (type; _arguments) {
                            assert(type == typeid(int));
                            total += va_arg!int(_argptr);
                        }
                    }
                }
                """,
            "app/dub.sdl": lambda: dub_app_recipe(
                "variadic-struct-ctor-app",
                dub_dependency("variadic-struct-ctor-dep"),
            ),
            "app/source/variadic_struct_ctor_app.d": """
                module variadic_struct_ctor_app;
                import variadic_struct_ctor_dep;

                int main() {
                    auto summer = new Summer(1, 2, 3);
                    return summer.total == 6 ? 0 : 1;
                }
                """,
        },
        backends=tuple(FILE_BACKENDS),
    ),
    # A native class's `auto` method, reached through a delegate that the
    # guest takes.
    "native_inferred_method_through_delegate": ImageShape(
        {
            "dependency/dub.sdl":
                dub_library("delegate-dep"),
            "dependency/source/delegate_dep.d": """
                module delegate_dep;

                class Greeter {
                    private int _base;
                    this(int base) { _base = base; }
                    auto answer(int x) { return _base + x; }
                }
                """,
            "app/dub.sdl": lambda: dub_app_recipe(
                "delegate-app",
                dub_dependency("delegate-dep"),
            ),
            "app/source/delegate_app.d": """
                module delegate_app;
                import delegate_dep;

                int main() {
                    auto instance = new Greeter(40);
                    auto dg = &instance.answer;
                    return dg(2) == 42 ? 0 : 1;
                }
                """,
        },
    ),
    # dub compiles a package from its own directory with paths relative to
    # it, so a root module's `__FILE__` is that relative path.
    "root_module_file_is_relative_to_the_project": ImageShape(
        {
            "app/dub.sdl": lambda: dub_app_recipe(
                "filename", 'sourcePaths "sub"\nimportPaths "imports"\n',
            ),
            "app/imports/.keep": "",
            "app/sub/file_name.d": """
                module file_name;
                int main() { return __FILE__ == "sub/file_name.d" ? 0 : 1; }
                """,
        },
    ),
    # An empty source file is a valid module.
    "empty_root_source": ImageShape(
        {
            "app/dub.sdl": lambda: dub_app_recipe("emptyroot"),
            "app/source/main_empty_root.d": """
                module main_empty_root;
                int main() { return 0; }
                """,
            "app/source/empty_root.d": "",
        },
    ),
    # dub's debug and unittest build types pass `-debug`.
    "dub_debug_mode_compiles_debug_blocks": ImageShape(
        {
            "app/dub.sdl": lambda: dub_app_recipe("debugmode"),
            "app/source/debug_mode.d": """
                module debug_mode;
                int main() { debug { return 0; } return 1; }
                """,
        },
    ),
    # The `-version` flag of the command line reaches the image build.
    "image_build_receives_version_flag": ImageShape(
        {
            "deps/versioned.d": """
                module versioned;
                int answer(T)() {
                    version (ImageSetting) return 42; else return 1;
                }
                """,
            "app/root.d": """
                module root;
                import versioned;
                int main() { return answer!int == 42 ? 0 : 1; }
                """,
        },
        imports=True,
        arguments=("--version=ImageSetting",),
    ),
    # A root-owned type nested two levels deep in the arguments of a
    # dependency template instance: the instance is not in the image, and
    # one with only built-in and dependency types is.
    "nested_template_argument_with_a_root_type": ImageShape(
        {
            "deps/nested_root.d": """
                module nested_root;
                struct Bucket(K, V) { K key; V value; }
                void store(T)(T value) {}
                """,
            "app/root.d": """
                module root;
                import nested_root;
                class Thing {}
                int main() {
                    Bucket!(string, void delegate(Thing)) bucket;
                    store(bucket);
                    Bucket!(string, void delegate(int)) other;
                    store(other);
                    return 0;
                }
                """,
        },
        imports=True,
    ),
    "thread_object_from_a_druntime_template": snippet_shape("""
        import core.thread: Thread;
        int answer() {
            auto thread = new Thread({});
            thread.start;
            thread.join;
            return 0;
        }
        """, 0, NATIVE_AND_FILE_BACKENDS),
    # A Phobos template instance that the program instantiates.
    "phobos_rebindable_alias_overloads": snippet_shape("""
        import std.typecons: rebindable;
        int answer() {
            int[] values = [17];
            return rebindable(values)[0];
        }
        """, 17, NATIVE_AND_BACKENDS),
    "phobos_among_with_a_lambda": snippet_shape("""
        import std.algorithm.comparison: among;
        int answer() {
            return among!((a, b) => a == b)("a", "x", "a");
        }
        """, 2, NATIVE_AND_BACKENDS),
    "recursive_constructor": snippet_shape("""
        struct Recursive {
            this(int depth) {
                if (depth > 0) {
                    auto child = Recursive(depth - 1);
                }
            }
        }
        int answer() {
            auto value = Recursive(0);
            return 0;
        }
        """, 0, NATIVE_AND_BACKENDS),
    "recursive_function_literal": snippet_shape("""
        int answer() {
            int delegate(int) recursive = (int depth) {
                if (depth > 0) return __traits(parent, depth)(depth - 1);
                return 7;
            };
            return recursive(3);
        }
        """, 7, NATIVE_AND_BACKENDS),
    "phobos_bigint": snippet_shape("""
        import std.bigint: BigInt;
        int answer() { return BigInt("123").toInt; }
        """, 123, NATIVE_AND_BACKENDS),
    "to_delegate_of_an_extern_c_function": snippet_shape("""
        import std.functional: toDelegate;
        extern(C) int increment(int value) { return value + 1; }
        int answer() { return toDelegate(&increment)(16); }
        """, 17, NATIVE_AND_FILE_BACKENDS),
    "atomic_fetch_add_with_phobos_min_max": snippet_shape("""
        import core.atomic: atomicFetchAdd;
        import std.algorithm.comparison: min, max;
        int answer() {
            shared int value = 17;
            ulong amount = 4;
            const previous = atomicFetchAdd(value, min(amount, max(amount, 2UL)));
            assert(value == 21);
            return previous;
        }
        """, 17, NATIVE_AND_FILE_BACKENDS),
    "atomic_load_through_a_pointer": snippet_shape("""
        import core.internal.atomic: atomicLoad;
        int answer() {
            shared int value = 42;
            auto pointer = &value;
            return atomicLoad(cast(int*) pointer);
        }
        """, 42, NATIVE_AND_FILE_BACKENDS),
    # `atomicLoad` has inline assembler, so only its native instance runs.
    # Its body only moves a pointer, a class reference or an enum's base
    # value, so the image compiles it over a stand-in for the root type.
    "atomic_load_root_pointer": snippet_shape("""
        import core.atomic: atomicLoad;
        struct Pair { int first, second; }
        shared Pair pair = Pair(3, 4);
        int answer() {
            shared(Pair*) pointer = &pair;
            return atomicLoad(pointer).first * 10 + atomicLoad(pointer).second;
        }
        """, 34, NATIVE_AND_FILE_BACKENDS),
    "atomic_load_root_class": snippet_shape("""
        import core.atomic: atomicLoad;
        class Node { int value; this(int value) { this.value = value; } }
        int answer() {
            shared Node node = cast(shared) new Node(7);
            return atomicLoad(node).value;
        }
        """, 7, NATIVE_AND_FILE_BACKENDS),
    "atomic_store_root_enum": snippet_shape("""
        import core.atomic: atomicLoad, atomicStore;
        enum Color : ubyte { red, green }
        int answer() {
            shared Color color = Color.red;
            atomicStore(color, Color.green);
            return atomicLoad(color) == Color.green ? 1 : 0;
        }
        """, 1, NATIVE_AND_FILE_BACKENDS),
    # A result check. On an LDC host the body of `loadUnaligned` calls LLVM
    # inline IR; the result is the same whichever copy of it runs. That the
    # image holds it is checked by
    # `test_an_instance_with_inline_ir_needs_an_image`.
    "unaligned_vector_load": snippet_shape("""
        import core.simd: float4, loadUnaligned;
        int answer() {
            float[5] values = [0, 1, 2, 3, 4];
            const vector = loadUnaligned(cast(const(float4)*) &values[1]);
            return cast(int) (vector[0] + vector[1] + vector[2] + vector[3]);
        }
        """, 10, NATIVE_AND_FILE_BACKENDS),
    # A result check: `total!float` calls `loadUnaligned`, and the result is
    # the same whichever copy of `total!float` runs.
    "guest_instance_calls_an_image_instance": ImageShape(
        {
            "deps/vectors.d": """
                module vectors;
                import core.simd: float4, loadUnaligned;
                int total(T)(const(T)[] values) {
                    const vector = loadUnaligned(cast(const(float4)*) values.ptr);
                    return cast(int) (vector[0] + vector[1] + vector[2] + vector[3]);
                }
                """,
            "app/root.d": """
                module root;
                import vectors;
                int main() {
                    float[4] values = [1, 2, 3, 4];
                    return total(values[]) == 10 ? 0 : 1;
                }
                """,
        },
        backends=NATIVE_AND_FILE_BACKENDS,
        imports=True,
    ),
    # `first!(const(Pair)*)` has inline assembler and a root type as a
    # pointee: the image compiles it over a stand-in for `Pair`, and the call
    # is native.
    "inline_asm_instance_with_a_root_pointee": ImageShape(
        {
            "deps/peek.d": """
                module peek;
                int first(T)(T value) {
                    asm { nop; }
                    return *cast(const(int)*) value;
                }
                """,
            "app/root.d": """
                module root;
                import peek;
                struct Pair { int first, second; }
                int main() {
                    const pair = Pair(42, 7);
                    return first(&pair) == 42 ? 0 : 1;
                }
                """,
        },
        backends=NATIVE_AND_FILE_BACKENDS,
        imports=True,
    ),
    # A nested function has no native copy of its own, so the instance that holds it
    # is native when the nested function has inline assembler.
    "inline_asm_in_a_nested_function": ImageShape(
        {
            "deps/nested.d": """
                module nested;
                int first(T)(T value) {
                    int inner() { asm { nop; } return 42; }
                    return inner() + cast(int) value;
                }
                """,
            "app/root.d": """
                module root;
                import nested;
                int main() { return first(0) == 42 ? 0 : 1; }
                """,
        },
        backends=NATIVE_AND_FILE_BACKENDS,
        imports=True,
    ),
    # The same for a nested function that is `static`.
    "inline_asm_in_a_static_nested_function": ImageShape(
        {
            "deps/nested.d": """
                module nested;
                int first(T)(T value) {
                    static int inner() { asm { nop; } return 42; }
                    return inner() + cast(int) value;
                }
                """,
            "app/root.d": """
                module root;
                import nested;
                int main() { return first(0) == 42 ? 0 : 1; }
                """,
        },
        backends=NATIVE_AND_FILE_BACKENDS,
        imports=True,
    ),
    # The same for a function literal.
    "inline_asm_in_a_function_literal": ImageShape(
        {
            "deps/nested.d": """
                module nested;
                int first(T)(T value) {
                    auto inner = () { asm { nop; } return 42; };
                    return inner() + cast(int) value;
                }
                """,
            "app/root.d": """
                module root;
                import nested;
                int main() { return first(0) == 42 ? 0 : 1; }
                """,
        },
        backends=NATIVE_AND_FILE_BACKENDS,
        imports=True,
    ),
    # An instance without inline assembler keeps its guest body: the template
    # decides from the enum at compile time, which its base type would change.
    "root_enum_text": snippet_shape("""
        import std.conv: text;
        enum Color : ubyte { red, green }
        int answer() { return text(Color.green) == "green" ? 1 : 0; }
        """, 1, NATIVE_AND_FILE_BACKENDS),
}


def write_files(
    root: Path, files: dict[str, str | Callable[[], str]],
) -> None:
    for relative, text in files.items():
        write(root / relative, text() if callable(text) else text)


def run_image_shape(
    tmp_path: Path, backend: str, shape: ImageShape,
    env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    if backend == "native":
        sources = sorted(
            str(path) for folder in ("app", "deps")
            for path in (tmp_path / folder).glob("*.d")
        )
        dmd = shutil.which("dmd")
        if dmd is None:
            pytest.skip("dmd, the reference compiler, is not on PATH")
        executable = tmp_path / "native"
        compiled = subprocess.run(
            [dmd, "-unittest", f"-of={executable}", f"-od={tmp_path}",
             *sources],
            capture_output=True, check=False, text=True, timeout=120,
        )
        assert compiled.returncode == 0, output(compiled)
        return subprocess.run(
            [str(executable)], capture_output=True, check=False, text=True,
            timeout=120, cwd=tmp_path,
        )

    arguments = [f"--backend={backend}", *shape.arguments]
    if not shape.optimised:
        arguments.append("--no-optimise-image")
    if shape.imports:
        arguments += ["-I", str(tmp_path / "deps")]
    return run_sb(*arguments, str(tmp_path / "app"), cwd=tmp_path, env=env)


def image_shape_cases() -> list[tuple[str, str]]:
    return [
        (name, backend)
        for name, shape in IMAGE_SHAPES.items()
        for backend in shape.backends
    ]


@pytest.mark.parametrize(
    "name, backend", image_shape_cases(),
    ids=[f"{name}-{backend}" for name, backend in image_shape_cases()],
)
def test_guest_runs_against_a_native_dependency(
    tmp_path: Path, name: str, backend: str,
) -> None:
    shape = IMAGE_SHAPES[name]
    write_files(tmp_path, shape.files)

    result = run_image_shape(tmp_path, backend, shape)

    assert result.returncode == shape.status, output(result)


# `bin/sb` is built with LDC, so the image compiler it looks for on PATH is
# `ldc2`. A stub of that name on the child's PATH records each start and
# then runs the real compiler, or fails as a test of the error message says.
IMAGE_COMPILER = "ldc2"


def stub_compiler(directory: Path, script_body: str) -> Path:
    real = shutil.which(IMAGE_COMPILER)
    assert real is not None, f"{IMAGE_COMPILER} is not on PATH"
    stub = directory / "stubs" / IMAGE_COMPILER
    write(stub, "#!/bin/sh\n" + script_body.replace("@REAL@", real))
    stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
    return stub


def recording_compiler(directory: Path) -> Path:
    log = directory / "compiler.log"
    stub_compiler(directory, f'echo "$*" >> "{log}"\nexec "@REAL@" "$@"\n')
    return log


def image_builds(log: Path) -> int:
    if not log.exists():
        return 0
    return sum(" -shared " in f" {line} " for line in log.read_text().splitlines())


def compiler_starts(log: Path) -> int:
    return len(log.read_text().splitlines()) if log.exists() else 0


def image_directory_entries(project_root: Path) -> list[Path]:
    return sorted(project_root.glob(".snakebite/*/images/*"))


def run_with_stubs(
    tmp_path: Path, backend: str, *arguments: str,
) -> subprocess.CompletedProcess[str]:
    path = f"{tmp_path / 'stubs'}:{os.environ.get('PATH', '')}"
    return run_sb(
        f"--backend={backend}", *arguments, "-I", str(tmp_path / "deps"),
        str(tmp_path / "app"), cwd=tmp_path, env={"PATH": path},
    )


# A backend executes an instance of a dependency template unless its body
# has inline assembler, so only such an instance is in the image.
def write_answer_project(directory: Path, value: int = 7) -> None:
    write(
        directory / "deps" / "answers.d",
        f"""
        module answers;
        int answer(T)() {{ asm {{ nop; }} return {value}; }}
        """,
    )
    write(
        directory / "app" / "root.d",
        """
        module root;
        import answers;
        int main() { return answer!int(); }
        """,
    )


# Nothing about an unchanged project asks for another image: the second
# start, and a start after an edit that leaves the image source as it was,
# start no compiler at all. The two settings of the image optimisation each
# have an image of their own, and each is built once.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_unchanged_project_builds_its_image_once(
    tmp_path: Path, backend: str,
) -> None:
    write_answer_project(tmp_path)
    log = recording_compiler(tmp_path)

    first = run_with_stubs(tmp_path, backend)
    assert first.returncode == 7, output(first)
    assert image_builds(log) == 1

    starts = compiler_starts(log)
    again = run_with_stubs(tmp_path, backend)
    assert again.returncode == 7, output(again)
    assert compiler_starts(log) == starts

    write(
        tmp_path / "app" / "root.d",
        """
        module root;
        import answers;
        // An edit that calls the same template.
        int main() { return answer!int(); }
        """,
    )
    edited = run_with_stubs(tmp_path, backend)
    assert edited.returncode == 7, output(edited)
    assert compiler_starts(log) == starts

    unoptimised = run_with_stubs(tmp_path, backend, "--no-optimise-image")
    assert unoptimised.returncode == 7, output(unoptimised)
    assert image_builds(log) == 2

    for arguments in ([], ["--no-optimise-image"]):
        repeated = run_with_stubs(tmp_path, backend, *arguments)
        assert repeated.returncode == 7, output(repeated)
    assert image_builds(log) == 2


# A backend executes an instance of a dependency template whose body it can
# execute, so the image holds none of them: a project with only such
# instances needs no image and starts no image compiler, and an instance that
# only the image can run makes one.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_only_an_instance_that_no_backend_executes_needs_an_image(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "deps" / "ordinary.d",
        """
        module ordinary;
        int answer(T)() { return 7; }
        """,
    )
    write(
        tmp_path / "app" / "root.d",
        """
        module root;
        import ordinary;
        int main() { return answer!int(); }
        """,
    )
    log = recording_compiler(tmp_path)

    ordinary = run_with_stubs(tmp_path, backend)
    assert ordinary.returncode == 7, output(ordinary)
    assert image_builds(log) == 0

    write_answer_project(tmp_path)
    assembler = run_with_stubs(tmp_path, backend)
    assert assembler.returncode == 7, output(assembler)
    assert image_builds(log) == 1


# `bin/sb` is built with LDC, so the body of `loadUnaligned` calls LLVM inline
# IR, which no backend executes: the instance that a project calls is in an
# image, which a project with no such instance does not need.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_an_instance_with_inline_ir_needs_an_image(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "root.d",
        """
        module root;
        import core.simd: float4, loadUnaligned;
        int main() {
            float[5] values = [0, 1, 2, 3, 4];
            const vector = loadUnaligned(cast(const(float4)*) &values[1]);
            return cast(int) (vector[0] + vector[1] + vector[2] + vector[3]);
        }
        """,
    )
    log = recording_compiler(tmp_path)

    result = run_with_stubs(tmp_path, backend)
    assert result.returncode == 10, output(result)
    assert image_builds(log) == 1


# An edit to a dependency is in the next start's result, and builds the
# image that has the edit.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_dependency_edit_is_in_the_next_start(
    tmp_path: Path, backend: str,
) -> None:
    write_answer_project(tmp_path, 7)
    log = recording_compiler(tmp_path)

    before = run_with_stubs(tmp_path, backend, "--no-optimise-image")
    assert before.returncode == 7, output(before)
    assert image_builds(log) == 1

    write_answer_project(tmp_path, 9)
    after = run_with_stubs(tmp_path, backend, "--no-optimise-image")
    assert after.returncode == 9, output(after)
    assert image_builds(log) == 2


@pytest.mark.parametrize("backend", FILE_BACKENDS)
@pytest.mark.parametrize(
    "phase, failing_arguments, message",
    [
        ("compilation", "-c", "Dependency image compilation failed"),
        ("linking", "-shared", "Dependency image linking failed"),
    ],
    ids=["compile", "link"],
)
def test_failing_image_build_reports_the_compiler_output(
    tmp_path: Path, backend: str, phase: str, failing_arguments: str,
    message: str,
) -> None:
    write_answer_project(tmp_path)
    stub_compiler(
        tmp_path,
        'case " $* " in\n'
        f'    *" {failing_arguments} "*) echo "image build diagnostic"; '
        "exit 1;;\n"
        'esac\nexec "@REAL@" "$@"\n',
    )

    failed = run_with_stubs(tmp_path, backend)

    assert failed.returncode != 0, output(failed)
    assert message in output(failed)
    assert "Command: " in output(failed)
    assert "image build diagnostic" in output(failed)

    assert image_directory_entries(tmp_path) == []

    # The failed build leaves nothing that a start with a working compiler
    # would take for an image.
    (tmp_path / "stubs" / IMAGE_COMPILER).unlink()
    recovered = run_with_stubs(tmp_path, backend)
    assert recovered.returncode == 7, output(recovered)


# A link failure of the real linker, with no stub: the dependency calls a
# symbol that nothing defines. The image link fails at build time, not when
# the guest runs, the user sees the symbol, and the failed build leaves
# nothing in the image directory. A later start without the call builds
# the image.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_unresolved_dependency_symbol_fails_the_image_link(
    tmp_path: Path, backend: str,
) -> None:
    write_files(tmp_path, {
        "deps/missing.d": """
            module missing;
            extern(C) int image_missing_dependency();
            int answer(T)() { asm { nop; } return image_missing_dependency(); }
            """,
        "app/root.d": """
            module root;
            import missing;
            int main() { return answer!int(); }
            """,
    })
    log = recording_compiler(tmp_path)

    failed = run_with_stubs(tmp_path, backend, "--no-optimise-image")

    assert failed.returncode == 1, output(failed)
    assert "Dependency image linking failed" in output(failed)
    assert "image_missing_dependency" in output(failed)
    assert image_directory_entries(tmp_path) == []

    write(
        tmp_path / "deps" / "missing.d",
        """
        module missing;
        int answer(T)() { asm { nop; } return 5; }
        """,
    )
    builds = image_builds(log)
    recovered = run_with_stubs(tmp_path, backend, "--no-optimise-image")

    assert recovered.returncode == 5, output(recovered)
    assert image_builds(log) == builds + 1
    entries = [path.name for path in image_directory_entries(tmp_path)]
    assert any(name.endswith(".so") for name in entries), entries
    assert not any(name.startswith("build-") for name in entries), entries


# A runner hook that a dependency installs replaces the default unit test
# runner: the app's failing unittest never runs. CTFE cannot call native code.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_dependency_runner_replaces_the_default_test_runner(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "dub.sdl",
        f'name "{dub_name("repeat-runner-app")}"\ntargetType "library"\n'
        f'dependency "{dub_name("repeat-runner")}" path="../runner"\n',
    )
    write(
        tmp_path / "app" / "source" / "app.d",
        """
        module repeat_runner_app;
        import repeat_runner;
        unittest { assert(false, "custom runner must replace default tests"); }
        """,
    )
    write(
        tmp_path / "runner" / "dub.sdl",
        f'name "{dub_name("repeat-runner")}"\ntargetType "staticLibrary"\n',
    )
    write(
        tmp_path / "runner" / "source" / "repeat_runner.d",
        """
        module repeat_runner;
        import core.runtime: Runtime, UnitTestResult;
        import core.stdc.stdio: puts;
        shared static this() {
            Runtime.extendedModuleUnitTester = () {
                puts("custom runner ran");
                return UnitTestResult(1, 1, false, false);
            };
        }
        """,
    )

    result = run_sb(
        f"--backend={backend}", "--no-optimise-image", str(tmp_path / "app"),
        cwd=tmp_path,
    )

    assert result.returncode == 0, output(result)
    assert guest_lines(result).count("custom runner ran") == 1, output(result)


# A throwable that escapes the runner hook of a dependency ends the program
# with status 1, not with a crash at exit, and the runtime ends as it does
# in compiled D: a thread that the program started is joined and the module
# destructors run. The thread waits for a signal that the runner hook gives
# after the thread has started, just before the throwable escapes, so no time
# decides the result.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_throwable_escaping_a_unittest_runner_ends_the_program_cleanly(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "dub.sdl",
        f'name "{dub_name("escaping-throwable-app")}"\ntargetType "library"\n',
    )
    write(
        tmp_path / "app" / "source" / "escaping_throwable_app.d",
        """
        module escaping_throwable_app;
        import core.runtime: Runtime, UnitTestResult;
        import core.stdc.stdio: puts;
        import core.sync.semaphore: Semaphore;
        import core.thread: Thread;
        shared static this() {
            Runtime.extendedModuleUnitTester = {
                auto started = new Semaphore;
                auto release = new Semaphore;
                new Thread({
                    started.notify;
                    release.wait;
                    puts("guest thread ended");
                }).start;
                started.wait;
                release.notify;
                foreach (module_; ModuleInfo)
                    if (module_ && module_.unitTest
                            && module_.name == "escaping_throwable_app")
                        module_.unitTest()();
                return UnitTestResult(1, 1, false, false);
            };
        }
        shared static ~this() { puts("module destructor ran"); }
        unittest { throw new Exception("escapes the runner"); }
        """,
    )

    result = run_sb(
        f"--backend={backend}", "--no-optimise-image", str(tmp_path / "app"),
        cwd=tmp_path,
    )

    assert result.returncode == 1, output(result)
    assert "escapes the runner" in output(result)
    assert "guest thread ended" in guest_lines(result), output(result)
    assert "module destructor ran" in guest_lines(result), output(result)


def app_using_unused_member(backend: str, expected: int) -> str:
    # CTFE cannot call native code.
    check = "" if backend == "ctfe" else (
        f"if (image_unused_answer() != {expected}) return 1;"
    )
    return f"""
        module image_app;
        import image_middle;
        extern(C) int image_unused_answer();
        int main() {{
            assert(answer() == 42);
            {check}
            return 0;
        }}
        """


# The dependencies of a dependency are built once and reach the image as
# archives: a member that nothing refers to still answers a symbol lookup,
# an edit of the app does not build the dependencies again, an edit of a
# transitive dependency does, and the image does not use the copy of the
# archive that dub leaves in the package directory.
@pytest.mark.parametrize("backend", BACKENDS)
def test_transitive_dub_dependencies_reach_the_image(
    tmp_path: Path, backend: str,
) -> None:
    app_name = dub_name("image-app")
    middle_name = dub_name("image-middle")
    leaf_name = dub_name("image-leaf")
    write(
        tmp_path / "app" / "dub.sdl",
        f"""
        name "{app_name}"
        targetType "library"
        targetName "image-app"
        postBuildCommands "test ! -e reject-build"
        dependency "{middle_name}" path="../middle"
        configuration "unittest" {{
            targetType "executable"
        }}
        """,
    )
    app_source = tmp_path / "app" / "source" / "app.d"
    write(app_source, app_using_unused_member(backend, 73))
    write(
        tmp_path / "middle" / "dub.sdl",
        f"""
        name "{middle_name}"
        targetType "staticLibrary"
        preBuildCommands "test ! -e reject-build"
        dependency "{leaf_name}" path="../leaf archives"
        """,
    )
    write(
        tmp_path / "middle" / "source" / "image_middle.d",
        """
        module image_middle;
        import image_leaf;
        int answer() { return leaf() + 1; }
        """,
    )
    leaf = tmp_path / "leaf archives"
    write(
        leaf / "dub.sdl",
        f'name "{leaf_name}"\ntargetType "staticLibrary"\ntargetName "image-leaf"\n',
    )
    write(
        leaf / "source" / "image_leaf.d",
        "module image_leaf;\nint leaf() { return 41; }\n",
    )
    unused = leaf / "source" / "image_unused.d"
    write(
        unused,
        """
        module image_unused;
        extern(C) int image_unused_answer() { return 73; }
        """,
    )
    # dub keeps the build artifacts of a dependency under DPATH.
    dpath = tmp_path / "dpath"
    start = lambda: run_sb(  # noqa: E731
        f"--backend={backend}", "--no-optimise-image", str(tmp_path / "app"),
        cwd=tmp_path, env={"DPATH": str(dpath)},
    )

    first = start()
    assert first.returncode == 0, output(first)

    # With the build commands of the app and of a dependency rejecting a
    # build, an edit of the app still starts: neither the app nor the
    # archives are built again. The app holds a post-build command: dub
    # runs it only after a build of the app, and Snakebite never runs it.
    write(tmp_path / "app" / "reject-build")
    write(tmp_path / "middle" / "reject-build")
    write(app_source, app_using_unused_member(backend, 73) + "\n")
    edited_app = start()
    assert edited_app.returncode == 0, output(edited_app)
    (tmp_path / "app" / "reject-build").unlink()
    (tmp_path / "middle" / "reject-build").unlink()

    write(
        unused,
        """
        module image_unused;
        extern(C) int image_unused_answer() { return 179; }
        """,
    )
    write(app_source, app_using_unused_member(backend, 179))
    edited_leaf = start()
    assert edited_leaf.returncode == 0, output(edited_leaf)

    # Another compiler's build replaces the copy in the package directory.
    write(leaf / "libimage-leaf.a", "not an archive")
    foreign = start()
    assert foreign.returncode == 0, output(foreign)

    # A missing build artifact is built again. CTFE cannot call native code,
    # so it builds none.
    if backend == "ctfe":
        return
    artifacts = list(dpath.rglob("libimage-leaf.a"))
    assert len(artifacts) == 1, artifacts
    artifacts[0].unlink()
    rebuilt = start()
    assert rebuilt.returncode == 0, output(rebuilt)
    assert artifacts[0].exists()


# The `preGenerateCommands` of a recipe run at each start: a cached
# description of the project does not skip them.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_generation_hook_runs_at_every_start(
    tmp_path: Path, backend: str,
) -> None:
    app = tmp_path / "app"
    write(
        app / "dub.sdl",
        f'name "{dub_name("hook-app")}"\ntargetType "library"\n'
        'preGenerateCommands "echo hook >> hooks.log"\n',
    )
    write(app / "source" / "app.d", "module app;\n")

    for starts in (1, 2, 3):
        result = run_sb(
            f"--backend={backend}", "--no-optimise-image", str(app),
            cwd=tmp_path,
        )
        assert result.returncode == 0, output(result)
        assert (app / "hooks.log").read_text().splitlines() == (
            ["hook"] * starts
        )


# The test runner that dub generates for a library names the modules of
# the package: a module renamed between two starts is run under its new name.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_generated_test_runner_follows_a_module_rename(
    tmp_path: Path, backend: str,
) -> None:
    app = tmp_path / "app"
    write(
        app / "dub.sdl",
        f'name "{dub_name("renamed-app")}"\ntargetType "library"\n',
    )

    def start(module_name: str) -> subprocess.CompletedProcess[str]:
        write(
            app / "source" / "app.d",
            f"""
            module {module_name};
            unittest {{
                import core.stdc.stdio: puts;
                puts("{module_name} unittest ran");
            }}
            """,
        )
        return run_sb(
            f"--backend={backend}", "--no-optimise-image", str(app),
            cwd=tmp_path,
        )

    for module_name in ("original_name", "original_name", "changed_name"):
        result = start(module_name)
        assert result.returncode == 0, output(result)
        assert f"{module_name} unittest ran" in guest_lines(result)
        other = {"original_name", "changed_name"} - {module_name}
        assert not any(name in output(result) for name in other)


# A C file is a root module of a project (`sourceFiles` of a dub recipe, or
# any `.c` file of a bare directory), and D code imports it as it imports a
# D module (ImportC). Each case states the status that the D `main` returns,
# which a compiled program gives as well. `CMOD` in the D source names the C
# module.
class CProject(NamedTuple):
    c_source: str
    d_source: str
    status: int
    dub: bool = False
    extra_c: str | None = None
    extra_d: str | None = None
    backends: tuple[str, ...] = tuple(BACKENDS)


C_PROJECTS: dict[str, CProject] = {
    "functionCalledFromD": CProject(
        r"""
        int add(int a, int b) { return a + b; }
        """,
        r"""
        import CMOD;
        int main() { return add(40, 2); }
        """,
        42,
        dub=True,
    ),
    "vaCopy": CProject(
        r"""
        #include <stdarg.h>
        int twice(int count, ...) {
            va_list first, second;
            va_start(first, count);
            va_copy(second, first);
            int total = 0;
            for (int i = 0; i < count; i++) total += va_arg(first, int);
            for (int i = 0; i < count; i++) total += va_arg(second, int);
            va_end(first);
            va_end(second);
            return total;
        }
        """,
        r"""
        import CMOD;
        int main() { return twice(3, 3, 7, 11); }
        """,
        42,
        backends=tuple(FILE_BACKENDS),
    ),
    "compilerBuiltins": CProject(
        r"""
        int swapped(int x) { return __builtin_bswap32(x); }
        int leading(unsigned x) { return __builtin_clz(x); }
        int expected(int x) { return __builtin_expect(x, 1); }
        """,
        r"""
        import CMOD;
        int main() {
            return swapped(1) == 0x01000000 && leading(1) == 31
                && expected(42) == 42 ? 42 : 1;
        }
        """,
        42,
    ),
    "addressAsIntegerInitialiser": CProject(
        r"""
        int target = 42;
        unsigned long address = (unsigned long) &target;
        unsigned long viaChar = (unsigned long) (char *) &target;
        """,
        r"""
        import CMOD;
        int main() {
            return address == cast(size_t) &target
                && viaChar == address ? *cast(int*) address : 1;
        }
        """,
        42,
        backends=tuple(FILE_BACKENDS),
    ),
    "scalarAndArrayInitialisers": CProject(
        r"""
        int scalar = 5;
        double ratio = 0.5;
        int numbers[4] = {1, 2, 3};
        int inferred[] = {10, 20};
        int local(int x) {
            int a[2] = {x, 3};
            return a[0] + a[1];
        }
        """,
        r"""
        import CMOD;
        int main() {
            const ok = scalar == 5 && ratio == 0.5
                && numbers[0] == 1 && numbers[2] == 3 && numbers[3] == 0
                && inferred.length == 2 && inferred[1] == 20
                && local(4) == 7;
            return ok ? 42 : 1;
        }
        """,
        42,
        backends=tuple(FILE_BACKENDS),
    ),
    "structInitialisers": CProject(
        r"""
        struct Point { int x; int y; };
        struct Line { struct Point from; struct Point to; };
        struct Point origin = {1, 2};
        struct Line line = {{1, 2}, {3, 4}};
        struct Line designated = {.to = {.y = 9}, .from = {.x = 7}};
        int sparse[5] = {[3] = 4, [1] = 2};
        """,
        r"""
        import CMOD;
        int main() {
            const ok = origin.x == 1 && origin.y == 2
                && line.to.x == 3 && line.to.y == 4
                && designated.from.x == 7 && designated.from.y == 0
                && designated.to.x == 0 && designated.to.y == 9
                && sparse[1] == 2 && sparse[3] == 4 && sparse[4] == 0;
            return ok ? 42 : 1;
        }
        """,
        42,
        backends=tuple(FILE_BACKENDS),
    ),
    "stringAndPointerInitialisers": CProject(
        r"""
        const char *greeting = "hello";
        char buffer[8] = "abc";
        int target = 41;
        int *pointer = &target;
        int **pointerToPointer = &pointer;
        int *offset = &target;
        """,
        r"""
        import CMOD;
        int main() {
            *pointer += 1;
            const ok = greeting[0] == 'h' && greeting[4] == 'o'
                && greeting[5] == 0
                && buffer[2] == 'c' && buffer[3] == 0
                && **pointerToPointer == 42 && target == 42
                && offset is pointer;
            return ok ? target : 1;
        }
        """,
        42,
        backends=tuple(FILE_BACKENDS),
    ),
    "staticFunctionAndVariable": CProject(
        r"""
        static int counter = 40;
        static int bump(void) { return ++counter; }
        int twice(void) { bump(); return bump(); }
        """,
        r"""
        import CMOD;
        int main() { return twice(); }
        """,
        42,
        backends=tuple(FILE_BACKENDS),
    ),
    "structByValueAndPointer": CProject(
        r"""
        struct IntAndLong { int a; long b; };
        struct IntAndLong make(int a, long b) {
            struct IntAndLong p = {a, b};
            return p;
        }
        long sum(struct IntAndLong p) { return p.a + p.b; }
        void scale(struct IntAndLong *p, int factor) {
            p->a *= factor;
            p->b *= factor;
        }
        """,
        r"""
        import CMOD;
        int main() {
            auto p = make(3, 4);
            scale(&p, 2);
            return cast(int) (sum(p) + sum(make(10, 18)));
        }
        """,
        42,
    ),
    "enumAndTypedef": CProject(
        r"""
        enum Colour { Red, Green = 10, Blue };
        typedef unsigned char byte_t;
        typedef struct { byte_t lo; byte_t hi; } BytePair;
        enum Colour pick(int i) { return i ? Blue : Green; }
        BytePair pack(byte_t lo, byte_t hi) {
            BytePair p = {lo, hi};
            return p;
        }
        """,
        r"""
        import CMOD;
        int main() {
            const p = pack(20, 11);
            return pick(1) == Blue && pick(0) == Green && Red == 0
                ? p.lo + p.hi + Blue : 1;
        }
        """,
        42,
    ),
    "controlFlow": CProject(
        r"""
        int fall(int x) {
            int r = 0;
            switch (x) {
            case 1: r += 1;
            case 2: r += 2; break;
            case 3: r += 4;
            default: r += 8;
            }
            return r;
        }
        int jump(int n) {
            int i = 0;
            loop:
            if (i >= n) goto done;
            i += 2;
            goto loop;
            done:
            return i;
        }
        int commas(void) {
            int a, b;
            a = (b = 3, b + 4);
            return a;
        }
        int total(void) {
            int values[5] = {1, 2, 3, 4, 5};
            int *p = values;
            int sum = 0;
            for (int i = 0; i < 5; i++) sum += *(p + i);
            for (p = values + 4; p != values; p--) sum += *(p - 1);
            return sum;
        }
        """,
        r"""
        import CMOD;
        int main() {
            const ok = fall(1) == 3 && fall(2) == 2 && fall(3) == 12
                && fall(9) == 8 && jump(5) == 6 && commas() == 7
                && total() == 25;
            return ok ? 42 : 1;
        }
        """,
        42,
    ),
    "compoundLiteral": CProject(
        r"""
        struct Point { int x; int y; };
        int norm1(struct Point p) { return p.x + p.y; }
        int viaLiteral(int a) {
            return norm1((struct Point){a, 2}) + (int[]){1, 2, 3}[2];
        }
        struct Point *global = &(struct Point){40, 2};
        int *array = (int[]){5, 6, 7};
        int viaAddress(void) {
            struct Point *p = &(struct Point){1, 41};
            p->x += 1;
            return p->x + p->y;
        }
        """,
        r"""
        import CMOD;
        int main() {
            return viaLiteral(37) == 42 && global.x + global.y == 42
                && array[2] == 7 && viaAddress() == 43
                ? 42 : 1;
        }
        """,
        42,
        backends=tuple(FILE_BACKENDS),
    ),
    "genericSelection": CProject(
        r"""
        #define KIND(x) _Generic((x), int: 1, double: 2, default: 3)
        int kinds(void) { return KIND(1) * 100 + KIND(1.0) * 10 + KIND('a'); }
        """,
        r"""
        import CMOD;
        int main() { return kinds() == 121 ? 42 : 1; }
        """,
        42,
    ),
    "bitFields": CProject(
        r"""
        struct Flags {
            unsigned a : 3;
            unsigned b : 5;
            int c : 4;
        };
        struct Flags make(void) {
            struct Flags f = {5, 17, -2};
            f.a += 1;
            return f;
        }
        int sizeOfFlags(void) { return sizeof(struct Flags); }
        """,
        r"""
        import CMOD;
        int main() {
            const f = make();
            return f.a == 6 && f.b == 17 && f.c == -2
                && sizeOfFlags() == Flags.sizeof ? 42 : 1;
        }
        """,
        42,
    ),
    "variadicDefinedInC": CProject(
        r"""
        #include <stdarg.h>
        int sum(int count, ...) {
            va_list args;
            va_start(args, count);
            int total = 0;
            for (int i = 0; i < count; i++) total += va_arg(args, int);
            va_end(args);
            return total;
        }
        """,
        r"""
        import CMOD;
        int main() { return sum(3, 10, 12, 20); }
        """,
        42,
        backends=tuple(FILE_BACKENDS),
    ),
    "cCallsPrintf": CProject(
        r"""
        #include <stdio.h>
        int report(int value) { return printf("total %d\n", value); }
        """,
        r"""
        import CMOD;
        int main() { return report(42); }
        """,
        9,
        backends=tuple(FILE_BACKENDS),
    ),
    "systemHeader": CProject(
        r"""
        #include <string.h>
        int length(const char *text) { return (int) strlen(text); }
        """,
        r"""
        import CMOD;
        int main() { return length("abcdefghijklmnopqrstuvwxyz0123456789ABCDEF"); }
        """,
        42,
        backends=tuple(FILE_BACKENDS),
    ),
    "addressOfCFunction": CProject(
        r"""
        int triple(int x) { return 3 * x; }
        """,
        r"""
        import CMOD;
        int main() {
            extern(C) int function(int) pointer = &triple;
            return pointer(14);
        }
        """,
        42,
    ),
    "cCallsBackD": CProject(
        r"""
        extern int fromD(int);
        int viaC(int x) { return fromD(x) + 1; }
        """,
        r"""
        import CMOD;
        extern(C) int fromD(int x) { return x * 2; }
        int main() { return viaC(20); }
        """,
        41,
        backends=tuple(FILE_BACKENDS),
    ),
    "bareDirectoryImportsCModule": CProject(
        r"""
        int add(int a, int b) { return a + b; }
        """,
        r"""
        import CMOD;
        int main() { return add(40, 2); }
        """,
        42,
    ),
    "cFunctionDeclaredInD": CProject(
        r"""
        int add(int a, int b) { return a + b; }
        """,
        r"""
        extern(C) int add(int, int);
        int main() { return add(40, 2); }
        """,
        42,
        dub=True,
        backends=tuple(FILE_BACKENDS),
    ),
    "comparisonsGiveInt": CProject(
        r"""
        int dirty(void) {
            int a[16] = {-1, -1, -1, -1, -1, -1, -1, -1,
                -1, -1, -1, -1, -1, -1, -1, -1};
            return a[0] + a[15];
        }
        int less(int x) { return x < 3; }
        int equal(int x) { return x == 3; }
        int not(int x) { return !x; }
        int both(int x, int y) { return x && y; }
        int either(int x, int y) { return x || y; }
        int pointer(int *p) { return p && *p > 3; }
        """,
        r"""
        import CMOD;
        int main() {
            int three = 3;
            int ok = 1;
            dirty;
            ok &= less(4) == 0;
            dirty;
            ok &= equal(4) == 0;
            dirty;
            ok &= not(5) == 0;
            dirty;
            ok &= both(1, 0) == 0;
            dirty;
            ok &= either(0, 0) == 0;
            dirty;
            ok &= pointer(&three) == 0;
            return ok ? 42 : 1;
        }
        """,
        42,
    ),
    "staticFunctionIsNotALinkedDefinition": CProject(
        r"""
        static int linkedHelper(void) { return 1; }
        int fromStatic(void) { return linkedHelper(); }
        """,
        r"""
        extern(C) int linkedHelper();
        extern(C) int fromStatic();
        int main() { return linkedHelper() * 10 + fromStatic(); }
        """,
        21,
        dub=True,
        extra_c=r"""
        int linkedHelper(void) { return 2; }
        """,
        backends=tuple(FILE_BACKENDS),
    ),
    "declarationWithPragmaMangle": CProject(
        r"""
        int mangledAdd(int a, int b) { return a + b; }
        """,
        r"""
        pragma(mangle, "mangledAdd") extern(C) int sum(int, int);
        int main() { return sum(40, 2); }
        """,
        42,
        dub=True,
        backends=tuple(FILE_BACKENDS),
    ),
    "declarationInCppNamespace": CProject(
        r"""
        int unusedInNamespaceTest(void) { return 0; }
        """,
        r"""
        extern(C++, importcns) int inNamespace(int);
        int main() { return inNamespace(41); }
        """,
        42,
        dub=True,
        extra_d=r"""
        extern(C++, importcns) int inNamespace(int x) { return x + 1; }
        """,
        backends=tuple(FILE_BACKENDS),
    ),
    "declarationInNonRootModule": CProject(
        r"""
        int unusedInNonRootTest(void) { return 0; }
        """,
        r"""
        import core.stdc.stdlib: libcAbs = abs;
        int main() { return libcAbs(-3) - 35; }
        """,
        42,
        dub=True,
        extra_d=r"""
        extern(C) int abs(int x) { return 77; }
        """,
        backends=tuple(FILE_BACKENDS),
    ),
    "externVariableIsTheDefinition": CProject(
        r"""
        int linkedCounter = 3;
        int readCounter(void) { return linkedCounter; }
        """,
        r"""
        extern(C) extern __gshared int linkedCounter;
        extern(C) int readCounter();
        extern(C) int bumpCounter();
        int main() {
            linkedCounter += 9;
            bumpCounter();
            return readCounter();
        }
        """,
        42,
        dub=True,
        extra_c=r"""
        extern int linkedCounter;
        int bumpCounter(void) { linkedCounter += 30; return linkedCounter; }
        """,
        backends=tuple(FILE_BACKENDS),
    ),
    "flexibleArrayMember": CProject(
        r"""
        struct Flexible { int count; int data[]; };
        struct OneElement { int count; int data[1]; };
        int flexible(void) {
            int storage[8] = {0};
            struct Flexible *f = (struct Flexible *) storage;
            struct OneElement *o = (struct OneElement *) storage;
            f->data[3] = 40;
            o->data[4] = 2;
            return f->data[3] + o->data[4];
        }
        """,
        r"""
        import CMOD;
        int main() { return flexible(); }
        """,
        42,
        backends=tuple(FILE_BACKENDS),
    ),
    "builtinAlloca": CProject(
        r"""
        int fill(int count) {
            char *buffer = __builtin_alloca(count);
            buffer[0] = 7;
            return buffer[0];
        }
        """,
        r"""
        import CMOD;
        int main() { return fill(4); }
        """,
        7,
        backends=tuple(FILE_BACKENDS),
    ),
    "compoundLiteralWithCharArray": CProject(
        r"""
        struct Named { int x; char name[8]; };
        struct Named *named = &(struct Named){41, "a"};
        """,
        r"""
        import CMOD;
        int main() { return named.x + (named.name[0] == 'a'); }
        """,
        42,
        backends=tuple(FILE_BACKENDS),
    ),
}


@pytest.mark.parametrize(
    "name, backend",
    [(name, backend) for name, case in C_PROJECTS.items()
     for backend in case.backends],
)
def test_c_module_is_imported_by_d(
    tmp_path: Path, name: str, backend: str,
) -> None:
    case = C_PROJECTS[name]
    module = f"importc_{name.lower()}"
    app = tmp_path / "app"
    source = app / "source" if case.dub else app
    if case.dub:
        write(
            app / "dub.sdl",
            f'''
            name "{dub_name("importc_project")}"
            targetType "library"
            mainSourceFile "source/{module}_app.d"
            sourceFiles "source/{module}.c"
            {f'sourceFiles "source/{module}_extra.c"' if case.extra_c else ""}
            configuration "unittest" {{
                targetType "executable"
            }}
            ''',
        )
    write(source / f"{module}.c", case.c_source)
    if case.extra_c is not None:
        write(source / f"{module}_extra.c", case.extra_c)
    if case.extra_d is not None:
        write(
            source / f"{module}_defs.d",
            f"module {module}_defs;\n{case.extra_d}",
        )
    write(
        source / f"{module}_app.d",
        f"module {module}_app;\n" + case.d_source.replace("CMOD", module),
    )

    result = run_sb(
        f"--backend={backend}", "--no-optimise-image", str(app), cwd=tmp_path,
    )

    assert result.returncode == case.status, output(result)


DUB_DESCRIBE_FIXTURES = Path(__file__).parent / "fixtures" / "dub-describe"


# `bin/ut` runs the dub description cache on these recordings instead of
# starting dub. The recording has to be what dub gives for the project that
# sits next to it.
@pytest.mark.parametrize(
    "fixture",
    sorted(path.name for path in DUB_DESCRIBE_FIXTURES.iterdir() if path.is_dir()),
)
def test_recorded_dub_describe_is_what_dub_gives(
    tmp_path: Path, fixture: str,
) -> None:
    root = tmp_path / fixture
    shutil.copytree(DUB_DESCRIBE_FIXTURES / fixture, root)
    project, *arguments = (root / "describe.cmd").read_text().split()

    described = subprocess.run(
        ["dub", "describe", *arguments], capture_output=True, check=False,
        text=True, timeout=120, cwd=root / project,
    )

    assert described.returncode == 0, output(described)
    recorded = (DUB_DESCRIBE_FIXTURES / fixture / "describe.json").read_text()
    real = json.loads(described.stdout)
    for target in real["targets"]:
        target["cacheArtifactPath"] = "<machine specific>"
    assert real == json.loads(
        recorded.replace("@ROOT@", str(root))
    ), "stale recording: run tests/fixtures/dub-describe/record.sh"


# A new source file, a deleted one and a changed recipe are in the next
# start of a project: what dub finds in the project is not taken from an
# earlier start.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_project_changes_are_in_the_next_start(
    tmp_path: Path, backend: str,
) -> None:
    app = tmp_path / "app"
    recipe = dub_project_recipe("changing")
    write(app / "dub.sdl", recipe)
    write(
        app / "source" / "main.d",
        """
        module main;
        int main() {
            int status = 0;
            static if (__traits(compiles, { import extra; })) status += 1;
            static if (__traits(compiles, { import nested.extra; })) status += 2;
            version (Changed) status += 4;
            return status;
        }
        """,
    )

    def start() -> int:
        result = run_sb(
            f"--backend={backend}", "--no-optimise-image", str(app),
            cwd=tmp_path,
        )
        return result.returncode

    assert start() == 0
    assert start() == 0
    write(app / "source" / "extra.d", "module extra;\n")
    assert start() == 1
    (app / "source" / "extra.d").unlink()
    assert start() == 0
    write(app / "source" / "nested" / "extra.d", "module nested.extra;\n")
    assert start() == 2
    write(app / "dub.sdl", recipe + 'versions "Changed"\n')
    assert start() == 6


# A unittest configuration of a project can name its own main source file,
# source and import directories.
@pytest.mark.parametrize("backend", FILE_BACKENDS)
def test_unittest_configuration_settings_are_loaded(
    tmp_path: Path, backend: str,
) -> None:
    app = tmp_path / "app"
    write(
        app / "dub.sdl",
        f'name "{dub_name("dub-package-settings")}"\n'
        """
        targetType "library"

        configuration "library" {
        }

        configuration "unittest" {
            targetType "executable"
            targetName "ut"
            mainSourceFile "tests/main.d"
            sourcePaths "tests"
            importPaths "tests"
        }
        """,
    )
    write(app / "source" / "package.d", "module dub_package_settings;\n")
    write(
        app / "tests" / "main.d",
        """
        module tests.main;
        int main() { return 3; }
        """,
    )

    result = run_sb(
        f"--backend={backend}", "--no-optimise-image", str(app), cwd=tmp_path,
    )

    assert result.returncode == 3, output(result)


# The pipe orders the two compiles. CTFE cannot call the POSIX functions.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_fork_keeps_compiled_functions_in_both_processes(
    tmp_path: Path, backend: str,
) -> None:
    source = tmp_path / "main.d"
    write(
        source,
        """
        import core.sys.posix.fcntl: open, O_RDONLY;
        import core.sys.posix.sys.wait: waitpid;
        import core.sys.posix.unistd: _exit, close, dup2, fork, pipe, read,
            write;

        int beforeFork(int count) {
            assert(count > 0);
            int sum;
            foreach (i; 0 .. count) sum += i;
            return sum;
        }

        int childHot(int count) {
            assert(count > 0);
            int sum;
            foreach (i; 0 .. count) sum += i * 3;
            return sum;
        }

        int parentHot(int count) {
            assert(count > 0);
            int sum;
            foreach (i; 0 .. count) sum += i * 7;
            return sum;
        }

        int main() {
            assert(beforeFork(300) == 44850);
            int[2] gate;
            assert(pipe(gate) == 0);
            const child = fork();
            assert(child >= 0);
            char ready;
            if (child == 0) {
                close(gate[1]);
                assert(read(gate[0], &ready, 1) == 1);
                close(gate[0]);
                const file = open("/dev/null", O_RDONLY);
                assert(file >= 0);
                foreach (fd; 3 .. 32)
                    assert(dup2(file, fd) == fd);
                assert(childHot(300) == 134550, "child new function");
                assert(beforeFork(300) == 44850, "child inherited function");
                foreach (fd; 3 .. 32)
                    assert(read(fd, &ready, 1) == 0, "child descriptor");
                _exit(0);
            }

            close(gate[0]);
            const firstResult = parentHot(300);
            assert(write(gate[1], &ready, 1) == 1);
            close(gate[1]);
            int status;
            assert(waitpid(child, &status, 0) == child);
            assert(status == 0, "child exit status");
            assert(firstResult == 313950, "parent new function");
            assert(beforeFork(300) == 44850, "parent inherited function");
            assert(parentHot(300) == 313950, "parent new function after child");
            return 0;
        }
        """,
    )
    if backend == "native":
        result = run_native(tmp_path, sources=[source.name])
    else:
        result = run_sb(
            f"--backend={backend}", ".", cwd=tmp_path, timeout_seconds=20,
        )
    assert result.returncode == 0, output(result)


# A class object that the program leaves to the collector does not stop the
# process from ending normally.
@pytest.mark.parametrize("backend", ["native", *BACKENDS])
def test_class_object_left_to_the_collector_at_shutdown(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "probe.d",
        """
        import core.stdc.stdio: puts;
        class Resource {
            ~this() { puts("resource finalized"); }
        }
        void allocate() { auto resource = new Resource; }
        void main() { allocate(); }
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)


# The default test runner calls a module unittest with the context that its
# nested delegate reads. The test runner is part of the process that
# `bin/sb` starts; `bin/ut` runs `main` only.
@pytest.mark.parametrize("backend", ["native", *BACKENDS])
def test_module_unittest_with_a_nested_delegate(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "probe.d",
        """
        unittest {
            int value = 42;
            auto read = () { return value; };
            assert(read() == 42);
        }
        void main() {}
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)


# The import paths of druntime and Phobos come from the configuration file
# of the compiler that built `bin/sb`: the binary the build recorded. A file
# with a compiler's name earlier on `PATH`, and a configuration file beside
# it, are not that compiler. There is no compiled program to compare with.
@pytest.mark.parametrize("backend", BACKENDS)
def test_host_compiler_is_the_recorded_binary(
    tmp_path: Path, backend: str,
) -> None:
    write(tmp_path / "app" / "probe.d", "void main() {}\n")
    decoys = tmp_path / "decoys"
    for name in ("ldc2", "dmd"):
        write(decoys / name, "#!/bin/sh\n")
        (decoys / name).chmod(0o755)
        write(decoys / f"{name}.conf", 'switches = ["-I/nonexistent"];\n')

    result = run_sb(
        f"--backend={backend}", str(tmp_path / "app"), cwd=tmp_path,
        env={"PATH": f"{decoys}:{os.environ['PATH']}"},
    )

    assert result.returncode == 0, output(result)


# `--help` needs no compiler.
def test_help_needs_no_compiler(tmp_path: Path) -> None:
    result = run_sb("--help", cwd=tmp_path, env={"PATH": "/nonexistent"})

    assert result.returncode == 0, output(result)
    assert "Usage" in output(result)


# A call of a compiler intrinsic that no wrapper covers is a native call of
# a symbol that the process does not have, and the run ends naming the
# intrinsic. `bin/sb` is built with LDC, which calls its LLVM intrinsics
# through `ldc.gccbuiltins_x86`. Compiled D has the instruction, so the
# expected values are those of `bin/sb`. CTFE has no source for the
# intrinsic.
@pytest.mark.parametrize("backend", ["interpreter", "bytecode"])
def test_intrinsic_without_a_wrapper_names_itself(
    tmp_path: Path, backend: str,
) -> None:
    write(
        tmp_path / "app" / "probe.d",
        """
        import core.simd;
        import ldc.gccbuiltins_x86: __builtin_ia32_rsqrtps;
        void main(string[] args) {
            if (args.length == 1)
                return;
            float4 a = 1;
            float4 c = __builtin_ia32_rsqrtps(a);
        }
        """,
    )
    arguments = (f"--backend={backend}", str(tmp_path / "app"))

    assert run_sb(*arguments, cwd=tmp_path).returncode == 0
    result = run_sb(*arguments, "--", "call", cwd=tmp_path)

    assert result.returncode != 0
    assert (
        "no host wrapper serves the LDC intrinsic `llvm.x86.sse.rsqrt.ps` "
        "declared by `__builtin_ia32_rsqrtps`"
    ) in output(result)


# The test suite of `unit-threaded` runs its tests on worker threads that
# can still be alive when the run returns. Such a thread must not end the
# process with a fault when the dependency image goes away. The version is
# the one that this project uses (`dub.selections.json`), which dub has
# already fetched. The copy has a name from `dub_name`, so that its dub cache
# record goes when the test ends: the plain name `unit-threaded` fails the
# check of `conftest.py`. The suite deletes `tmp/unit-threaded` below its
# working directory, so the run is in the copy. CTFE cannot start a thread.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_guest_thread_outlives_the_dependency_image(
    tmp_path: Path, backend: str,
) -> None:
    selections = json.loads(Path("dub.selections.json").read_text())
    version = selections["versions"]["unit-threaded"]
    package = (
        Path.home() / ".dub" / "packages" / "unit-threaded" / version
        / "unit-threaded"
    )
    copy = tmp_path / "app"
    shutil.copytree(package, copy)
    for recipe in [*copy.rglob("dub.json"), *copy.rglob("dub.sdl")]:
        recipe.write_text(re.sub(
            r'"unit-threaded(?=[":])', f'"{dub_name("unit-threaded")}',
            recipe.read_text(),
        ))

    result = run_app(tmp_path, backend, timeout_seconds=600)

    assert result.returncode == 0, output(result)


# Each start of a project sees the edits of its source files since the
# start before.
@pytest.mark.parametrize("backend", BACKENDS)
def test_each_start_sees_the_source_edits(tmp_path: Path, backend: str) -> None:
    app = tmp_path / "app"
    write(
        app / "dub.sdl",
        f'name "{dub_name("edited-app")}"\n'
        'configuration "unittest" {\n'
        '    targetType "executable"\n'
        '    mainSourceFile "source/main.d"\n'
        '}\n',
    )
    write(app / "source" / "main.d", "module main; void main() {}\n")

    statuses = []
    for answer in (42, 42, 0):
        write(
            app / "source" / "app.d",
            f"module app; int answer() {{ return {answer}; }} "
            "unittest { assert(answer() == 42); }\n",
        )
        result = run_sb(f"--backend={backend}", str(app), cwd=tmp_path)
        statuses.append(result.returncode)

    assert statuses == [0, 0, 1]


# A guest call of a Phobos template instance that `bin/sb` also has, here
# `dirEntries`, runs the guest code of the instance: the closure that the
# call makes has the layout that the guest reads. The project has no
# dependency, so the only native code for the instance is in `bin/sb`.
# CTFE cannot use files.
@pytest.mark.parametrize("backend", PROGRAM_BACKENDS)
def test_guest_template_instance_that_the_host_also_has(
    tmp_path: Path, backend: str,
) -> None:
    scanned = tmp_path / "scanned"
    write(
        tmp_path / "app" / "app.d",
        f"""
        module app;
        import std.file: dirEntries, mkdirRecurse, rmdirRecurse, write, SpanMode;
        void main() {{
            mkdirRecurse("{scanned}");
            scope(exit) rmdirRecurse("{scanned}");
            write("{scanned}/foo.d", "");
            size_t count;
            foreach (entry; dirEntries("{scanned}", "*.d", SpanMode.depth))
                ++count;
            assert(count == 1, "expected exactly one *.d entry");
        }}
        """,
    )

    result = run_app(tmp_path, backend)

    assert result.returncode == 0, output(result)


# The guest shares the druntime of `bin/sb`, so it reads the GC configuration
# that `bin/sb` set. `--lowmem` puts the memory of the frontend back in the
# GC heap, where the guest sees the AST of a program that imports Phobos,
# tens of megabytes, as used bytes. The expected values are those of
# `bin/sb`: compiled D has its own configuration. CTFE has no source for
# `gc_stats`.
@pytest.mark.parametrize("lowmem", [False, True], ids=["default", "lowmem"])
@pytest.mark.parametrize("backend", ["interpreter", "bytecode"])
def test_guest_reads_the_gc_configuration_of_the_process(
    tmp_path: Path, backend: str, lowmem: bool,
) -> None:
    write(
        tmp_path / "app" / "probe.d",
        """
        import core.gc.config: config;
        import core.memory: GC;
        import std.stdio: writeln;

        void main() {
            enum frontendBytes = 16 << 20;
            version (Lowmem)
                assert(GC.stats.usedSize > frontendBytes);
            else
                assert(GC.stats.usedSize < frontendBytes);
            assert(config.gc == "snakebite");
            assert(config.cleanup == "none");
            assert(config.heapSizeFactor == 4);
        }
        """,
    )
    flags = ["--lowmem", "--version=Lowmem"] if lowmem else []

    result = run_sb(
        f"--backend={backend}", *flags, str(tmp_path / "app"), cwd=tmp_path,
    )

    assert result.returncode == 0, output(result)


# A library project that the default test runner of druntime, or a runner
# that the project installs, tests. `status` and the lines in `present` are
# what the test program that dub builds from the same project gives. The
# lines in `absent` are not in the output of `bin/sb`: it does not run a
# `main` of the library.
class StartupCase(NamedTuple):
    # The file name and the text of each source file.
    sources: dict[str, str]
    status: int
    present: tuple[str, ...]
    absent: tuple[str, ...]
    arguments: tuple[str, ...] = ()
    # CTFE cannot read a static variable that changes at run time: a counter
    # of the module constructors, or the test runner hook of druntime.
    # `native` is missing where the expected value is a fact of `bin/sb`
    # that compiled D does not have, or where the case passes arguments.
    backends: tuple[str, ...] = ("native", *BACKENDS)


NO_MAIN = ("All unit tests have been run successfully.",)

STARTUP_CASES: dict[str, StartupCase] = {
    "module_constructors_run_once": StartupCase(
        {"probe.d": """
        module probe;
        __gshared int sharedCalls;
        int threadCalls;
        shared static this() {
            ++sharedCalls;
        }
        static this() {
            assert(sharedCalls == 1);
            ++threadCalls;
        }
        unittest {
            assert(sharedCalls == 1);
            assert(threadCalls == 1);
        }
        """},
        0, ("1 modules passed unittests",), (),
        backends=("native", "interpreter", "bytecode"),
    ),
    "template_mixin_tests_run": StartupCase(
        {"probe.d": """
        module probe;
        mixin template Tests() {
            unittest { assert(false, "mixin unittest ran"); }
        }
        mixin Tests!();
        """},
        1, ("mixin unittest ran", "1/1 modules FAILED unittests"), NO_MAIN,
    ),
    # `Nullable` declares unittests inside the template. DMD only parses
    # those in a root module; a Phobos instance carries empty placeholders
    # that compiled D never runs.
    "phobos_template_instance_tests_do_not_run": StartupCase(
        {"probe.d": """
        module probe;
        import std.typecons: Nullable;
        struct Probe { int value; }
        unittest { Nullable!Probe maybe; assert(maybe.isNull); }
        """},
        0, ("1 modules passed unittests",), NO_MAIN,
    ),
    "default_test_runner": StartupCase(
        {"probe.d": """
        module probe;
        unittest { assert(2 + 2 == 4); }
        """},
        0, ("1 modules passed unittests",), NO_MAIN,
    ),
    "default_runner_continues_after_a_failed_module": StartupCase(
        {"probe.d": """
        module probe;
        unittest { assert(false, "first module failed"); }
        """, "second.d": """
        module second;
        unittest { assert(false, "second module failed"); }
        """},
        1, ("first module failed", "second module failed",
            "2/2 modules FAILED unittests"), NO_MAIN,
    ),
    # The runner closes the streams of the program, and `bin/sb` still
    # writes its timing report. Compiled D writes no such report.
    "runner_output_does_not_hide_the_timing_report": StartupCase(
        {"probe.d": """
        module probe;
        import core.runtime: Runtime, UnitTestResult;
        import std.stdio: File, stdout, stderr;
        shared static this() {
            Runtime.extendedModuleUnitTester = () {
                stdout = File("/dev/null", "w");
                stderr = File("/dev/null", "w");
                return UnitTestResult(1, 1, false, false);
            };
        }
        """},
        0, ("frontend time:", "backend latency:"), (),
        backends=("interpreter", "bytecode"),
    ),
    # `bin/sb` passes the arguments after `--`; the native arm passes none.
    "extended_test_runner_gets_the_arguments": StartupCase(
        {"probe.d": """
        module probe;
        import core.runtime: Runtime, UnitTestResult;
        import std.stdio: writeln;
        shared static this() {
            Runtime.extendedModuleUnitTester = () {
                assert(Runtime.args[1 .. $] == ["-d", "selected test"]);
                writeln("custom runner called");
                return UnitTestResult(1, 1, false, false);
            };
        }
        unittest { assert(false, "custom runner must select tests"); }
        """},
        0, ("custom runner called",), NO_MAIN,
        arguments=("-d", "selected test"),
        backends=("interpreter", "bytecode"),
    ),
    "failed_extended_test_runner_gives_status_1": StartupCase(
        {"probe.d": """
        module probe;
        import core.runtime: Runtime, UnitTestResult;
        shared static this() {
            Runtime.extendedModuleUnitTester = () {
                return UnitTestResult(2, 1, true, true);
            };
        }
        """},
        1, ("1/2 modules FAILED unittests",), NO_MAIN,
        backends=("native", "interpreter", "bytecode"),
    ),
}


def startup_cases() -> list[tuple[str, str]]:
    return [
        (name, backend)
        for name, case in STARTUP_CASES.items()
        for backend in case.backends
    ]


@pytest.mark.parametrize(
    "name, backend", startup_cases(),
    ids=[f"{name}-{backend}" for name, backend in startup_cases()],
)
def test_test_runner_of_a_library(
    tmp_path: Path, name: str, backend: str,
) -> None:
    case = STARTUP_CASES[name]
    app = tmp_path / "app"
    write(
        app / "dub.sdl",
        f'name "{dub_name("startup-probe")}"\ntargetType "library"\n'
        'configuration "unittest" {\n}\n',
    )
    for file_name, source in case.sources.items():
        write(app / "source" / file_name, source)

    if backend == "native":
        result = run_native_app(tmp_path)
    else:
        result = run_sb(
            f"--backend={backend}", str(app), "--", *case.arguments,
            cwd=tmp_path,
        )

    if backend == "native":
        # `dub test` gives its own status when the program fails.
        assert (result.returncode != 0) == (case.status != 0), output(result)
    else:
        assert result.returncode == case.status, output(result)
    for line in case.present:
        assert line in output(result)
    if backend != "native":
        for line in case.absent:
            assert line not in output(result)


# A dub project with its own `main` and a dependency whose constructor prints,
# so that the output says when the dependency starts. The fused frontend does
# not compile the `main` that dub writes for a library.
class ProjectWithDependency:
    ROOT = """
        module prog;
        import core.stdc.stdio: printf;
        import dep;
        unittest { printf("test %d\\n", answer); }
        void main() { }
        """
    # What the program prints when it is valid.
    LINES = ["dependency starts", "test 42"]

    def __init__(self, directory: Path, frontend: str) -> None:
        self.frontend = frontend
        self.app = directory / "app"
        self.root = self.app / "source" / "prog.d"
        self.dependency = directory / "dep" / "source" / "dep.d"
        recipe = f'name "{dub_name("image-app")}"\n' \
            f'dependency "{dub_name("image-dep")}" path="../dep"\n' \
            'targetType "executable"\n' \
            'configuration "unittest" {\n' \
            '  mainSourceFile "source/prog.d"\n}\n'
        write(self.app / "dub.sdl", recipe)
        write(directory / "dep" / "dub.sdl",
              f'name "{dub_name("image-dep")}"\ntargetType "library"\n')
        write(self.dependency, """
            module dep;
            import core.stdc.stdio: puts;
            shared static this() { puts("dependency starts"); }
            int answer() {
                version (Other)
                    return 60;
                else
                    return 42;
            }
            """)
        write(self.root, self.ROOT)

    def run(
        self, frontend: str | None = None,
    ) -> subprocess.CompletedProcess[str]:
        return run_sb(
            f"--frontend={frontend or self.frontend}", "--no-optimise-image",
            ".", cwd=self.app)

    def assert_prints(
        self, lines: list[str], frontend: str | None = None,
    ) -> None:
        result = self.run(frontend)
        assert result.returncode == 0, output(result)
        assert guest_lines(result) == lines, output(result)

    def replace(self, path: Path, old: str, new: str) -> None:
        text = path.read_text()
        assert old in text
        path.write_text(text.replace(old, new))

    def assert_native_prints(self, lines: list[str]) -> None:
        native = subprocess.run(
            ["dub", "test", "--compiler=ldc2", "-q"],
            capture_output=True, check=False, text=True, timeout=300,
            cwd=self.app)
        assert native.returncode == 0, output(native)
        assert native.stdout.splitlines() == lines

    # The image files, each with what tells a new build of it from the old one.
    def images(self) -> dict[str, int]:
        return {str(path): path.stat().st_ino
                for path in self.app.glob(".snakebite/*/images/*.so")}


# The suffix qualifies the context, and an outer qualifier applies to the
# delegate itself. Both use the native layout of a context and a function.
@pytest.mark.parametrize("frontend", ["dmd", "fused"])
def test_delegate_type_qualifiers_and_layout(
    tmp_path: Path, frontend: str,
) -> None:
    write(tmp_path / "app.d", """
        module app;

        alias Plain = int delegate();
        alias ConstContext = int delegate() const;
        alias ConstDelegate = const(Plain);
        alias SharedDelegate = shared(const(Plain));
        alias SharedContext = shared(const(ConstContext));
        alias NamedConstContext = const(ConstContext);
        alias SharedNamedContext = shared(NamedConstContext);
        alias RefReturn = ref int delegate();
        alias RefReturnOfDelegate = ref int delegate() delegate();
        alias RefReturnInArray = ref int delegate()[];

        struct Fields {
            byte before;
            int delegate() const callback;
            byte after;
        }

        static assert(is(Plain == delegate));
        static assert(!is(Plain == function));
        static assert(!is(ConstContext == ConstDelegate));
        static assert(!is(ConstContext == const));
        static assert(is(ConstDelegate == const));
        static assert(is(ConstContext : Plain));
        static assert(!is(Plain : ConstContext));
        static assert(is(ConstDelegate : Plain));
        static assert(is(Plain : ConstDelegate));
        static assert(is(Plain* : ConstDelegate*));
        static assert(!is(ConstDelegate* : Plain*));
        static assert(!is(SharedDelegate == SharedContext));
        static assert(!is(ConstDelegate : SharedContext));
        static assert(is(ConstDelegate : SharedDelegate));
        static assert(is(SharedNamedContext == SharedDelegate));
        static assert(ConstContext.mangleof == "DxFZi");
        static assert(ConstDelegate.mangleof == "xDFZi");
        static assert(RefReturn.mangleof == "DFNcZi");
        static assert(RefReturnOfDelegate.mangleof == "DFNcZDFZi");
        static assert(RefReturnInArray.mangleof == "ADFNcZi");
        static assert(Fields.callback.offsetof == (void*).sizeof);
        static assert(Fields.after.offsetof == 3 * (void*).sizeof);

        void main() {}
        """)

    result = run_sb(f"--frontend={frontend}", ".", cwd=tmp_path)

    assert result.returncode == 0, output(result)


# A conversion to a const delegate inside a pointer or slice can qualify
# the context of its function. Its attributes must still match.
@pytest.mark.parametrize("frontend", ["dmd", "fused"])
def test_delegate_type_in_pointer_and_slice(
    tmp_path: Path, frontend: str,
) -> None:
    write(tmp_path / "app.d", """
        module app;

        alias Plain = int delegate();
        alias ConstContext = int delegate() const;
        alias ConstDelegate = const(ConstContext);
        alias Pure = int delegate() pure;

        static assert(is(Plain[] : ConstDelegate[]));
        static assert(is(Plain* : ConstDelegate*));
        static assert(!is(Plain* : ConstContext*));
        static assert(!is(Pure[] : ConstDelegate[]));
        static assert(!is(Pure* : ConstDelegate*));

        void main() {}
        """)

    result = run_sb(f"--frontend={frontend}", ".", cwd=tmp_path)

    assert result.returncode == 0, output(result)


# An associative array takes outer qualifiers off its key. The first key type
# still determines the context qualifier when the const types share a mangling.
@pytest.mark.parametrize("frontend", ["dmd", "fused"])
@pytest.mark.parametrize("first_context", ["Plain", "ConstContext"])
def test_delegate_type_as_associative_array_key(
    tmp_path: Path, frontend: str, first_context: str,
) -> None:
    mangling = "HDFZii" if first_context == "Plain" else "HDxFZii"
    write(tmp_path / "app.d", f"""
        module app;

        alias Plain = int delegate();
        alias ConstContext = int delegate() const;
        alias First = int[{first_context}];
        alias ImmutableContext = int delegate() immutable;

        static assert(is(First == int[Plain]));
        static assert(is(First == int[ConstContext]));
        static assert(is(First == int[immutable(ConstContext)]));
        static assert(is(First == int[shared(ConstContext)]));
        static assert(!is(First == int[const(ImmutableContext)]));
        static assert(First.mangleof == "{mangling}");

        void main() {{}}
        """)

    result = run_sb(f"--frontend={frontend}", ".", cwd=tmp_path)

    assert result.returncode == 0, output(result)


# The two types have the same mangling. The first declaration determines
# whether the common type retains the context qualifier.
@pytest.mark.parametrize("frontend", ["dmd", "fused"])
@pytest.mark.parametrize("const_context_first", [False, True])
@pytest.mark.parametrize("reverse_use", [False, True])
def test_delegate_type_keeps_first_signature(
    tmp_path: Path, frontend: str, const_context_first: bool, reverse_use: bool,
) -> None:
    aliases = [
        "alias R = const(Plain);",
        "alias S = const(ConstContext);",
    ]
    if const_context_first:
        aliases.reverse()
    first, second = ("S", "R") if reverse_use else ("R", "S")
    declarations = "\n".join(aliases)
    write(tmp_path / "app.d", f"""
        module app;

        alias Plain = int delegate();
        alias ConstContext = int delegate() const;
        {declarations}

        int main() {{
            return 10 + 2 * is({first} : ConstContext)
                + 4 * is({second} : ConstContext)
                + is({first} == {second});
        }}
        """)

    result = run_sb(f"--frontend={frontend}", ".", cwd=tmp_path)

    assert result.returncode == (17 if const_context_first else 11), (
        output(result)
    )


# Looking up the alias in the import can read its type before the root alias.
# DMD reads the root alias first, so the result must never be 11.
def test_delegate_type_reports_unknown_import_order(tmp_path: Path) -> None:
    write(tmp_path / "lib" / "defs.d", """
        module defs;

        alias ConstContext = int delegate() const;
        alias ConstDelegate = const(ConstContext);
        """)
    write(tmp_path / "app" / "app.d", """
        module app;

        import defs;
        alias Pick = defs.ConstDelegate;
        alias Plain = const(int delegate());

        int main() { return 10 + is(Plain : defs.ConstContext); }
        """)

    args = ("-I", "lib", "app")
    dmd = run_sb("--frontend=dmd", *args, cwd=tmp_path)
    assert dmd.returncode == 10, output(dmd)

    fused = run_sb("--frontend=fused", *args, cwd=tmp_path)
    assert fused.returncode == 1, output(fused)
    assert "the order of a qualified delegate type in an imported module" in (
        fused.stderr
    )


# Each frontend runs the program with the image that it needs, after no run
# with the other frontend: at the first run, and after an edit of the root
# module, of the dependency or of a compiler option of the dependency.
@pytest.mark.parametrize("frontend", ["dmd", "fused"])
def test_edit_of_a_project_with_a_dependency_runs(
    tmp_path: Path, frontend: str,
) -> None:
    project = ProjectWithDependency(tmp_path, frontend)
    project.assert_prints(project.LINES)
    project.assert_prints(project.LINES)

    touch(project.root)
    project.assert_prints(project.LINES)

    project.replace(project.root, "answer)", "answer + 1)")
    project.assert_prints(["dependency starts", "test 43"])

    project.replace(project.dependency, "42", "50")
    project.assert_prints(["dependency starts", "test 51"])

    recipe = tmp_path / "dep" / "dub.sdl"
    recipe.write_text(recipe.read_text() + 'versions "Other"\n')
    project.assert_prints(["dependency starts", "test 61"])


# A project has one image, whichever frontends run it: the second frontend uses
# the one that the first made, and an edit gives neither a stale image.
@pytest.mark.parametrize(
    "frontends", [("dmd", "fused"), ("fused", "dmd")], ids="-".join)
def test_frontends_share_the_image(
    tmp_path: Path, frontends: tuple[str, str],
) -> None:
    first, second = frontends
    project = ProjectWithDependency(tmp_path, first)
    images = project.images()

    def assert_run(lines: list[str], builds: int) -> None:
        nonlocal images
        project.assert_prints(lines, frontend=first)
        after_first = project.images()
        assert len(after_first.items() - images.items()) == builds
        project.assert_prints(lines, frontend=second)
        images = project.images()
        assert images == after_first

    assert_run(project.LINES, builds=1)

    project.replace(project.root, "answer)", "answer + 1)")
    assert_run(["dependency starts", "test 43"], builds=0)

    project.replace(project.dependency, "42", "50")
    assert_run(["dependency starts", "test 51"], builds=1)

    project.replace(project.dependency, "50", "42")
    project.assert_prints(["dependency starts", "test 43"], frontend=second)
    images = project.images()
    assert_run(["dependency starts", "test 43"], builds=0)

    project.replace(project.root, "void main() { }",
                    "extern(C) int main() { return 0; }")
    assert_run([], builds=1)


# A computer that stops can leave a file with no data or with zeros. The project
# then runs as if the file was not there.
@pytest.mark.parametrize("frontend", ["dmd", "fused"])
@pytest.mark.parametrize("pattern", ["*.json", "*.so", "*"])
@pytest.mark.parametrize("contents", [b"", b"\0\0"])
def test_broken_image_files_are_made_again(
    tmp_path: Path, frontend: str, pattern: str, contents: bytes,
) -> None:
    project = ProjectWithDependency(tmp_path, frontend)
    project.assert_prints(project.LINES)
    files = list(project.app.glob(f".snakebite/*/images/{pattern}"))
    assert files
    for path in files:
        path.write_bytes(contents)
    project.assert_prints(project.LINES)
    project.assert_prints(project.LINES)


# A C `main` does not start the D runtime, so no constructor of a dependency
# runs, as in the native binary. An edit to it and an edit back need another
# image each.
@pytest.mark.parametrize("frontend", ["dmd", "fused"])
def test_edit_of_main_decides_if_a_dependency_starts(
    tmp_path: Path, frontend: str,
) -> None:
    project = ProjectWithDependency(tmp_path, frontend)
    project.assert_prints(project.LINES)

    main = "void main() { }"
    c_main = 'extern(C) int main() { printf("main %d\\n", answer); return 0; }'
    project.replace(project.root, main, c_main)
    project.assert_prints(["main 42"])

    project.replace(project.root, c_main, main)
    project.assert_prints(project.LINES)


# A C `main` can start the D runtime itself, and the constructors of the
# dependencies then run.
@pytest.mark.parametrize("frontend", ["dmd", "fused"])
def test_c_main_that_starts_the_runtime_starts_a_dependency(
    tmp_path: Path, frontend: str,
) -> None:
    project = ProjectWithDependency(tmp_path, frontend)
    project.replace(project.root, "void main() { }", """
        extern(C) int rt_init();
        extern(C) int rt_term();
        extern(C) int main() {
            printf("main\\n");
            rt_init();
            printf("started\\n");
            rt_term();
            return 0;
        }
        """)
    project.assert_prints(["main", "dependency starts", "started"])


# A compiler prints the errors of a program that is not valid and runs nothing
# of it, so no constructor of a dependency runs. That is so with an image that
# is ready, with one that an edit of the dependency made stale, and with none.
@pytest.mark.parametrize("image", ["none", "ready", "stale"])
@pytest.mark.parametrize("frontend", ["dmd", "fused"])
def test_invalid_project_starts_no_dependency(
    tmp_path: Path, frontend: str, image: str,
) -> None:
    project = ProjectWithDependency(tmp_path, frontend)
    if image != "none":
        project.assert_prints(project.LINES)
    if image == "stale":
        project.replace(project.dependency, "42", "50")
    project.replace(project.root, "answer)", "missing)")

    result = project.run()

    assert result.returncode == 1, output(result)
    assert "undefined identifier `missing`" in result.stderr
    assert "dependency starts" not in output(result)


# The body of a dependency does not decide if the program is valid: a compiler
# reports the errors of the program itself first.
@pytest.mark.parametrize("frontend", ["dmd", "fused"])
def test_invalid_project_reports_its_errors_before_those_of_a_dependency(
    tmp_path: Path, frontend: str,
) -> None:
    project = ProjectWithDependency(tmp_path, frontend)
    project.assert_prints(project.LINES)
    project.replace(project.dependency, "return 42", 'return "a"')
    project.replace(project.root, "answer)", "missing)")

    result = project.run()

    assert result.returncode == 1, output(result)
    assert "undefined identifier `missing`" in result.stderr
    assert "Dub dependency build failed" not in output(result)


# No backend executes inline assembler, so the image holds the instance. The
# fused frontend does not have `asm` and says so before anything runs.
def test_dependency_template_with_inline_assembler(tmp_path: Path) -> None:
    project = ProjectWithDependency(tmp_path, "dmd")
    project.assert_prints(project.LINES)
    project.dependency.write_text(project.dependency.read_text()
        + "T plusOne(T)(T value) { asm { nop; } return value + 1; }\n")
    project.replace(project.root, "answer)", "plusOne(answer))")

    fused = project.run(frontend="fused")
    assert fused.returncode == 1, output(fused)
    assert "not implemented: `asm` in a function" in fused.stderr
    assert "dependency starts" not in output(fused)

    project.assert_prints(["dependency starts", "test 43"])


# The list of the instances that the image holds depends on each module that
# the program imports, also on one that is no part of a dub package. The root
# modules do not change here.
def test_edit_of_an_imported_file_gives_another_image(tmp_path: Path) -> None:
    project = ProjectWithDependency(tmp_path, "dmd")
    helper = tmp_path / "imports" / "helper.d"
    write(helper, "module helper;\nT next(T)(T value) { return value + 1; }\n")
    recipe = project.app / "dub.sdl"
    recipe.write_text(
        'importPaths "source" "../imports"\n' + recipe.read_text())
    project.replace(project.root, "import dep;", "import dep;\nimport helper;")
    project.replace(project.root, "answer)", "next(answer))")
    project.assert_prints(["dependency starts", "test 43"])

    project.replace(helper, "return value + 1", "asm { nop; } return value + 2")
    project.assert_prints(["dependency starts", "test 44"])


# The text that `import(...)` reads decides the code of an instance, and also
# which instances the image holds. No D source changes here.
def test_edit_of_an_imported_text_gives_another_image(tmp_path: Path) -> None:
    project = ProjectWithDependency(tmp_path, "dmd")
    texts = tmp_path / "texts"
    write(texts / "number.txt", "3")
    write(texts / "code.txt", "answer")
    recipe = project.app / "dub.sdl"
    recipe.write_text('stringImportPaths "../texts"\n' + recipe.read_text())
    dependency_recipe = tmp_path / "dep" / "dub.sdl"
    dependency_recipe.write_text(
        dependency_recipe.read_text() + 'stringImportPaths "../texts"\n')
    project.dependency.write_text(project.dependency.read_text() + """
        T number(T)() { asm { nop; } return mixin(import("number.txt")); }
        T plusOne(T)(T value) { asm { nop; } return value + 1; }
        """)
    project.replace(project.root, 'printf("test %d\\n", answer);',
                    'printf("%d %d\\n", number!int, '
                    'mixin(import("code.txt")));')
    project.assert_prints(["dependency starts", "3 42"])

    write(texts / "number.txt", "5")
    project.assert_prints(["dependency starts", "5 42"])

    write(texts / "code.txt", "plusOne(answer)")
    project.assert_prints(["dependency starts", "5 43"])


# A dependency can define a symbol that a library of the process defines too.
# The code of the program then uses the one of the dependency, as with a linker:
# in a call, for a variable, and through a pointer to each.
@pytest.mark.parametrize("runner", ["native", "dmd", "fused"])
def test_symbol_of_a_dependency_goes_before_one_of_the_process(
    tmp_path: Path, runner: str,
) -> None:
    project = ProjectWithDependency(tmp_path, "fused")
    project.dependency.write_text(project.dependency.read_text() + """
        extern(C) __gshared int opterr = 77;
        extern(C) int getppid() { return 78; }
        """)
    project.root.write_text("""
        module prog;
        import core.stdc.stdio: printf;
        import dep;
        extern(C) extern __gshared int opterr;
        extern(C) int getppid();
        int atCompileTime() { int[2] a; a[1] = 2; return a[1]; }
        enum constant = atCompileTime;
        unittest {
            int* error = &opterr;
            auto call = &getppid;
            printf("%d %d %d %d %d\\n",
                opterr, *error, getppid(), call(), constant);
        }
        void main() { }
        """)
    lines = ["dependency starts", "77 77 78 78 2"]
    if runner == "native":
        project.assert_native_prints(lines)
    else:
        project.assert_prints(lines, frontend=runner)


# Native code calls a function of the program through a pointer that the
# program stored in data of a dependency, as a variable or in a struct, or gave
# it in a call. The program calls it through the same pointer.
@pytest.mark.parametrize("runner", ["native", "dmd", "fused"])
def test_dependency_calls_a_stored_function_of_the_program(
    tmp_path: Path, runner: str,
) -> None:
    project = ProjectWithDependency(tmp_path, "fused")
    project.dependency.write_text(project.dependency.read_text() + """
        alias Callback = void function(int*);
        struct Hooks { int unused; Callback callback; }
        __gshared Callback stored;
        void callStored(int* value) { stored(value); }
        void callHook(Hooks* hooks, int* value) { hooks.callback(value); }
        void callGiven(Callback callback, int* value) { callback(value); }
        """)
    project.root.write_text("""
        module prog;
        import core.stdc.stdio: printf;
        import dep;
        void addFive(int* value) { *value += 5; }
        unittest {
            int value = 1;
            stored = &addFive;
            callStored(&value);
            printf("%d\\n", value);
            Hooks hooks;
            hooks.callback = &addFive;
            callHook(&hooks, &value);
            printf("%d\\n", value);
            callGiven(&addFive, &value);
            printf("%d\\n", value);
            stored(&value);
            printf("%d %d\\n", value, stored is &addFive);
        }
        void main() { }
        """)
    lines = ["dependency starts", "6", "11", "16", "21 1"]
    if runner == "native":
        project.assert_native_prints(lines)
    else:
        project.assert_prints(lines, frontend=runner)


@pytest.mark.parametrize(
    "members,expected,context",
    [
        ("@(size.sizeof) int value; static if (true) long size;", 4, "main"),
        ("long size; @(size.sizeof) int value;", 8, "main"),
        ("static if (true) { @(size.sizeof) int value; long size; }", 8, "main"),
        ("@(size.sizeof) int value; static if (true) long size;", 4, "with_test"),
        ("@(size.sizeof) int value; static if (true) long size;", 4, "in_test"),
    ],
)
def test_attribute_uses_the_name_visible_at_its_declaration(
    tmp_path: Path, members: str, expected: int, context: str,
) -> None:
    declaration = f"struct S {{ {members} }}"
    attribute = "__traits(getAttributes, S.value)[0]"
    if context == "in_test":
        use = f"unittest {{ {declaration} assert({attribute} == {expected}); }}"
        program = f"int size;\n{use}\nvoid main() {{}}\n"
        status = 0
    else:
        main = f"int main() {{ {declaration} return {attribute}; }}"
        program = f"int size;\n{main}\n"
        if context == "with_test":
            program += "unittest {}\n"
        status = expected
    write(tmp_path / "app" / "app.d", program)
    for frontend in ("dmd", "fused"):
        args = (f"--frontend={frontend}", "app")
        if context == "with_test":
            tests = run_sb(*args, cwd=tmp_path)
            assert tests.returncode == 0, output(tests)
            args += ("--", "--DRT-testmode=run-main")
        result = run_sb(*args, cwd=tmp_path)
        assert result.returncode == status, output(result)


def test_conditional_field_does_not_hide_a_template_argument_early(
    tmp_path: Path,
) -> None:
    write(tmp_path / "app" / "app.d", """
struct S(int size) {
    @(size.sizeof) int value;
    enum earlier = size.sizeof;
    static if (true) long size;
}
int main() {
    static assert(S!1.earlier == int.sizeof);
    return __traits(getAttributes, S!1.value)[0];
}
""")
    for frontend in ("dmd", "fused"):
        result = run_sb(f"--frontend={frontend}", "app", cwd=tmp_path)
        assert result.returncode == 4, output(result)


# The saved check (ADR-0023) on pairs of a program and an edit of it. The first
# run makes the record. After the edit, the fused frontend must do what the dmd
# frontend does, or stop at a construct that it does not have in a program that
# dmd accepts.
#
# A pair that is a hit also needs no run of dmd. dmd writes a new record when it
# accepts a program, so the same record file shows that dmd did not run.
#
# `sb` writes no record when a file of the program changed less than one tick of
# the clock of the file system before `sb` started. The time from a write to
# the start of the process is longer than that here. A test with a write in a
# process that already runs must wait for the next tick.
@dataclass(frozen=True)
class EditPair:
    app: str
    old: str
    new: str
    library: dict[str, str] = field(default_factory=dict)
    # In the output of a program that dmd rejects after the edit.
    error: str = ""
    is_hit: bool = False


# What a program of a pair ends with: the bodies before it are the edited ones.
MAIN = "\nint main() { return 0; }\n"

# Each of `f` and `g` needs the type of the other one, so the type of `f` is
# known only when dmd starts at `g`.
MUTUAL_TYPES = """
auto f()() { return g(); }
auto g()() { if (false) return 1; return f(); }
"""

# Which of the two modules has its name depends on the one that dmd starts at.
CYCLE = {
    "ca.d": "module ca;\nimport cb;\n"
    "static if (!__traits(compiles, cb.yy)) enum xx = 1;\n",
    "cb.d": "module cb;\nimport ca;\n"
    "static if (!__traits(compiles, ca.xx)) enum yy = 1;\n",
    "o.d": "module o;\nimport ca;\n"
    'static assert(!__traits(compiles, ca.xx), "ca has xx");\n',
}

CYCLE_WITH_ERROR = {
    "ca.d": CYCLE["ca.d"],
    "cb.d": CYCLE["cb.d"]
    + 'static assert(!__traits(compiles, yy), "cb has yy");\n',
    "t.d": "module t;\n"
    "int viaCa()() { import ca; return 1; }\n"
    "int viaCb()() { import cb; return 1; }\n",
}

SMALL_LIBRARY = {
    "lib.d": "module lib;\nT twice(T)(T x) { return 2 * x; }\n",
    "other.d": "module other;\nint one()() { return 1; }\n",
    "bad.d": 'module bad;\nint ok;\nint x = "s";\n',
    "viabad.d": "module viabad;\nint viaBad()() { import bad; return 1; }\n",
}

# A function of the library with an error in its body, which gives the type of
# the result. dmd reads the body only when something names the function, and it
# reports the error also when that is in a test for errors.
BAD_BODIES = {
    "inferred.d": """module inferred;
auto bad() { return noSuchName; }
auto callsBad() { return bad(); }
auto callsBadInTemplate()() { return bad(); }
auto importsBad() { import bad; return 1; }
struct S { auto front() { return noSuchName; } }
enum isRange(R) = is(typeof(R.init.front));
enum always(alias a) = true;
int ifValid()() if (is(typeof(bad()))) { return 1; }
""",
    "bad.d": 'module bad;\nint ok;\nint x = "s";\n',
}

USES_OF_BAD_BODIES = {
    "type_of_a_call": "static assert(!is(typeof(bad())));",
    "compiled_call": "static assert(!__traits(compiles, bad()));",
    "address": "static assert(!__traits(compiles, &bad));",
    "run_time_assert": "assert(is(typeof(bad())));",
    "constraint": "static assert(!__traits(compiles, ifValid()));",
    "method": "static assert(!isRange!S);",
    "function_that_calls_it": "static assert(!is(typeof(callsBad())));",
    "template_that_calls_it":
        "static assert(!is(typeof(callsBadInTemplate())));",
    "template_argument": "static assert(always!bad);",
    "late_module": "static assert(__traits(isStaticFunction, importsBad));",
} | {
    trait: f"enum x = __traits({trait}, bad);"
    for trait in (
        "identifier", "isArithmetic", "isDisabled", "isRef",
        "isStaticFunction", "isTemplate", "isVirtualMethod",
    )
} | {
    "getAttributes": "alias x = __traits(getAttributes, bad);",
    "isSame": "enum x = __traits(isSame, bad, bad);",
}

SMALL_APP = """module app;
import lib;
enum tag = 1;
struct S {
    int value;
    // in S
}
struct C(T) {
    T value;
    // in C
}
unittest {
    assert(twice(2) == 4);
    // in the first test
}
// at module level
int main() { return 0; }
"""

TWO_LATE_LOADS = """module app;
unittest {
    // first
}
unittest {
    // second
}
unittest {
    // third
}
""" + MAIN

APPEND = "int[] a = [1]; a ~= 2; assert(a.length == 2);"

EDIT_PAIRS = {
    "body_after_a_block_precondition": EditPair(
        """import core.stdc.stdio: printf;
int f(int x) in { assert(x >= 0); } do { return x + 1; }
void main() { printf("%d\\n", f(2)); }
""",
        "return x + 1;",
        "return x + 2;",
        is_hit=True,
    ),
    "edit_in_an_unused_precondition": EditPair(
        """int f(int x) in { assert(x >= 0); } do { return x; }
void main() {}
""",
        "assert(x >= 0);",
        "assert(x >= missing);",
        error="undefined identifier `missing`",
    ),
    "attribute_before_a_field_in_a_static_if": EditPair(
        """unittest {
    struct S {
        static if (true) int field;
        @(field.sizeof) int value;
    }
}
""" + MAIN,
        "static if (true) int field;\n        @(field.sizeof) int value;",
        "@(field.sizeof) int value;\n        static if (true) int field;",
        error="undefined identifier `field.sizeof`",
    ),
    "escaping_reference_to_an_outer_receiver": EditPair(
        """module app;
struct S {
    int value;
    ref int get() { return value; }
}
int main() { S s; return s.get(); }
""",
        "return value;",
        "ref int nested() { return value; } return nested();",
        error='escaping reference to outer local variable `this`',
    ),
    # An edit of a body changes what dmd finds in a later body.
    "types_of_two_functions": EditPair(
        MUTUAL_TYPES + """
unittest { if (false) auto a = g(); }
unittest { if (false) auto b = f(); }
""" + MAIN,
        "if (false) auto a = g();", "int a;",
        error="forward reference to inferred return type",
    ),
    "number_in_the_name_of_a_class": EditPair(
        """unittest { int a; }
unittest {
    auto o = new class {};
    static assert(typeof(o).stringof == "__anonclass1");
}
""" + MAIN,
        "int a;", "auto p = new class {};",
        error="static assert",
    ),
    "number_in_the_name_of_a_parameter_type": EditPair(
        """unittest { int a; }
unittest {
    alias same = z => z;
    static assert(same.stringof == "__lambda_L3_C5(__T1)(z)");
}
""" + MAIN,
        "int a;", "alias other = z => z;",
        error="static assert",
    ),
    "number_in_the_name_of_a_variable": EditPair(
        """struct Pair(A...) { A items; }
Pair!(int, int) pair() { return Pair!(int, int)(1, 2); }
unittest { int a; }
unittest {
    static assert(pair().items.length == 2);
    enum text = pair().items[0].stringof;
    static assert(
        text == "(Pair!(int, int) __tup4 = pair();) , __tup4.__items_field_0"
    );
}
""" + MAIN,
        "int a;", "assert(pair().items[1] == 2);",
        error="static assert",
    ),
    "number_in_a_name_that_a_body_looks_for": EditPair(
        """unittest { int a; }
unittest {
    foreach (i; 0 .. 3) {
        static assert(!__traits(compiles, __key5));
    }
}
""" + MAIN,
        "int a;", "foreach (i; 0 .. 3) {}",
        error="static assert",
    ),
    "text_of_an_error": EditPair(
        """int glob;
void f()() { g(); }
void g()() { f(); glob++; }
unittest { if (false) g(); }
pure unittest { int a; }
""" + MAIN,
        "int a;", "f();",
        error="cannot call impure function",
    ),

    # The declarations of a late module depend on the module that dmd starts at.
    "cycle_that_another_module_reads": EditPair(
        """unittest { import o; }
unittest { import cb; }
""" + MAIN,
        "unittest { import o; }\nunittest { import cb; }",
        "unittest { import cb; }\nunittest { import o; }",
        CYCLE,
        error="ca has xx",
    ),
    "cycle_that_an_earlier_body_starts": EditPair(
        """import t;
unittest {
    // first
}
unittest { assert(viaCb == 1); }
""" + MAIN,
        "// first", "assert(viaCa == 1);",
        CYCLE_WITH_ERROR,
        error="cb has yy",
    ),
    "cycle_that_an_earlier_import_starts": EditPair(
        """import t;
unittest {
    int one = 1;
}
unittest { import cb; }
""" + MAIN,
        "int one = 1;", "int one = viaCa();",
        CYCLE_WITH_ERROR,
        error="cb has yy",
    ),
    "body_that_stops_the_start_of_a_cycle": EditPair(
        """unittest { import cb; }
unittest { import ca; }
""" + MAIN,
        "unittest { import cb; }", "unittest { }",
        {"ca.d": CYCLE_WITH_ERROR["ca.d"], "cb.d": CYCLE_WITH_ERROR["cb.d"]},
        error="cb has yy",
    ),

    # Nothing before the last body names the late module, and an earlier body
    # decides if it is valid.
    "late_module_of_the_last_body": EditPair(
        "import inf;\nunittest { if (false) auto a = g(); }\n"
        "int main() { import q; return 0; }\n",
        "if (false) auto a = g();", "int a;",
        {
            "inf.d": "module inf;" + MUTUAL_TYPES,
            "q.d": "module q;\nimport inf;\n"
            'static assert(__traits(compiles, f()), "f has no type");\n',
        },
        error="f has no type",
    ),

    # dmd analyses `toString` for the information of the type after all bodies,
    # and a declaration of an imported module asks for it.
    "function_that_dmd_reads_after_the_bodies": EditPair(
        "import m;\nunittest { if (false) auto a = g(); }\n" + MAIN,
        "if (false) auto a = g();", "int a;",
        {"m.d": "module m;" + MUTUAL_TYPES + """
struct S {
    int x;
    string toString() { auto b = f(); return ""; }
}
bool k() { return typeid(S) is null; }
static if (__traits(compiles, k())) enum e = k();
"""},
        error="forward reference to inferred return type",
    ),

    "new_test_before_a_module_that_dmd_loads_after_the_bodies": EditPair(
        "import inf, m;\n" + MAIN + "// here\n",
        "// here", "unittest { if (false) auto a = g(); }",
        {
            "inf.d": "module inf;" + MUTUAL_TYPES,
            "m.d": """module m;
struct S {
    int x;
    string toString() { import n; return ""; }
}
auto k() { return typeid(S) is null; }
immutable p = &k;
""",
            "n.d": "module n;\nimport inf;\n"
            "static if (__traits(compiles, f())) NoSuchType x;\n",
        },
        error="NoSuchType",
    ),

    # Errors in the edited body itself.
    "impure_body": EditPair(
        "int glob;\npure unittest { int a; }\n" + MAIN,
        "int a;", "glob++;",
        error="cannot access mutable static data",
    ),
    "unsafe_body": EditPair(
        "@safe unittest { int a; }\n" + MAIN,
        "int a;", "int* p = cast(int*) 8;",
        error="cast from `int` to `int*`",
    ),
    "body_that_throws": EditPair(
        "nothrow unittest { int a; }\n" + MAIN,
        "int a;", 'throw new Exception("");',
        error="may throw",
    ),
    "impure_new_test": EditPair(
        "int glob;\nunittest { int a; }\n// here\n" + MAIN,
        "// here", "pure unittest { glob++; }",
        error="cannot access mutable static data",
    ),
    "wrong_program_with_a_part_that_is_not_implemented": EditPair(
        "int glob;\nunittest { int a; }\npure unittest { int b; }\n" + MAIN,
        "unittest { int a; }\npure unittest { int b; }",
        "unittest { synchronized { int a; } }\npure unittest { glob++; }",
        error="cannot access mutable static data",
    ),

    # Late modules.
    "edit_after_the_late_modules": EditPair(
        TWO_LATE_LOADS.replace("// first", APPEND),
        "// second", "int b = 2;\n    assert(b == 2);",
        is_hit=True,
    ),
    "edit_after_modules_with_errors_that_dmd_does_not_report": EditPair(
        TWO_LATE_LOADS.replace("// first", "import std.stdio;"),
        "// second", "int b = 2; assert(b == 2);",
        is_hit=True,
    ),
    "edit_before_the_late_modules": EditPair(
        TWO_LATE_LOADS.replace("// second", "import std.stdio;"),
        "// first", "int b = 2; assert(b == 2);",
    ),
    "new_late_module": EditPair(
        SMALL_APP, "// in the first test", "import other; assert(one == 1);",
        SMALL_LIBRARY,
    ),
    "wrong_late_module": EditPair(
        SMALL_APP, "// in the first test", "import bad : ok;", SMALL_LIBRARY,
        error="cannot implicitly convert",
    ),
    "wrong_late_module_of_an_instance": EditPair(
        SMALL_APP.replace("import lib;", "import lib, viabad;"),
        "// in the first test", "assert(viaBad == 1);", SMALL_LIBRARY,
        error="cannot implicitly convert",
    ),
    "missing_module": EditPair(
        SMALL_APP, "// in the first test", "import missing;", SMALL_LIBRARY,
        error="missing",
    ),

    # Imports of a module that dmd has finished.
    "import_of_a_module_of_the_declarations": EditPair(
        SMALL_APP, "// in the first test",
        "import lib : again = twice; assert(again(1) == 2);", SMALL_LIBRARY,
        is_hit=True,
    ),
    "import_of_a_late_module_that_is_finished": EditPair(
        TWO_LATE_LOADS.replace("// first", "import other;"),
        "// third", "import other; assert(one == 1);", SMALL_LIBRARY,
        is_hit=True,
    ),

    # New unit tests.
    "new_test": EditPair(
        SMALL_APP, "// at module level", "unittest { assert(twice(3) == 6); }",
        SMALL_LIBRARY, is_hit=True,
    ),
    "new_test_with_attributes": EditPair(
        SMALL_APP, "// at module level",
        "@safe pure unittest { assert(twice(3) == 6); }",
        SMALL_LIBRARY, is_hit=True,
    ),
    "new_test_with_a_text": EditPair(
        SMALL_APP, "// at module level",
        '@("name") unittest { assert(twice(3) == 6); }',
        SMALL_LIBRARY, is_hit=True,
    ),
    "new_test_in_a_struct": EditPair(
        SMALL_APP, "// in S", "unittest { assert(twice(3) == 6); }",
        SMALL_LIBRARY, is_hit=True,
    ),
    "new_test_after_the_late_modules": EditPair(
        TWO_LATE_LOADS.replace("// second", "import std.stdio;"),
        "unittest {\n    // third", "unittest { }\nunittest {\n    // third",
        is_hit=True,
    ),
    "new_test_before_the_late_modules": EditPair(
        TWO_LATE_LOADS.replace("// second", "import std.stdio;"),
        "unittest {\n    // first", "unittest { }\nunittest {\n    // first",
    ),
    "new_test_that_starts_a_cycle": EditPair(
        "module app;\n// here\nunittest { import cb; }\n" + MAIN,
        "// here", "unittest { import ca; }",
        CYCLE_WITH_ERROR,
        error="cb has yy",
    ),
    "new_test_that_a_declaration_gets": EditPair(
        """module app;
unittest { }
// here
static assert(__traits(getUnitTests, app).length == 1, "it sees the new one");
""" + MAIN,
        "// here", "unittest { }",
        error="it sees the new one",
    ),
    "new_test_with_a_name_that_a_declaration_looks_for": EditPair(
        """module app;
unittest { }
// here
static assert(!__traits(hasMember, app, "__unittest_L3_C1"), "it has the name");
""" + MAIN,
        "// here", "unittest { }",
        error="it has the name",
    ),
    # The name of a mixin has how many names the module has.
    "new_test_that_changes_the_name_of_a_mixin": EditPair(
        """module app;
mixin template T() { void foo() {} }
unittest { }
// here
mixin T;
static assert(foo.mangleof == "_D3app8__mixin53fooFZv", "another name");
""" + MAIN,
        "// here", "unittest { }",
        error="another name",
    ),
    "new_test_with_a_wrong_attribute": EditPair(
        SMALL_APP, "// at module level", "@noSuchName unittest { }",
        SMALL_LIBRARY, error="noSuchName",
    ),
    "new_test_with_an_attribute_that_no_test_can_have": EditPair(
        SMALL_APP, "// at module level", "override unittest { }",
        SMALL_LIBRARY, error="override",
    ),

    # Text that moves.
    "line_that_moves_a_body": EditPair(
        SMALL_APP, "enum tag = 1;", "// a line\nenum tag = 1;", SMALL_LIBRARY,
        is_hit=True,
    ),
    "line_that_a_declaration_takes": EditPair(
        """module app;
// here
static assert(__LINE__ == 3, "another line");
""" + MAIN,
        "// here", "// here\n",
        error="another line",
    ),
    "line_that_an_instance_takes": EditPair(
        """module app;
// here
int line(int l = __LINE__)() { static assert(l == 4, "another line"); return l; }
enum e = line!();
""" + MAIN,
        "// here", "// here\n",
        error="another line",
    ),
} | {
    f"error_in_an_inferred_body_{name}": EditPair(
        "module app;\nimport inferred;\nunittest {\n// here\n}\n" + MAIN,
        "// here", use, BAD_BODIES,
        error="noSuchName" if name != "late_module" else 'bad.d',
    )
    for name, use in USES_OF_BAD_BODIES.items()
}


class EditedProgram:
    def __init__(self, directory: Path, pair: EditPair) -> None:
        self.directory = directory
        for name, text in pair.library.items():
            write(directory / "lib" / name, text)
        self.write_app(pair.app)

    def write_app(self, text: str) -> None:
        write(self.directory / "app" / "app.d", text)

    def run(self, frontend: str) -> subprocess.CompletedProcess[str]:
        return run_sb(
            f"--frontend={frontend}", "-I", "lib", "app", cwd=self.directory
        )

    def record(self) -> list[tuple[str, int]]:
        records = self.directory.glob(".snakebite/**/imports-*.bin")
        return sorted((str(path), path.stat().st_ino) for path in records)


NOT_IMPLEMENTED = "fused frontend: not implemented"


@pytest.mark.parametrize("frontend", ["dmd", "fused"])
@pytest.mark.parametrize(
    "program, status",
    [
        pytest.param(
            """
            auto save(int first) {
                struct Saved {
                    ref int get() { return first; }
                    int read() { return first; }
                }
                return Saved();
            }
            int main() {
                auto saved = save(5);
                saved.get() = 7;
                return saved.read();
            }
            """, 7, id="first_captured_variable_by_ref",
        ),
        pytest.param(
            """
            int value = 1;
            int main() {
                int read()() { return value; }
                int value = 2;
                return read();
            }
            """, 2, id="later_name_in_template_declaration_block",
        ),
        pytest.param(
            """
            struct Point {
                int x;
                int y;
            }
            int main() {
                int letter(T)() { return letters[T.sizeof - 1]; }
                const char[2] letters = "ab";
                const Point point = Point(3, 4);
                int read(const(char)* arrayAddress, const(Point)* pointAddress) {
                    assert(&letters[0] is arrayAddress);
                    assert(&point is pointAddress);
                    return letter!short() + point.y;
                }
                @(letters[0]) int tagged;
                static assert(__traits(getAttributes, tagged)[0] == 'a');
                assert(letter!byte() == 'a');
                assert(read(letters.ptr, &point) == 'b' + 4);
                return 0;
            }
            """, 0, id="read_const_aggregates_from_an_outer_function",
        ),
        pytest.param(
            """
            int value = 1;
            int main() {
                int read(T)() { return value; }
                int first = read!int();
                int value = 2;
                return 100 * first + 10 * read!long() + read!int();
            }
            """, 121, id="name_visibility_at_instantiation",
        ),
        pytest.param(
            """
            int value = 1;
            int main() {
                int result;
                { int read()() { return value; } result = read(); }
                { int value = 2; result += value; }
                return result;
            }
            """, 3, id="name_in_disjoint_block",
        ),
        pytest.param(
            """
            int main() {
                size_t bytes(T)(size_t length) {
                    static if (is(T == E[], E))
                        return bytes!E(length);
                    else
                        return length * T.sizeof;
                }
                return cast(int) bytes!(int[][])(6);
            }
            """, 24, id="recursive_local_function_template",
        ),
        pytest.param(
            """
            auto save(int value) {
                struct Saved {
                    double field = 1.0;
                    int read() { return value; }
                }
                return Saved();
            }
            int main() {
                auto first = save(1);
                auto second = save(1);
                auto copy = first;
                assert(first != second);
                assert(first !is second);
                assert(first == copy);
                assert(first is copy);
                return 0;
            }
            """, 0, id="hidden_context_in_struct_comparison",
        ),
        pytest.param(
            """
            extern(C) int strcmp(const char*, const char*);
            int main() {
                { int inner() { return 1; } }
                { int inner() { return 2; }
                    return strcmp(inner.mangleof.ptr,
                        "_D3app4mainFZ4__S15innerMFNaNbNiNfZi");
                }
            }
            """, 0, id="same_name_in_different_function_blocks",
        ),
    ],
)
def test_local_functions_as_with_dmd(
    tmp_path: Path, frontend: str, program: str, status: int,
) -> None:
    write(tmp_path / "app" / "app.d", "module app;\n" + program)
    result = run_sb(f"--frontend={frontend}", "app", cwd=tmp_path)
    assert result.returncode == status, output(result)


@pytest.mark.parametrize("name", EDIT_PAIRS)
def test_edit_after_a_saved_check_is_as_with_dmd(
    tmp_path: Path, name: str
) -> None:
    pair = EDIT_PAIRS[name]
    assert pair.app.count(pair.old) == 1
    program = EditedProgram(tmp_path, pair)
    program.run("fused")
    record = program.record()
    assert record

    program.write_app(pair.app.replace(pair.old, pair.new))
    fused = program.run("fused")
    did_dmd_run = program.record() != record
    dmd = program.run("dmd")

    assert (dmd.returncode != 0) == bool(pair.error), output(dmd)
    assert pair.error in output(dmd)
    if NOT_IMPLEMENTED in output(fused):
        assert not pair.error, output(fused)
    else:
        assert fused.returncode == dmd.returncode, output(fused)
        assert guest_lines(fused) == guest_lines(dmd)
        assert fused.stderr == dmd.stderr
    if pair.is_hit:
        assert not did_dmd_run


# The declarations of the modules `ma` and `mb`. The program ends with the value
# of `v`, which says if `aa` is there where the constant asks.
@dataclass(frozen=True)
class OrderCase:
    ma: str
    mb: str = ""
    # Whether the modules are of the program, and not imported from elsewhere.
    is_root: bool = False
    # The fused frontend does not stop at the case.
    is_exact: bool = False


ASK = "enum v = is(typeof(aa)) ? 2 : 1;\n"
ASK_IN_STATIC_IF = (
    "static if (is(typeof(aa))) enum v = 2; else enum v = 1;\n"
)

# dmd evaluates each declaration of a module at its place in the text, or at the
# first use before that. It adds what a `static if`, a mixin or a `static
# foreach` declares only when it comes to that.
ORDER_CASES = {
    "later_static_if": OrderCase(
        ASK_IN_STATIC_IF + "static if (true) enum aa = 1;\n"
    ),
    "earlier_static_if": OrderCase(
        "static if (true) enum aa = 1;\n" + ASK_IN_STATIC_IF
    ),
    "same_static_if": OrderCase(
        "static if (true) {\n" + ASK + "enum aa = 1;\n}\n", is_exact=True
    ),
    "static_if_that_is_not_taken": OrderCase(
        ASK + "static if (false) enum aa = 1;\n", is_exact=True
    ),
    "later_declaration": OrderCase(ASK + "enum aa = 1;\n", is_exact=True),
    "later_version": OrderCase(
        ASK + "version (all) enum aa = 1;\n", is_exact=True
    ),
    "template_that_the_module_uses_before": OrderCase(
        "enum has(T) = is(typeof(aa));\nalias early = has!int;\n"
        "enum w = has!int;\nstatic if (true) enum aa = 1;\n"
        "enum v = has!int ? 2 : 1;\n"
    ),
    "later_import_in_a_static_if": OrderCase(
        ASK + "static if (true) import mb;\n", "enum aa = 1;\n"
    ),
    "name_that_a_later_static_if_hides": OrderCase(
        "import mb;\nenum v = aa;\nstatic if (true) enum aa = 2;\n",
        "enum aa = 1;\n",
    ),
    "import_after_the_use": OrderCase(
        ASK + "import mb;\n", "static if (true) enum aa = 1;\n"
    ),
    "private_name_before_its_analysis": OrderCase(
        ASK + "import mb;\n", "private int aa;\n"
    ),
    "private_import_before_its_analysis": OrderCase(
        ASK + "import mb;\n", "import mc : aa;\n"
    ),
    "private_name": OrderCase("import mb;\n" + ASK, "private int aa;\n"),
    "cycle": OrderCase(
        "import mb;\npublic import mb : v;\nstatic if (true) enum aa = 1;\n",
        "import ma;\n" + ASK,
    ),
    "mixin_of_a_module_that_a_later_import_names": OrderCase(
        ASK + "import mb;\n", 'mixin("enum aa = 1;");\n', is_root=True
    ),
    "static_foreach_in_a_cycle": OrderCase(
        "static foreach (i; 0 .. 1) enum aa = 1;\npublic import mb;\n",
        "import ma;\n" + ASK,
        is_root=True,
    ),
    "import_in_a_static_if_in_a_cycle": OrderCase(
        "static if (true) public import mc;\npublic import mb;\n",
        "import ma;\n" + ASK,
        is_root=True,
    ),
    "typed_constant_of_a_struct": OrderCase(
        "struct S(T) {\nenum int v = is(typeof(aa)) ? 2 : 1;\n"
        "static if (true) enum aa = 1;\n}\nenum v = S!int.v;\n",
        is_root=True,
    ),
    "constant_of_a_struct_before_a_field": OrderCase(
        "struct S {\nenum v = __traits(compiles, aa) ? 2 : 1;\n"
        "static if (true) int aa;\n}\nenum v = S.v;\n",
        is_root=True,
    ),
}


@pytest.mark.parametrize("name", ORDER_CASES)
def test_constant_sees_the_declarations_that_dmd_has(
    tmp_path: Path, name: str
) -> None:
    case = ORDER_CASES[name]
    directory = tmp_path / ("app" if case.is_root else "lib")
    write(directory / "ma.d", "module ma;\n" + case.ma)
    write(directory / "mb.d", "module mb;\n" + case.mb)
    write(directory / "mc.d", "module mc;\nenum aa = 1;\n")
    write(
        tmp_path / "app" / "app.d",
        "module app;\nimport ma;\nint main() { return v; }\n",
    )

    def run(frontend: str) -> subprocess.CompletedProcess[str]:
        return run_sb(
            f"--frontend={frontend}", "-I", "lib", "app", cwd=tmp_path
        )

    dmd = run("dmd")
    fused = run("fused")

    assert dmd.returncode in (1, 2), output(dmd)
    if case.is_exact or NOT_IMPLEMENTED not in output(fused):
        assert fused.returncode == dmd.returncode, output(fused)
        assert guest_lines(fused) == guest_lines(dmd)


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
@pytest.mark.parametrize(
    "modules, expression, expected",
    [
        pytest.param(
            {
                "lib/ma.d": ASK_IN_STATIC_IF + "import mb;\n",
                "app/mb.d": "import ma;\nstatic if (true) enum aa = 1;\n",
            },
            "v", 1, id="conditional_name_in_mixed_cycle",
        ),
        pytest.param(
            {
                "lib/ma.d": ASK_IN_STATIC_IF + "import mb;\n",
                "app/mb.d": "import ma;\nprivate int aa;\n",
            },
            "v", 2, id="private_name_in_mixed_cycle",
        ),
        pytest.param(
            {"lib/ma.d": ASK + "static if (true) enum aa = 1;\n"},
            "aa + v", 2, id="cached_name_in_later_static_if",
        ),
        pytest.param(
            {
                "lib/ma.d": ASK + "import mb;\nimport mc;\n",
                "lib/mb.d": "import md : aa;\n",
                "lib/mc.d": "enum aa = 1;\n",
                "lib/md.d": "enum aa = 2;\n",
            },
            "v", 1, id="hidden_selective_import_and_other_visible_name",
        ),
        pytest.param(
            {
                "app/ma.d": (
                    "struct S {\nstatic if (true) int aa;\n"
                    "static if (__traits(compiles, aa)) enum v = 2; "
                    "else enum v = 1;\n}\n"
                    "enum v = S.v;\n"
                ),
            },
            "v", 2, id="static_if_after_a_field_of_a_static_if",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "enum probe(T) = is(typeof(mb.aa));\n"
                    "enum v = probe!int ? 2 : 1;\nimport mb;\n"
                ),
                "lib/mb.d": (
                    "import ma;\n"
                    "static if (true) static if (true) enum aa = 1;\n"
                ),
            },
            "v", 2, id="qualified_use_adds_names_in_imported_cycle",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "static if (true) {\n"
                    "static if (is(typeof(mb.aa)) || is(typeof(aa))) enum v = 2; "
                    "else enum v = 1;\n}\nimport mb;\n"
                ),
                "app/mb.d": "import ma;\nimport mc : aa;\n",
                "app/mc.d": "enum aa = 1;\n",
            },
            "v", 1, id="qualified_use_applies_selective_import_protection",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "enum v = is(typeof(mb.aa)) ? 2 : 1;\nimport mb;\n"
                ),
                "app/mb.d": 'import ma;\nmixin("public import mc;");\n',
                "app/mc.d": "enum aa = 1;\n",
            },
            "v", 2, id="qualified_use_sees_a_public_import_from_a_mixin",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "struct S {\n" + ASK + "}\nenum v = S.v;\nimport mb;\n"
                ),
                "app/mb.d": "import ma;\nstatic if (true) import mc : aa;\n",
                "app/mc.d": "enum aa = 1;\n",
            },
            "v", 1, id="aggregate_member_before_a_conditional_import",
        ),
        pytest.param(
            {
                "app/a.d": "import mb;\n",
                "app/mb.d": "import ma;\nstatic if (true) enum aa = 1;\n",
                "lib/ma.d": (
                    "enum v = is(typeof(mb.aa)) ? 2 : 1;\nimport mb;\n"
                ),
            },
            "v", 1, id="qualified_use_leaves_an_active_module_in_place",
        ),
        pytest.param(
            {
                "lib/ma.d": "import mb;\nimport mc;\n" + ASK,
                "lib/mb.d": "public import md : aa;\n",
                "lib/mc.d": "public import md;\n",
                "lib/md.d": "enum aa = 1;\n",
            },
            "v", 2, id="two_import_routes_to_the_same_declaration",
        ),
        pytest.param(
            {
                "app/a.d": "import mb;\n",
                "lib/ma.d": (
                    "enum v = 80 + (is(typeof(aa)) ? 1 : 0)\n"
                    "    + (is(typeof(mb.aa)) ? 2 : 0)\n"
                    "    + (is(typeof(aa)) ? 4 : 0);\nimport mb;\n"
                ),
                "lib/mb.d": "import ma;\nprivate enum aa = 1;\n",
            },
            "v", 81, id="name_use_applies_protection_in_an_active_module",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "enum first = is(typeof(mb.aa));\n" + ASK + "import mb;\n"
                ),
                "lib/mb.d": "import ma;\nstatic if (true) enum aa = 1;\n",
            },
            "v", 2, id="later_declaration_sees_the_effect_of_an_initializer",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "alias V = typeof(is(typeof(mb.aa)));\n"
                    "enum v = is(typeof(aa)) ? 3 "
                    ": (is(typeof(mb.aa)) ? 2 : 1);\nimport mb;\n"
                ),
                "app/mb.d": "import ma;\nstatic if (true) enum aa = 1;\n",
            },
            "v", 2, id="unused_library_alias_does_not_force_an_import",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "enum v = 80 + (is(typeof(mb.aa)) ? 1 : 0)\n"
                    "    + (is(typeof(mc.bb)) ? 2 : 0);\nimport mb;\nimport mc;\n"
                ),
                "app/mb.d": "import ma;\nstatic if (false) enum aa = 1;\n",
                "app/mc.d": "static if (true) enum bb = 1;\n",
            },
            "v", 82, id="qualified_lookups_with_independent_targets",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "enum v = 80 + (is(typeof(aa)) ? 1 : 0)\n"
                    "    + (is(typeof(bb)) ? 2 : 0);\n"
                    "import first;\nimport second;\nimport mb;\nimport md;\n"
                ),
                "lib/first.d": "enum aa = 1;\n",
                "lib/second.d": "enum aa = 2;\n",
                "lib/mb.d": "import md : aa;\n",
                "lib/md.d": "static if (true) { enum aa = 3; enum bb = 1; }\n",
            },
            "v", 80, id="ambiguous_name_does_not_read_the_next_import",
        ),
        pytest.param(
            {
                "lib/ma.d": "import mb; import mc;\n" + ASK,
                "lib/mb.d": "public import md : aa;\n",
                "lib/mc.d": "static import md; alias target = md.aa;\n"
                "alias aa = .target;\n",
                "lib/md.d": "immutable int aa = 1;\n",
            },
            "v", 2, id="ordinary_and_selective_alias_name_one_declaration",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "enum first = is(typeof(aa));\n"
                    "enum v = is(typeof(mc.aa)) ? 2 : 1;\n"
                    "import mc;\n"
                ),
                "lib/mc.d": "public import md;\n",
                "lib/md.d": "static if (true) enum aa = 1;\n",
            },
            "v", 1, id="conditional_member_keeps_a_failed_reexport_search",
        ),
        pytest.param(
            {
                "app/a.d": "import mb;\n",
                "app/mb.d": "import ma;\nprivate int aa;\n",
                "lib/ma.d": (
                    "enum v = 80 + (is(typeof(aa)) ? 1 : 0)\n"
                    "    + (is(typeof(mb.aa)) ? 2 : 0)\n"
                    "    + (is(typeof(aa)) ? 4 : 0);\n"
                    "import mb; import mc;\n"
                ),
                "lib/mc.d": "private int aa;\n",
            },
            "v", 84, id="ambiguous_typeof_applies_first_declarations_protection",
        ),
        pytest.param(
            {
                "app/a.d": "import mb;\n",
                "app/mb.d": "import ma;\npublic import md;\n",
                "lib/ma.d": (
                    "enum v = 80 + (is(typeof(aa)) ? 1 : 0)\n"
                    "    + (is(typeof(mc.aa)) ? 2 : 0);\n"
                    "import mb; import mc;\n"
                ),
                "lib/mc.d": "import md : aa;\n",
                "lib/md.d": "immutable int aa = 1;\n",
            },
            "v", 81, id="two_routes_keep_the_more_visible_binding",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "const result = 80\n"
                    "    + ((is(typeof(mb.aa)) || is(typeof(aa))) ? 1 : 0)\n"
                    "    + ((is(typeof(mc.aa)) && is(typeof(aa))) ? 2 : 0);\n"
                    "enum v = result;\nimport mb; import mc;\n"
                ),
                "lib/mb.d": "import ma;\nprivate int aa;\n",
                "lib/mc.d": "enum aa = 1;\n",
                "app/a.d": "import mb;\n",
            },
            "v", 81, id="inferred_constant_skips_an_unused_lookup",
        ),
        pytest.param(
            {
                "app/mb.d": "import ma;\npublic import md : aa;\n",
                "app/mc.d": "import ma;\nstatic if (true) enum aa = 1;\n",
                "lib/md.d": "public import me : aa;\n",
                "lib/me.d": "enum int aa = 1;\n",
                "lib/ma.d": (
                    "enum first = is(typeof(mb.aa));\nimport mb;\n"
                    "enum v = 80 + (is(typeof(aa)) ? 2 : 0)\n"
                    "    + (is(typeof(mc.aa)) ? 4 : 0);\nimport mc;\n"
                ),
            },
            "v", 86, id="qualification_adds_members_to_an_unentered_root",
        ),
        pytest.param(
            {
                "app/mb.d": 'import ma;\nmixin("public import md : aa;");\n',
                "lib/md.d": "enum aa = 1;\n",
                "lib/ma.d": (
                    "enum v = 80 + (is(typeof(aa)) ? 1 : 0)\n"
                    "    + (is(typeof(mb.aa)) ? 2 : 0)\n"
                    "    + (is(typeof(aa)) ? 4 : 0);\nimport mb;\n"
                ),
            },
            "v", 86, id="mixin_invalidates_a_failed_search_in_its_module",
        ),
        pytest.param(
            {
                "app/a.d": "import mc;\n",
                "app/mc.d": "import ma;\nstatic import md; alias aa = md.aa;\n",
                "lib/mb.d": "public import md;\n",
                "lib/md.d": "void marker() {}\nstatic if (true) enum aa = 1;\n",
                "lib/ma.d": ASK + "import mc; import mb;\n",
            },
            "v", 2, id="early_alias_lookup_reaches_a_condition_after_a_function",
        ),
        pytest.param(
            {
                "lib/ma.d": ASK + "import mb; import mc;\n",
                "lib/mb.d": "public import md;\n",
                "lib/mc.d": "static import md; alias aa = md.aa;\n",
                "lib/md.d": "struct Empty {}\nstatic if (true) enum aa = 1;\n",
            },
            "v", 2, id="alias_lookup_reaches_a_condition_after_an_empty_struct",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "enum first = is(typeof(aa));\n"
                    "enum v = 80 + (first ? 1 : 0)\n"
                    "    + (is(typeof(mc.aa)) ? 2 : 0)\n"
                    "    + (is(typeof(aa)) ? 4 : 0);\nimport mc;\n"
                ),
                "lib/mc.d": "public import md : aa;\n",
                "lib/md.d": "private enum aa = 1;\n",
            },
            "v", 86, id="later_probe_can_use_an_alias_after_the_first_probe_fails",
        ),
        pytest.param(
            {
                "app/a.d": "import mc;\n",
                "app/mc.d": "import ma;\npublic import md;\n",
                "lib/md.d": "private enum aa = 1;\n",
                "lib/ma.d": (
                    "static if (is(typeof(aa))) enum first = true;\n"
                    "else enum first = false;\n"
                    "enum v = 80 + (first ? 1 : 0)\n"
                    "    + (is(typeof(mc.aa)) ? 2 : 0)\n"
                    "    + (is(typeof(aa)) ? 4 : 0);\nimport mc;\n"
                ),
            },
            "v", 81, id="condition_applies_protection_before_the_next_declaration",
        ),
        pytest.param(
            {
                "lib/ma.d": "enum first = is(typeof(aa));\n"
                "enum v = 80 + (first ? 1 : 0)\n"
                "    + (is(typeof(mb.aa)) ? 2 : 0);\nimport mb;\n",
                "lib/mb.d": "public import mc : aa = outer;\n",
                "lib/mc.d": "static import md; alias inner = md.aa;\n"
                "alias outer = inner;\n",
                "lib/md.d": "enum aa = 1;\n",
            },
            "v", 83, id="selective_import_reaches_a_chain_of_deferred_aliases",
        ),
        pytest.param(
            {
                "app/a.d": "import mc;\n",
                "app/mc.d": (
                    "import ma;\nstatic import md; alias aa = md.aa;\n"
                    "enum observe(T) = is(typeof(aa));\n"
                ),
                "lib/md.d": "static if (true) enum aa = 1;\n",
                "lib/ma.d": (
                    "enum first = is(typeof(aa));\n"
                    "enum v = 80 + (first ? 1 : 0)\n"
                    "    + (mc.observe!int ? 2 : 0)\n"
                    "    + (is(typeof(mc.aa)) ? 4 : 0);\nimport mc;\n"
                ),
            },
            "v", 87, id="template_can_use_an_alias_read_before_its_declaration",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "enum first = is(typeof(aa));\n"
                    "enum v = 80 + (first ? 1 : 0)\n"
                    "    + (is(typeof(bb)) ? 2 : 0);\nimport mc; import md;\n"
                ),
                "lib/mc.d": "static import md; alias aa = md.aa;\n",
                "lib/md.d": "enum aa = 1;\nstatic if (true) enum bb = 2;\n",
            },
            "v", 81, id="alias_type_path_can_find_a_member_before_module_analysis",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "enum first = is(typeof(aa));\n"
                    "enum v = 80 + (first ? 1 : 0)\n"
                    "    + (is(typeof(aa)) ? 2 : 0)\n"
                    "    + (is(typeof(bb)) ? 4 : 0);\nimport mc;\n"
                ),
                "lib/mc.d": "public import md : aa, bb;\n",
                "lib/md.d": "enum aa = 1;\nprivate enum bb = 2;\n",
            },
            "v", 86, id="first_probe_checks_all_names_in_a_selective_import",
        ),
        pytest.param(
            {
                "lib/ma.d": ASK + "import mb; import mc;\n",
                "lib/mb.d": "public import md;\n",
                "lib/mc.d": "static import md; alias aa = md.aa;\n",
                "lib/md.d": (
                    "static if (true) enum aa = 1;\n"
                    "auto marker() { return 1; }\n"
                ),
            },
            "v", 2, id="unproved_later_analysis_keeps_an_earlier_insertion",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "enum v = 80 + (is(typeof(mc.aa)) ? 1 : 0)\n"
                    "    + (is(typeof(aa)) ? 2 : 0);\nimport mc; import mb;\n"
                ),
                "lib/mc.d": "import md : aa;\n",
                "lib/mb.d": "public import md : aa;\n",
                "lib/md.d": "private enum aa = 1;\n",
            },
            "v", 82, id="second_selective_import_can_use_a_target_after_a_diagnostic",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "import mc;\nenum v = 80 + (is(typeof(aa)) ? 1 : 0)\n"
                    "    + (mc.observe!int ? 2 : 0);\n"
                ),
                "lib/mc.d": (
                    "static import md; alias aa = md.aa;\n"
                    "enum observe(T) = is(typeof(aa));\n"
                ),
                "lib/md.d": "immutable int target = 1; alias aa = target;\n",
            },
            "v", 83, id="template_reads_an_alias_after_an_earlier_type_probe",
        ),
        pytest.param(
            {
                "lib/ma.d": "enum v = 80 + (mc.observe!int ? 2 : 0);\nimport mc;\n",
                "lib/mc.d": (
                    "static import md; alias aa = md.aa;\n"
                    "enum observe(T) = is(typeof(aa));\n"
                ),
                "lib/md.d": "enum target = 1; alias aa = target;\n",
            },
            "v", 82, id="early_template_reads_a_deferred_alias",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "enum v = 80 + (is(typeof(mc.aa)) ? 1 : 0)\n"
                    "    + (is(typeof(aa)) ? 2 : 0);\nimport mc;\n"
                ),
                "lib/mc.d": "import md : aa;\n",
                "lib/md.d": 'mixin("enum aa = 1;");\n',
            },
            "v", 80, id="private_import_hides_a_name_from_a_mixin",
        ),
        pytest.param(
            {
                "lib/ma.d": "enum early = aa;\nimport mb;\n"
                "enum v = early * 10 + aa;\n",
                "lib/mb.d": "import mc;\nalias aa = zz;\n"
                "static if (true) enum zz = 2;\n",
                "lib/mc.d": "enum zz = 1;\n",
            },
            "v", 11, id="alias_keeps_its_target_after_a_member_is_added",
        ),
        pytest.param(
            {
                "lib/ma.d": (
                    "enum v = 80 + (is(typeof(aa)) ? 1 : 0)\n"
                    "    + (is(typeof(mb.aa)) ? 2 : 0)\n"
                    "    + (is(typeof(aa)) ? 4 : 0);\n"
                    "import mb; import mc;\n"
                ),
                "lib/mb.d": "import ma;\nalias aa = zz;\n"
                "private static if (true) enum zz = 1;\npublic import mc;\n",
                "lib/mc.d": "enum aa = 1;\nalias zz = aa;\n",
            },
            "v", 87, id="alias_identity_survives_a_later_private_member",
        ),
        pytest.param(
            {
                "app/ma.d": "static if (true) enum value = 7;\n"
                "import mb;\nenum v = observed;\n",
                "app/mb.d": "import ma;\n"
                "enum observed = __traits(compiles, ma.value) ? 81 : 80;\n",
            },
            "v", 81, id="root_import_runs_after_the_earlier_conditional",
        ),
        pytest.param(
            {
                "app/ma.d": "enum first = __traits(compiles, observed);\n"
                "static if (true) enum value = 7;\n"
                "import mb;\nenum v = observed;\n",
                "app/mb.d": "import ma;\n"
                "enum observed = __traits(compiles, ma.value) ? 81 : 80;\n",
            },
            "v", 80, id="early_root_lookup_keeps_the_inferred_constant",
        ),
        pytest.param(
            {
                "app/ma.d": 'mixin("static if (true) { enum value = 7; '
                'enum v = __traits(compiles, value) ? 81 : 80; }");\n',
            },
            "v", 81, id="conditional_declarations_are_ordered_inside_a_mixin",
        ),
        pytest.param(
            {
                "app/ma.d": "int f() { return is(typeof(aa)) ? 74 : 73; }\n"
                "enum v = f();\nimport mb;\n",
                "lib/mb.d": "static if (true) enum aa = 1;\n",
            },
            "v", 74, id="manifest_call_runs_at_the_later_value_use",
        ),
        pytest.param(
            {
                "app/ma.d": "int f() { return is(typeof(aa)) ? 74 : 73; }\n"
                "enum v = f();\nstatic if (v == 73) enum forced = true;\n"
                "import mb;\n",
                "lib/mb.d": "static if (true) enum aa = 1;\n",
            },
            "v", 73, id="manifest_call_runs_at_the_earlier_forced_value_use",
        ),
        pytest.param(
            {
                "app/ma.d": "int f(bool early) { return 80 + (early ? 1 : 0)\n"
                "    + (is(typeof(aa)) ? 2 : 0); }\n"
                "enum v = f(is(typeof(aa)));\nimport mb;\n",
                "lib/mb.d": "static if (true) enum aa = 1;\n",
            },
            "v", 82, id="manifest_call_reads_arguments_before_the_later_use",
        ),
        pytest.param(
            {
                "app/ma.d": "int f() { return is(typeof(aa)) ? 74 : 73; }\n"
                "enum v = f() + 1;\nimport mb;\n",
                "lib/mb.d": "static if (true) enum aa = 1;\n",
            },
            "v", 75, id="manifest_expression_runs_its_call_at_the_later_use",
        ),
        pytest.param(
            {
                "app/ma.d": "int f() { return is(typeof(aa)) ? 74 : 73; }\n"
                "enum observed = f() == 74 && true;\n"
                "enum skipped = false && missing;\nimport mb;\n",
                "lib/mb.d": "static if (true) enum aa = 1;\n",
            },
            "observed && !skipped ? 80 : 81", 80,
            id="manifest_logical_expression_reads_the_needed_operands",
        ),
        pytest.param(
            {
                "app/ma.d": "int f() { return is(typeof(aa)) ? 74 : 73; }\n"
                "enum v = [f(), 2];\nimport mb;\n",
                "lib/mb.d": "static if (true) enum aa = 1;\n",
            },
            "v[0] + v[1]", 76, id="manifest_array_evaluates_elements_at_its_use",
        ),
        pytest.param(
            {
                "app/ma.d": "struct S { static if (is(typeof(aa))) "
                "enum observed = 74; else enum observed = 73; }\n"
                "enum v = S.observed;\nimport mb;\n",
                "lib/mb.d": "import ma; private enum aa = 1;\n",
            },
            "v", 74, id="aggregate_condition_keeps_its_first_lookup_result",
        ),
        pytest.param(
            {
                "app/ma.d": "struct S { int value = is(typeof(.aa)) ? 74 : 73; }\n"
                "enum v = S.init.value;\nimport mb;\n",
                "lib/mb.d": "import ma; private enum aa = 1;\n",
            },
            "v", 74, id="field_initializer_keeps_its_first_lookup_result",
        ),
        pytest.param(
            {
                "app/a.d": "import mb;\n",
                "app/ma.d": "enum first = __traits(compiles, mb.observed);\n"
                "static if (true) enum value = 7;\n"
                "import mb;\nenum v = observed;\n",
                "lib/mb.d": "import ma;\n"
                "enum observed = __traits(compiles, ma.value) ? 81 : 80;\n",
            },
            "v", 80, id="early_library_lookup_keeps_the_inferred_constant",
        ),
        pytest.param(
            {
                "app/a.d": "import mb;\n",
                "app/mb.d": 'import ma; mixin("public import md : aa;");\n',
                "lib/ma.d": (
                    "static if (true) static if (true)\n"
                    "    enum warm = is(typeof(mb.aa));\n"
                    "import mb; import mc;\n"
                    "enum v = 80 + (warm ? 1 : 0) + (is(typeof(aa)) ? 2 : 0)"
                    " + (is(typeof(mc.aa)) ? 4 : 0);\n"
                ),
                "lib/mc.d": "import ma; static if (true) public import me : aa;\n",
                "lib/md.d": "enum int aa = 1; alias xy = aa;\n",
                "lib/me.d": "enum int aa = 1; alias xy = aa;\n",
            },
            "v", 86, id="earlier_lookup_survives_a_pending_root_mixin",
        ),
        pytest.param(
            {
                "app/ma.d": "import body;\nenum v = 80 + S.observed;\n",
                "lib/body.d": "struct S {\n"
                "    enum observed = __traits(compiles, S.item);\n"
                "    static if (true) int item;\n}\n",
            },
            "v", 80, id="imported_aggregate_checks_members_before_later_fields",
        ),
    ],
)
def test_name_uses_dmd_declaration_order(
    tmp_path: Path, runner: str, modules: dict[str, str],
    expression: str, expected: int,
) -> None:
    assert_ordered_value(tmp_path, runner, modules, expression, expected)


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
@pytest.mark.parametrize(
    "earlier, alias_declarations, uses_handle",
    [
        pytest.param("", "alias Handle = Word;\n", True, id="first_import"),
        pytest.param(
            "struct Earlier { int value; }\n"
            "auto inferred() { return Word.sizeof; }\n"
            "template Templated(T) { enum Templated = Word.sizeof; }\n",
            "alias Handle = Word;\n", True,
            id="earlier_declarations",
        ),
        pytest.param(
            "struct Earlier { int[typeof(sizes.probe).sizeof] value; }\n",
            "alias Handle = Word;\n", False,
            id="unused_selection_after_field_type_lookup",
        ),
        pytest.param(
            "struct Earlier { int[typeof(sizes.probe).sizeof] value; }\n",
            "alias Handle = Word*;\n", False,
            id="unused_pointer_type_after_field_type_lookup",
        ),
        pytest.param(
            "struct Earlier { int[typeof(sizes.probe).sizeof] value; }\n",
            "alias Handle = typeof(new int);\n", False,
            id="unused_allocation_type_after_field_type_lookup",
        ),
    ],
)
def test_selective_import_resolves_an_alias_after_its_provider(
    tmp_path: Path, runner: str, earlier: str,
    alias_declarations: str, uses_handle: bool,
) -> None:
    app = "import handles : Handle;\n"
    if uses_handle:
        app += (
            "int readHandle() {\n"
            "    Handle value;\n"
            "    return value == 0 ? 80 + value.sizeof : 81;\n"
            "}\n"
        )
    expression, expected = ("readHandle()", 88) if uses_handle else ("0", 0)
    assert_ordered_value(
        tmp_path,
        runner,
        {
            "app/ma.d": app,
            "lib/handles.d": earlier + "import sizes;\n" + alias_declarations,
            "lib/sizes.d": (
                "static if (true) alias Word = ulong;\nenum probe = 1;\n"
            ),
        },
        expression,
        expected,
    )


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
@pytest.mark.parametrize(
    "condition",
    [
        "is(Marker)",
        "present",
        "present == true",
        pytest.param("sizes.Marker.sizeof == 4", id="qualified_size"),
        pytest.param(
            '__traits(hasMember, sizes, "present")', id="module_has_member",
        ),
    ],
)
def test_unused_selective_import_can_depend_on_an_untraced_condition(
    tmp_path: Path, runner: str, condition: str,
) -> None:
    assert_ordered_value(
        tmp_path,
        runner,
        {
            "app/ma.d": "import handles : Handle;\n",
            "lib/handles.d": (
                "struct Earlier { int[typeof(sizes.probe).sizeof] value; }\n"
                "import sizes;\n"
                f"static if ({condition}) alias LocalWord = ulong;\n"
                "else alias LocalWord = ubyte;\n"
                "alias Handle = LocalWord;\n"
            ),
            "lib/sizes.d": (
                "static if (true) { alias Marker = int; enum present = true; }\n"
                "enum probe = 1;\n"
            ),
        },
        "0",
        0,
    )


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
def test_module_has_member_checks_declarations_and_properties(
    tmp_path: Path, runner: str,
) -> None:
    assert_ordered_value(
        tmp_path,
        runner,
        {
            "app/ma.d": (
                "import sizes;\n"
                'static assert(__traits(hasMember, sizes, "present"));\n'
                'static assert(__traits(hasMember, sizes, "hidden"));\n'
                "static assert(!__traits(compiles, sizes.hidden));\n"
                'static assert(!__traits(hasMember, sizes, "absent"));\n'
                'static assert(__traits(hasMember, sizes, "stringof"));\n'
                'static assert(__traits(hasMember, sizes, "mangleof"));\n'
                'static assert(!__traits(hasMember, sizes, "sizeof"));\n'
                'static assert(__traits(hasMember, sizes, "object"));\n'
            ),
            "lib/sizes.d": (
                "static if (true) enum present = 1;\n"
                "private enum hidden = 2;\n"
            ),
        },
        "0",
        0,
    )


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
@pytest.mark.parametrize(
    "template",
    [
        pytest.param(
            "template Pick(T, U = int) if (is(Marker)) { alias Pick = T; }\n",
            id="constraint",
        ),
        pytest.param(
            "template Pick(T, U = int) {\n"
            "    static if (is(Marker)) alias Pick = T;\n"
            "    else alias Pick = ubyte;\n"
            "}\n",
            id="body",
        ),
    ],
)
def test_unused_selective_import_preserves_a_later_template_request(
    tmp_path: Path, runner: str, template: str,
) -> None:
    assert_ordered_value(
        tmp_path,
        runner,
        {
            "app/ma.d": (
                "import handles : Handle;\n"
                "import sizes;\n"
                "import handles : Pick;\n"
                "int result() {\n"
                "    static assert(is(Pick!(int, int) == Pick!int));\n"
                "    return 80 + Pick!(int, int).sizeof;\n"
                "}\n"
            ),
            "lib/handles.d": (
                "struct Earlier { int[typeof(sizes.probe).sizeof] value; }\n"
                "import sizes;\n"
                + template
                + "alias Handle = Pick!int;\n"
            ),
            "lib/sizes.d": (
                "static if (true) alias Marker = int;\nenum probe = 1;\n"
            ),
        },
        "result()",
        84,
    )


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
def test_selective_import_leaves_unused_template_defaults_for_instantiation(
    tmp_path: Path, runner: str,
) -> None:
    assert_ordered_value(
        tmp_path,
        runner,
        {
            "app/ma.d": (
                "import handles : pick;\n"
                "int result() { return 80 + pick; }\n"
            ),
            "lib/handles.d": (
                "template Earlier(T) { alias Earlier = T; }\n"
                "void unused(T)(string caller = __FUNCTION__,\n"
                "    string pretty = __PRETTY_FUNCTION__,\n"
                "    string path = __FILE_FULL_PATH__,\n"
                "    string moduleName = __MODULE__) {}\n"
                "enum pick = 3;\n"
            ),
        },
        "result()",
        83,
    )


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
def test_selective_import_can_move_a_core_lifetime_value(
    tmp_path: Path, runner: str,
) -> None:
    assert_ordered_value(
        tmp_path,
        runner,
        {
            "app/ma.d": (
                "import core.lifetime : move;\n"
                "int result() { int n = 37; return move(n); }\n"
            ),
        },
        "result()",
        37,
    )


def assert_ordered_value(
    tmp_path: Path, runner: str, modules: dict[str, str],
    expression: str, expected: int,
) -> None:
    for name, declarations in modules.items():
        path = Path(name)
        write(tmp_path / path, f"module {path.stem};\n" + declarations)
    write(
        tmp_path / "app" / "app.d",
        "module app;\nimport ma;\n"
        f"int main() {{ return {expression}; }}\n",
    )
    if runner == "native":
        sources = sorted(str(path) for path in (tmp_path / "app").rglob("*.d"))
        result = run_native(tmp_path, ["-Iapp", "-Ilib"], sources)
    else:
        option = (
            "--frontend=fused" if runner == "fused" else f"--backend={runner}"
        )
        result = run_sb(option, "-I", "lib", "app", cwd=tmp_path)

    assert result.returncode == expected, output(result)
    assert result.stderr == "", output(result)


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
def test_unused_selective_import_can_name_a_library_mixin_alias(
    tmp_path: Path, runner: str,
) -> None:
    assert_ordered_value(
        tmp_path,
        runner,
        {
            "app/ma.d": "import handles : Handle;\n",
            "lib/handles.d": 'mixin("alias Word = ulong;");\n'
            "alias Handle = Word;\n",
        },
        "0",
        0,
    )


# Compile-time execution cannot read a mutable static variable.
@pytest.mark.parametrize("runner", ["native", *FILE_BACKENDS, "fused"])
def test_mutable_initializer_runs_after_the_import(
    tmp_path: Path, runner: str,
) -> None:
    assert_ordered_value(
        tmp_path,
        runner,
        {
            "app/ma.d": "int v = is(typeof(value)) ? 74 : 73;\nimport mb;\n",
            "lib/mb.d": "static if (true) enum value = 1;\n",
        },
        "v",
        74,
    )


# An inferred manifest constant gets its type from its initializer. An explicit
# type lets D check the initializer after it has added the conditional members.
@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
@pytest.mark.parametrize(
    "declarations, expected",
    [
        pytest.param(
            "enum result = __traits(compiles, S.value);\n"
            "static if (true) int value;", 80,
            id="inferred_type_before_field",
        ),
        pytest.param(
            "enum int result = __traits(compiles, S.value);\n"
            "static if (true) enum value = 7;", 81,
            id="explicit_type_after_constant",
        ),
        pytest.param(
            "static if (true) {\n"
            "    enum result = __traits(compiles, S.value);\n"
            "    enum value = 7;\n}", 81,
            id="inferred_initializer_sees_its_branch_members",
        ),
        pytest.param(
            "static if (true) {\n"
            "    enum result = __traits(compiles, value);\n"
            "    alias value = int;\n}", 81,
            id="plain_lookup_sees_its_branch_alias",
        ),
        pytest.param(
            "enum int result = __traits(compiles, value);\n"
            "static if (true) static int value;", 81,
            id="explicit_initializer_sees_a_later_branch_member",
        ),
        pytest.param(
            "static if (true) {\n"
            "    enum int result = is(typeof(value));\n"
            "    alias value = int;\n}", 80,
            id="typeof_on_a_type_alias_in_the_selected_branch",
        ),
        pytest.param(
            "static if (true) {\n"
            "    enum result = __traits(compiles, S.choose(1));\n"
            "    static int choose(string value) { return 0; }\n"
            "} else {\n"
            "    static int choose(int value) { return 1; }\n}", 80,
            id="forward_lookup_ignores_the_unselected_overload",
        ),
    ],
)
def test_aggregate_member_uses_declaration_order(
    tmp_path: Path, runner: str, declarations: str, expected: int,
) -> None:
    source = tmp_path / "app" / "app.d"
    write(
        source,
        "module app;\nstruct S {\n"
        f"{declarations}\n"
        "}\nint main() { return 80 + S.result; }\n",
    )
    if runner == "native":
        result = run_native(tmp_path, sources=[str(source)])
    else:
        option = (
            "--frontend=fused" if runner == "fused" else f"--backend={runner}"
        )
        result = run_sb(option, "app", cwd=tmp_path)

    assert result.returncode == expected, output(result)
    assert result.stderr == "", output(result)


# The members of a struct are those with a name in the program: a unit test has a
# name that only the compiler knows, and a name that an import binds is not a
# member.
@pytest.mark.parametrize("is_imported", [False, True], ids=["root", "library"])
@pytest.mark.parametrize("trait", ["allMembers", "derivedMembers"])
@pytest.mark.parametrize(
    "member",
    [
        "unittest { }",
        "@safe pure unittest { } unittest { }",
        "version (all) { unittest { } }",
        "import other : one;",
    ],
)
def test_members_of_a_struct_have_a_name_in_the_program(
    tmp_path: Path, member: str, trait: str, is_imported: bool,
) -> None:
    struct = f"struct S {{ int a; {member} int c; }}\n"
    write(tmp_path / "lib" / "other.d", "module other;\nenum one = 1;\n")
    write(
        tmp_path / "lib" / "lib.d",
        "module lib;\n" + (struct if is_imported else ""),
    )
    write(
        tmp_path / "app" / "app.d",
        "module app;\nimport lib;\n"
        + ("" if is_imported else struct)
        + f"unittest {{ enum num = __traits({trait}, S).length; "
        + "assert(num == 2); }\nint main() { return 0; }\n",
    )

    for frontend in ("dmd", "fused"):
        result = run_sb(
            f"--frontend={frontend}", "-I", "lib", "app", cwd=tmp_path
        )
        assert result.returncode == 0, output(result)


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
def test_member_reflection_visits_active_branches_in_source_order(
    tmp_path: Path, runner: str,
) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;
        struct S {
            int first;
            void overloaded(int) {}
            version (all) {
                unittest {}
                version (none) {
                    int hidden;
                } else {
                    int middle;
                }
            } else {
                int otherHidden;
            }
            void overloaded(string) {}
            int last;
        }
        alias All = __traits(allMembers, S);
        alias Own = __traits(derivedMembers, S);
        static assert(All.length == 4);
        static assert(All[0] == "first" && All[1] == "overloaded");
        static assert(All[2] == "middle" && All[3] == "last");
        static assert(Own.length == All.length);
        static assert(Own[0] == All[0] && Own[1] == All[1]);
        static assert(Own[2] == All[2] && Own[3] == All[3]);
        void main() {}
        """,
    )
    result = (
        run_sb("--frontend=fused", "app", cwd=tmp_path)
        if runner == "fused" else run_app(tmp_path, runner)
    )

    assert result.returncode == 0, output(result)


# dmd counts some names while it parses, first those of the root modules. So each
# of these changes the name of the class in the imported module, also when
# nothing uses the function that has it.
@pytest.mark.parametrize("is_added", [True, False], ids=["added", "removed"])
@pytest.mark.parametrize(
    "numbered",
    [
        "void f() { alias k = x => x; }",
        "void f() { alias k = (x, int y) { return x; }; }",
        "void f() { auto o = new class {}; }",
        "void f() { struct S { int a : 3; int : 5; } }",
        "void f() { struct S { invariant { } } }",
        "void f(T)() { alias k = x => x; }",
        "void f() { version (none) { alias k = x => x; } }",
        "version (none) void f() { alias k = x => x; }",
        "version (none) class C { void f() { alias k = x => x; } }",
        "version (none) { class C { void f() { alias k = x => x; } } }",
    ],
)
def test_edit_of_a_name_that_dmd_counts(
    tmp_path: Path, numbered: str, is_added: bool,
) -> None:
    without = re.sub(
        r"alias k = .*?;( };)?|auto o = new class {};|int : 5;|invariant { }",
        "",
        numbered,
    )
    assert without != numbered
    module = "module m;\nauto o() { return new class {}; }\n"
    name = "typeof(o()).stringof"
    before, after = (without, numbered) if is_added else (numbered, without)
    program = EditedProgram(
        tmp_path,
        EditPair(
            f"import m;\n{before}" + MAIN, "", "",
            {"m.d": module + f"pragma(msg, {name});\n"},
        ),
    )
    found = re.search(r"__anonclass\d+", output(program.run("dmd")))
    assert found
    write(
        tmp_path / "lib" / "m.d",
        module + f'static assert({name} == "{found[0]}", "other number");\n',
    )
    program.run("fused")
    assert program.record()

    program.write_app(f"import m;\n{after}" + MAIN)
    result = program.run("fused")

    assert result.returncode != 0
    assert "other number" in output(result)


# The text of an imported file decides, not its time stamp.
def test_touch_of_an_imported_module_needs_no_check(tmp_path: Path) -> None:
    program = EditedProgram(
        tmp_path, EditPair(SMALL_APP, "", "", SMALL_LIBRARY)
    )
    program.run("fused")
    record = program.record()
    assert record

    os.utime(tmp_path / "lib" / "lib.d", (1, 1))
    result = program.run("fused")

    assert result.returncode == 0, output(result)
    assert program.record() == record


def test_edit_of_an_imported_module_needs_a_check(tmp_path: Path) -> None:
    program = EditedProgram(
        tmp_path, EditPair(SMALL_APP, "", "", SMALL_LIBRARY)
    )
    program.run("fused")

    write(tmp_path / "lib" / "lib.d", SMALL_LIBRARY["lib.d"] + 'int x = "s";\n')
    result = program.run("fused")

    assert result.returncode != 0
    assert "cannot implicitly convert" in output(result)


def test_concatenation_keeps_shared_slice_qualification(tmp_path: Path) -> None:
    write(
        tmp_path / "app" / "app.d",
        r"""
        module app;
        import core.stdc.stdio: printf;
        struct Part { string text = "ab"; }
        static immutable Part fixedValue;
        shared string sharedValue = "cd";
        auto joinForward() { return fixedValue.text ~ sharedValue; }
        auto joinReverse() { return sharedValue ~ fixedValue.text; }
        int choose(string) { return 1; }
        int choose(const(char)[]) { return 2; }
        int choose(wstring) { return 3; }
        int choose(char[]) { return 4; }
        int choose(int[]) { return 5; }
        int choose(const(int)[]) { return 6; }
        int chooseReversed(const(int)[]) { return 6; }
        int chooseReversed(int[]) { return 5; }
        int chooseReversed(char[]) { return 4; }
        int chooseReversed(wstring) { return 3; }
        int chooseReversed(const(char)[]) { return 2; }
        int chooseReversed(string) { return 1; }
        int fromRuntimeFirst(string) { return 1; }
        int fromRuntimeFirst(wstring) { return 2; }
        int fromLiteralFirst(wstring) { return 2; }
        int fromLiteralFirst(string) { return 1; }
        int chooseShared(string) { return 1; }
        int chooseShared(shared(string)) { return 2; }
        int chooseSharedReversed(shared(string)) { return 2; }
        int chooseSharedReversed(string) { return 1; }
        void show(string type) {
            printf("%.*s\n", cast(int) type.length, type.ptr);
        }
        void main() {
            show(typeof(joinForward()).mangleof);
            show(typeof(joinReverse()).mangleof);
            show(typeof(null ~ sharedValue).mangleof);
            show(typeof(sharedValue ~ null).mangleof);
            auto result = joinForward();
            printf("%.*s\n", cast(int) result.length, result.ptr);
            printf("%d %d\n", choose(joinForward()),
                chooseReversed(joinForward()));
            printf("%d %d\n", choose(joinReverse()),
                chooseReversed(joinReverse()));
            printf("%d %d\n", chooseShared(joinForward()),
                chooseSharedReversed(joinForward()));
            printf("%d %d\n", fromRuntimeFirst(joinReverse()),
                fromRuntimeFirst("literal"));
            printf("%d %d\n", fromLiteralFirst("literal"),
                fromLiteralFirst(joinReverse()));
        }
        """,
    )

    native = run_native_app(tmp_path)
    fused = run_sb("--frontend=fused", "app", cwd=tmp_path)

    assert native.returncode == 0, output(native)
    assert fused.returncode == 0, output(fused)
    assert guest_lines(fused) == guest_lines(native)


def test_concatenation_reads_character_array_field_initializers(
    tmp_path: Path,
) -> None:
    write(
        tmp_path / "app" / "app.d",
        r"""
        module app;
        struct First { char[] letters = ['a']; }
        class Second { char[] letters = ['b']; }
        immutable First first;
        auto readFirst(string suffix) { return first.letters ~ suffix; }
        auto readSecond(Second second, string suffix) {
            return second.letters ~ suffix;
        }
        void main() {
            assert(readFirst("x") == "ax");
            assert(readSecond(new Second, "y") == "by");
        }
        """,
    )

    native = run_native_app(tmp_path)
    fused = run_sb("--frontend=fused", "app", cwd=tmp_path)

    assert native.returncode == 0, output(native)
    assert fused.returncode == 0, output(fused)


def test_gshared_const_with_immutable_indirections_keeps_safety(tmp_path: Path) -> None:
    write(
        tmp_path / "app" / "app.d",
        r"""
        module app;
        import core.stdc.stdio: printf;
        __gshared const text = "abc";
        __gshared const(int[]) elements;
        __gshared int number;
        auto readText() { return text; }
        auto readElements() { return elements; }
        auto readNumber() { return number; }
        void show(string name) {
            printf("%.*s\n", cast(int) name.length, name.ptr);
        }
        void main() {
            show(readText.mangleof);
            show(readElements.mangleof);
            show(readNumber.mangleof);
        }
        """,
    )

    native = run_native_app(tmp_path)
    fused = run_sb("--frontend=fused", "app", cwd=tmp_path)

    assert native.returncode == 0, output(native)
    assert fused.returncode == 0, output(fused)
    assert guest_lines(fused) == guest_lines(native)


def test_const_local_aggregates_keep_their_storage(tmp_path: Path) -> None:
    write(
        tmp_path / "app" / "app.d",
        r"""
        module app;

        struct Point {
            int x;
            int y;
        }

        static immutable letters = ['a', 'b'];

        int length() {
            immutable(char)[2] start = "ab";
            return cast(int) (start ~ *&letters).length;
        }

        int main() {
            const char[2] chars = "\u00e9";
            static if (chars[0] != 0xc3)
                static assert(false);
            @(chars[0]) int tagged;
            static assert(__traits(getAttributes, tagged)[0] == 0xc3);
            const Point point = Point(3, 4);
            static if (point.x != 3)
                static assert(false);
            assert(point.y == 4);
            assert(&point.x is cast(const(int)*) &point);
            assert(chars[0] == 0xc3);
            assert(&chars[0] is chars.ptr);
            assert(length() == 4);
            return 0;
        }
        """,
    )

    native = run_native_app(tmp_path)
    fused = run_sb("--frontend=fused", "app", cwd=tmp_path)

    assert native.returncode == 0, output(native)
    assert fused.returncode == 0, output(fused)


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
def test_foreach_hooks_are_virtual_methods(tmp_path: Path, runner: str) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;

        class Sequence {
            int opApply(int value) { return value + 1; }
            int opApplyReverse(int value) { return value - 1; }
        }

        class OtherSequence : Sequence {
            override int opApply(int value) { return value + 2; }
        }

        void main() {
            Sequence items = new OtherSequence;
            assert(items.opApply(3) == 5);
            assert(items.opApplyReverse(3) == 2);
        }
        """,
    )

    result = (
        run_sb("--frontend=fused", "app", cwd=tmp_path)
        if runner == "fused" else run_app(tmp_path, runner)
    )

    assert result.returncode == 0, output(result)


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
def test_compound_assignment_calls_member_template(
    tmp_path: Path, runner: str,
) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;

        struct Counter {
            int total;

            ref Counter opOpAssign(string op : "~", T)(T delta) {
                total = total * 10 + delta;
                return this;
            }

            int opOpAssign(string op : "+")(int delta) {
                total += delta;
                return total + 100;
            }
        }

        ref Counter receiver(ref Counter value, ref int order) {
            order = order * 10 + 1;
            return value;
        }

        int argument(ref int order) {
            order = order * 10 + 2;
            return 2;
        }

        void main() {
            Counter value;
            int order;
            (receiver(value, order) ~= argument(order)) ~= 3;
            assert(order == 12);
            assert(value.total == 23);
            assert((value += 2) == 125);
            assert(value.total == 25);
        }
        """,
    )

    result = (
        run_sb("--frontend=fused", "app", cwd=tmp_path)
        if runner == "fused" else run_app(tmp_path, runner)
    )

    assert result.returncode == 0, output(result)


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
def test_index_and_slice_member_calls(tmp_path: Path, runner: str) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;

        struct Store {
            int[] values;
            int dollarReads;
            int indexReads;

            ref int opIndex(size_t i) {
                ++indexReads;
                return values[i];
            }
            inout(int)[] opSlice() inout { return values; }
            int[] opSlice(size_t first, size_t end) {
                return values[first .. end];
            }
            size_t limit() {
                ++dollarReads;
                return values.length;
            }
            alias opDollar = limit;
        }

        struct Both {
            int opIndex() { return 7; }
            int opSlice() { return 9; }
        }

        struct SafeSlice {
            int opIndex() @system { return 7; }
            int opSlice() @safe { return 9; }
        }

        @safe int readSafeSlice() {
            SafeSlice store;
            return store[];
        }

        struct SlicePlace {
            int[] values;
            ref int[] opSlice() { return values; }
        }

        ref Store receiver(ref Store value, ref int reads) {
            ++reads;
            return value;
        }

        void main() {
            Store store;
            store.values = [3, 4, 5];
            assert(store[] == [3, 4, 5]);
            assert(store[1 .. 3] == [4, 5]);
            store[1] = 6;
            store[$ - 1] += 2;
            store[0];
            assert(store.indexReads == 3);
            int seen;
            assert(receiver(store, seen)[$ - 2 .. $] == [6, 7]);
            assert(seen == 1);
            assert(store.dollarReads == 2);
            const copy = store;
            assert(copy[] == [3, 6, 7]);

            Both both;
            assert(both[] == 7);
            assert(readSafeSlice() == 9);
            SlicePlace place;
            place.values = [3, 4];
            place[] = [1, 2, 3];
            assert(place.values == [1, 2, 3]);
        }
        """,
    )

    result = (
        run_sb("--frontend=fused", "app", cwd=tmp_path)
        if runner == "fused" else run_app(tmp_path, runner)
    )

    assert result.returncode == 0, output(result)


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
def test_constructor_preconditions_run_before_construction(
    tmp_path: Path, runner: str,
) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;

        struct Record {
            int member = 4;
            this(int value)
            in {
                start: assert(member == 4);
            }
            in {
                assert(value > 0);
            } body {
                start: member = value;
            }
        }

        class Base {
            int member = 4;
            this() { member = 5; }
        }

        class Derived : Base {
            this(int value)
            in {
                assert(member == 4);
                assert(value > 0);
            } do {
                assert(member == 5);
                member = value;
            }
        }

        void main() {
            auto record = Record(2);
            auto derived = new Derived(3);
            assert(record.member == 2);
            assert(derived.member == 3);
        }
        """,
    )

    result = (
        run_sb("--frontend=fused", "app", cwd=tmp_path)
        if runner == "fused" else run_app(tmp_path, runner)
    )

    assert result.returncode == 0, output(result)


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
def test_failed_block_precondition_stops_function_body(
    tmp_path: Path, runner: str,
) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;
        import core.stdc.stdio: puts;

        void call(int value)
        in {
            assert(value > 0, "precondition failed");
        } do {
            puts("function body ran");
        }

        void main() { call(0); }
        """,
    )

    result = (
        run_sb("--frontend=fused", "app", cwd=tmp_path)
        if runner == "fused" else run_app(tmp_path, runner)
    )

    assert result.returncode != 0, output(result)
    assert "precondition failed" in output(result)
    assert "function body ran" not in result.stdout


# DMD's CTFE interpreter reports ambiguous virtual methods in this case.
@pytest.mark.parametrize("runner", [*PROGRAM_BACKENDS, "fused"])
def test_future_method_keeps_its_virtual_slot(
    tmp_path: Path, runner: str,
) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;

        class Base {
            @__future int value() { return 1; }
        }

        class Derived : Base {
            int value() { return 2; }
        }

        class Final : Derived {
            override int value() { return 3; }
        }

        static assert(__traits(isFuture, Base.value));
        static assert(!__traits(isFuture, Derived.value));

        void main() {
            auto last = new Final;
            Base first = last;
            Derived middle = last;
            assert(first.value() == 1);
            assert(middle.value() == 3);
        }
        """,
    )

    result = (
        run_sb("--frontend=fused", "app", cwd=tmp_path)
        if runner == "fused" else run_app(tmp_path, runner)
    )

    assert result.returncode == 0, output(result)


def test_throw_statement_runs_finally(tmp_path: Path) -> None:
    write(
        tmp_path / "app" / "main.d",
        """
        module app;
        import core.stdc.stdio: puts;

        int main() {
            try {
                throw new Exception("throw probe");
            } finally {
                puts("finally");
            }
        }
        """,
    )

    native = run_native_app(tmp_path)
    fused = run_sb("--frontend=fused", "app", cwd=tmp_path)

    for result in (native, fused):
        assert result.returncode == 1, output(result)
        assert "throw probe" in result.stderr
        assert guest_lines(result) == ["finally"]


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
def test_alias_this_forwards_to_the_field_receiver(
    tmp_path: Path, runner: str,
) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;

        struct Inner {
            int number;
            void put(int n) { number += n; }
            int observe() { return number; }
            int observe() const { return number + 100; }
            int direct() const { return 42; }
        }

        struct Middle {
            Inner inner;
            alias this = inner;
        }

        struct Outer {
            Middle middle;
            alias middle this;
            this(int number) { this.middle.inner.number = number; }
            int direct() const { return -1; }
        }

        struct Pointer {
            Inner* inner;
            alias inner this;
        }

        class Base {
            Inner inner;
            alias inner this;
        }

        class Derived : Base {}

        struct CycleA { CycleB* next; alias next this; }
        struct CycleB { CycleA* next; alias next this; }

        static assert(__traits(getAliasThis, Outer)[0] == "middle");
        static assert(__traits(hasMember, Outer, "observe"));
        static assert(!__traits(compiles, CycleA.init.missing));

        void main() {
            Outer value = Outer(2);
            value.put(11);
            assert(value.middle.inner.number == 13);
            const Outer* view = &value;
            assert(view.observe() == 113);
            assert(view.direct() == -1);
            Pointer through = Pointer(&value.middle.inner);
            through.put(3);
            assert(value.observe() == 16);

            auto child = new Derived;
            child.put(8);
            assert(child.number == 8);
        }
        """,
    )

    result = (
        run_sb("--frontend=fused", "app", cwd=tmp_path)
        if runner == "fused" else run_app(tmp_path, runner)
    )

    assert result.returncode == 0, output(result)


def test_throw_statement_can_reach_a_return_on_another_path(
    tmp_path: Path,
) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;

        int recoverable(bool fails, Exception exception) {
            if (fails)
                throw exception;
            return 42;
        }

        void fatal(bool fails, const(Error) exception) nothrow {
            if (fails)
                throw exception;
        }

        void main() {
            fatal(false, null);
            assert(recoverable(false, null) == 42);
        }
        """,
    )

    native = run_native_app(tmp_path)
    fused = run_sb("--frontend=fused", "app", cwd=tmp_path)

    assert native.returncode == 0, output(native)
    assert fused.returncode == 0, output(fused)


def test_debug_throw_in_nothrow_function(tmp_path: Path) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;
        debug = Active;

        void call() nothrow {
            debug (Active) throw new Exception("debug only");
        }

        void main() { call(); }
        """,
    )

    native = run_native_app(tmp_path)
    fused = run_sb("--frontend=fused", "app", cwd=tmp_path)

    for result in (native, fused):
        assert result.returncode == 1, output(result)
        assert "debug only" in result.stderr


@pytest.mark.parametrize("frontend", ["dmd", "fused"])
def test_throw_in_nothrow_function_reports_diagnostic(
    tmp_path: Path, frontend: str,
) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;

        void call() nothrow {
            throw new Exception("ordinary");
        }

        void main() { call(); }
        """,
    )

    result = run_sb(f"--frontend={frontend}", "app", cwd=tmp_path)

    assert result.returncode == 1, output(result)
    assert "may throw but is marked as `nothrow`" in result.stderr


@pytest.mark.parametrize(
    "is_direct", [True, False], ids=["direct-allocation", "existing-object"],
)
def test_fused_dip1008_throw_checks_the_allocation(
    tmp_path: Path, is_direct: bool,
) -> None:
    write(
        tmp_path / "app" / "dub.sdl",
        """
        name "throw-preview"
        targetType "executable"
        dflags "-preview=dip1008"
        configuration "unittest" {
            targetType "executable"
            mainSourceFile "source/app.d"
        }
        """,
    )
    throwing = (
        'throw new Exception("preview raised");' if is_direct
        else 'auto exception = new Exception("preview raised"); throw exception;'
    )
    write(
        tmp_path / "app" / "source" / "app.d",
        f"""
        module app;
        import core.stdc.stdio: puts;

        void main() {{
            try {{
                {throwing}
            }} finally {{
                puts("ran finally");
            }}
        }}
        """,
    )

    result = run_sb("--frontend=fused", "app", cwd=tmp_path)

    assert result.returncode == 1, output(result)
    if is_direct:
        assert "a throw that allocates with `-preview=dip1008`" in result.stderr
        assert guest_lines(result) == []
    else:
        assert "preview raised" in result.stderr
        assert guest_lines(result) == ["ran finally"]


def write(path: Path, text: str = "") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def output(result: subprocess.CompletedProcess[str]) -> str:
    return result.stdout + result.stderr


def run_sb(
    *args: str,
    cwd: Path,
    env: dict[str, str] | None = None,
    timeout_seconds: int = 120,
    stack_bytes: int | None = None,
) -> subprocess.CompletedProcess[str]:
    def limit_stack() -> None:
        resource.setrlimit(resource.RLIMIT_STACK, (stack_bytes, stack_bytes))

    return subprocess.run(
        [sb_path(), *args],
        capture_output=True,
        check=False,
        text=True,
        timeout=timeout_seconds,
        cwd=cwd,
        env=None if env is None else {**os.environ, **env},
        preexec_fn=None if stack_bytes is None else limit_stack,
    )


def run_bench(
    *args: str,
    cwd: Path,
    timeout_seconds: int = 120,
) -> subprocess.CompletedProcess[str]:
    bench = os.path.join(os.getcwd(), "bin", "bench")
    if not os.path.exists(bench):
        pytest.fail("bin/bench does not exist; run `ninja bin/bench` first")

    return subprocess.run(
        [bench, *args],
        capture_output=True,
        check=False,
        text=True,
        timeout=timeout_seconds,
        cwd=cwd,
    )


def sb_path() -> str:
    sb = os.path.join(os.getcwd(), "bin", "sb")
    if not os.path.exists(sb):
        pytest.fail("bin/sb does not exist; run `ninja bin/sb` first")

    return sb


def write_plain_recipe(root: Path, name: str) -> None:
    (root / name).mkdir()
    (root / name / "dub.sdl").write_text(f'name "{name}"\n')


# A plain package name with a cache record fails its test and the record goes,
# a name from `dub_name` is not a failure, and a record that was there before
# the test began stays.
def test_plain_dub_name_with_a_cache_record_is_reported(
    tmp_path: Path,
) -> None:
    plain = f"plain-name-check-{secrets.token_hex(6)}"
    kept = f"kept-name-check-{secrets.token_hex(6)}"
    safe = dub_name("safe-name-check")
    cache = Path.home() / ".dub" / "cache"
    for name in (plain, kept, safe):
        write_plain_recipe(tmp_path, name)
        (cache / name / "~master").mkdir(parents=True)
    try:
        messages = delete_plain_dub_names(tmp_path, before={kept})
        assert len(messages) == 2
        assert {n for n in (plain, kept, safe)
                if any(n in m for m in messages)} == {plain, kept}
        assert not (cache / plain).exists()
        assert (cache / kept).is_dir()
        forget_dub_names()
        assert not (cache / safe).exists()
    finally:
        for name in (plain, kept):
            shutil.rmtree(cache / name, ignore_errors=True)


# A recipe that is JSON but not an object has no package name.
def test_recipe_that_is_not_a_json_object_has_no_package_name(
    tmp_path: Path,
) -> None:
    (tmp_path / "package.json").write_text("[]")

    assert delete_plain_dub_names(tmp_path, before=set()) == []


# The autouse fixture of conftest.py makes the check fail the test.
def test_fixture_fails_a_test_with_a_plain_dub_name(
    pytester: pytest.Pytester,
) -> None:
    plain = f"plain-fixture-check-{secrets.token_hex(6)}"
    cache = Path.home() / ".dub" / "cache"
    pytester.makeconftest((Path(__file__).parent / "conftest.py").read_text())
    pytester.makepyfile(
        f"""
        from pathlib import Path

        def test_plain_name(tmp_path):
            (tmp_path / "dub.sdl").write_text('name "{plain}"\\n')
            (Path.home() / ".dub" / "cache" / "{plain}" / "~master").mkdir(
                parents=True)
        """
    )
    try:
        result = pytester.runpytest_inprocess("-p", "no:xdist")
        result.assert_outcomes(passed=1, errors=1)
        assert plain in result.stdout.str()
        assert not (cache / plain).exists()
    finally:
        shutil.rmtree(cache / plain, ignore_errors=True)


@pytest.mark.parametrize("runner", ["native", *BACKENDS, "fused"])
def test_aggregate_template_mixin_declarations(
    tmp_path: Path, runner: str,
) -> None:
    write(
        tmp_path / "app" / "mixins.d",
        """
        module mixins;

        mixin template Checked(T) {
            static assert(T.sizeof == int.sizeof);
            enum injected = 11;
        }

        mixin template Nested(T) {
            mixin Checked!T;
        }
        """,
    )
    write(
        tmp_path / "app" / "app.d",
        """
        module app;
        import mixins: Checked, Nested;

        struct Sample {
            int first;
            version (all) { mixin Nested!Sample named; }
            enum last = injected + 2;
        }

        struct Shadow {
            int field;
            mixin Nested!Shadow;
            enum injected = 17;
        }

        static assert(Sample.injected == 11);
        static assert(Sample.named.injected == 11);
        static assert(Sample.last == 13);
        static assert(Shadow.injected == 17);
        static assert(Sample.sizeof == int.sizeof);
        alias Names = __traits(allMembers, Sample);
        alias Own = __traits(derivedMembers, Sample);
        static assert(Names.length == 3 && Own.length == 3);
        static assert(Names[0] == "first" && Own[0] == Names[0]);
        static assert(Names[1] == "injected" && Own[1] == Names[1]);
        static assert(Names[2] == "last" && Own[2] == Names[2]);

        void main() {}
        """,
    )
    result = (
        run_sb("--frontend=fused", "app", cwd=tmp_path)
        if runner == "fused" else run_app(tmp_path, runner)
    )

    assert result.returncode == 0, output(result)


_LOCAL_TYPE_SHOW_D = r"""
        module app;
        import core.stdc.stdio: printf;

        void show(string label, string text) {
            printf("%.*s: %.*s\n",
                cast(int) label.length, label.ptr,
                cast(int) text.length, text.ptr);
        }

        void showInfo(string label, Object info) {
            show(label, info.toString());
        }
"""


def _assert_fused_matches_dmd(
    tmp_path: Path,
    source: str,
    *,
    compare_dmd_frontend: bool = True,
) -> None:
    write(tmp_path / "app" / "app.d", _LOCAL_TYPE_SHOW_D + source)

    native = run_native_app(tmp_path)
    fused = run_sb("--frontend=fused", "app", cwd=tmp_path)
    fused_no_jit = run_sb("--frontend=fused", "--no-jit", "app", cwd=tmp_path)

    assert native.returncode == 0, output(native)
    assert fused.returncode == 0, output(fused)
    assert fused_no_jit.returncode == 0, output(fused_no_jit)
    assert guest_lines(fused) == guest_lines(native)
    assert guest_lines(fused_no_jit) == guest_lines(native)
    if compare_dmd_frontend:
        dmd = run_sb("--frontend=dmd", "app", cwd=tmp_path)
        assert dmd.returncode == 0, output(dmd)
        assert guest_lines(fused) == guest_lines(dmd)


def test_local_type_mangling_in_functions_matches_dmd(tmp_path: Path) -> None:
    _assert_fused_matches_dmd(
        tmp_path,
        r"""
        struct Box(T) { T value; }

        void plain() {
            struct Local {
                int x;
                int method() { return x; }
                static int sv = 1;
                struct Inner { int y; }
            }
            union Choice { int a; long b; }
            static class StaticClass {
                int c;
                int method() { return c; }
            }
            enum Color { red, blue }

            Local.sv += 4;
            assert(Local.sv == 5);
            show("plain.Local", Local.mangleof);
            show("plain.Local.method", Local.method.mangleof);
            show("plain.Local.Inner", Local.Inner.mangleof);
            show("plain.Box!Local", Box!Local.mangleof);
            show("plain.Choice", Choice.mangleof);
            show("plain.Box!Choice", Box!Choice.mangleof);
            show("plain.StaticClass", StaticClass.mangleof);
            show("plain.StaticClass.method", StaticClass.method.mangleof);
            show("plain.Box!StaticClass", Box!StaticClass.mangleof);
            show("plain.Color", Color.mangleof);
            show("plain.Box!Color", Box!Color.mangleof);
        }

        string explicitAttrs() @safe pure nothrow @nogc {
            struct S { int x; }
            return S.mangleof;
        }

        auto autoFn() {
            struct Local { int x; }
            enum inside = Local.mangleof;
            static assert(inside.length > 0);
            return Local(7);
        }

        string tmplFn(T)(T value) {
            struct S {
                T x;
                T get() { return x; }
                static T id(T v) { return v; }
            }
            return S.mangleof ~ " | " ~ S.get.mangleof ~ " | " ~ S.id.mangleof;
        }

        string tmplExplicit(T)(T value) @safe pure nothrow @nogc {
            struct S { T x; }
            return S.mangleof;
        }

        void nestedAndPure() {
            int cap = 1;
            void inner() {
                struct S { int x; }
                show("nested.inner.S", S.mangleof);
            }
            static void staticInner() {
                struct S { int x; }
                show("nested.staticInner.S", S.mangleof);
            }
            struct Capturing {
                int get() { return cap; }
            }
            show("nested.Capturing", Capturing.mangleof);
            show("nested.Capturing.get", Capturing.get.mangleof);
            inner();
            staticInner();
        }

        string pureOuterInner() pure {
            string inner() {
                struct S { int x; }
                return S.mangleof;
            }
            return inner();
        }

        class Base {
            string run() @safe pure nothrow @nogc { return ""; }
        }

        class Derived : Base {
            override string run() {
                struct S { int x; }
                return S.mangleof;
            }
        }

        class DerivedSafe : Base {
            override string run() @safe {
                struct S { int x; }
                return S.mangleof;
            }
        }

        struct WithReturnThis {
            int* ptr;
            int retInt(out string m) return {
                struct S { int x; }
                m = S.mangleof;
                return 1;
            }
            int mScope(out string m) scope {
                struct S { int y; }
                m = S.mangleof;
                return 1;
            }
            int mRetScope(out string m) return scope {
                struct S { int y; }
                m = S.mangleof;
                return 1;
            }
            int mScopeRet(out string m) scope return {
                struct S { int y; }
                m = S.mangleof;
                return 1;
            }
        }

        struct NoPtr {
            int x;
            int mScope(out string m) scope {
                struct S { int y; }
                m = S.mangleof;
                return 1;
            }
            int mRet(out string m) return {
                struct S { int y; }
                m = S.mangleof;
                return 1;
            }
            int mRetScope(out string m) return scope {
                struct S { int y; }
                m = S.mangleof;
                return 1;
            }
            ref int mRetScopeRef(out string m) return scope {
                struct S { int y; }
                m = S.mangleof;
                return x;
            }
            int* mRetScopePtr(out string m) return scope {
                struct S { int y; }
                m = S.mangleof;
                return null;
            }
            int mScopeRet(out string m) scope return {
                struct S { int y; }
                m = S.mangleof;
                return 1;
            }
        }

        int nonAutoReturnParam(return int* p, out string m) {
            struct S { int x; }
            m = S.mangleof;
            return 0;
        }

        string autoReturnParam() {
            string m;
            auto inner(return int* p) {
                struct S { int x; }
                m = S.mangleof;
                return 1;
            }
            int x;
            inner(&x);
            return m;
        }

        auto autoReturnParamWithPtr(return int* p, out string inside) {
            struct S { int* q; }
            inside = S.mangleof;
            return S(p);
        }

        extern(C) string cFunction() {
            struct S { int x; }
            return S.mangleof;
        }

        void conditionalSiblings(bool cond)() {
            static if (cond) {
                { int S = 1; }
            }
            struct S { int x; }
            show(cond ? "cond.true.S" : "cond.false.S", S.mangleof);
        }

        void siblings() {
            { struct D { int a; } show("sib.D0", D.mangleof); }
            { struct D { int b; } show("sib.D1", D.mangleof); }
            { struct D { int c; } show("sib.D2", D.mangleof); }

            { int M = 1; }
            { struct M { int a; } show("sib.var_struct", M.mangleof); }

            { void F() {} }
            { struct F { int a; } show("sib.fn_struct", F.mangleof); }

            { enum K = 1; }
            { struct K { int a; } show("sib.enumconst_struct", K.mangleof); }

            { alias A = int; }
            { struct A { int a; } show("sib.alias_struct", A.mangleof); }

            { enum { EM = 1 } }
            { struct EM { int a; } show("sib.anonenum_struct", EM.mangleof); }

            { enum NE { a } }
            { struct NE { int a; } show("sib.namedenum_struct", NE.mangleof); }

            { struct ST { int a; } }
            { int ST() { return 1; } show("sib.struct_fn", ST.mangleof); }

            { struct Outer { struct Inner { int a; } } show("sib.nested0", Outer.Inner.mangleof); }
            { struct Outer { struct Inner { int b; } } show("sib.nested1", Outer.Inner.mangleof); }

            { struct SVar { static int x = 1; } SVar.x += 10; assert(SVar.x == 11); }
            { struct SVar { static int x = 2; } SVar.x += 20; assert(SVar.x == 22); }

            static if (false) {
                { int InactiveVar = 1; }
            }
            struct InactiveVar { int x; }
            show("sib.static_if_false_var", InactiveVar.mangleof);

            static if (false) {
                { struct InactiveStruct { int a; } }
            }
            struct InactiveStruct { int x; }
            show("sib.static_if_false_struct", InactiveStruct.mangleof);

            static if (false) {
                { int ElseTaken = 1; }
            } else {
                { int ElseTaken = 2; }
            }
            struct ElseTaken { int x; }
            show("sib.static_if_else", ElseTaken.mangleof);

            version (none) {
                { int VersionNone = 1; }
            }
            struct VersionNone { int x; }
            show("sib.version_none", VersionNone.mangleof);

            conditionalSiblings!false();
            conditionalSiblings!true();
        }

        void backrefs() {
            struct Foo {
                int x;
                Foo copy() { return this; }
                Foo pair(Foo a, Foo b) { return a; }
            }
            show("backref.Foo", Foo.mangleof);
            show("backref.Foo.copy", Foo.copy.mangleof);
            show("backref.Foo.pair", Foo.pair.mangleof);
        }

        string app() {
            struct app { int x; }
            return app.mangleof;
        }

        unittest {
            struct UnitStruct { int x; }
            show("unittest.UnitStruct", UnitStruct.mangleof);
            { struct Dup { int a; } show("unittest.Dup0", Dup.mangleof); }
            { struct Dup { int b; } show("unittest.Dup1", Dup.mangleof); }
        }

        @("tagged") unittest {
            struct TaggedStruct { int x; }
            show("tagged.TaggedStruct", TaggedStruct.mangleof);
        }

        @safe unittest {
            struct SafeStruct { int x; }
            enum text = SafeStruct.mangleof;
            () @trusted { show("safe_unittest.SafeStruct", text); }();
        }

        void main() {
            struct MainLocal { int x; }
            show("main.MainLocal", MainLocal.mangleof);
            plain();
            show("explicitAttrs", explicitAttrs());
            show("autoFn.type", typeof(autoFn()).mangleof);
            show("autoFn.own", autoFn.mangleof);
            show("tmplFn!int", tmplFn(42));
            show("tmplExplicit!int", tmplExplicit(42));
            nestedAndPure();
            show("pureOuterInner", pureOuterInner());
            show("Derived.run", (new Derived()).run());
            show("DerivedSafe.run", (new DerivedSafe()).run());
            string m;
            WithReturnThis w;
            w.retInt(m);
            show("WithReturnThis.retInt.S", m);
            show("WithReturnThis.retInt.own", WithReturnThis.retInt.mangleof);
            w.mScope(m);
            show("WithReturnThis.mScope.S", m);
            w.mRetScope(m);
            show("WithReturnThis.mRetScope.S", m);
            show("WithReturnThis.mRetScope.own", WithReturnThis.mRetScope.mangleof);
            w.mScopeRet(m);
            show("WithReturnThis.mScopeRet.S", m);
            show("WithReturnThis.mScopeRet.own", WithReturnThis.mScopeRet.mangleof);
            NoPtr np;
            np.mScope(m);
            show("NoPtr.mScope.S", m);
            show("NoPtr.mScope.own", NoPtr.mScope.mangleof);
            np.mRet(m);
            show("NoPtr.mRet.S", m);
            show("NoPtr.mRet.own", NoPtr.mRet.mangleof);
            np.mRetScope(m);
            show("NoPtr.mRetScope.S", m);
            show("NoPtr.mRetScope.own", NoPtr.mRetScope.mangleof);
            np.mRetScopeRef(m);
            show("NoPtr.mRetScopeRef.S", m);
            show("NoPtr.mRetScopeRef.own", NoPtr.mRetScopeRef.mangleof);
            np.mRetScopePtr(m);
            show("NoPtr.mRetScopePtr.S", m);
            show("NoPtr.mRetScopePtr.own", NoPtr.mRetScopePtr.mangleof);
            np.mScopeRet(m);
            show("NoPtr.mScopeRet.S", m);
            show("NoPtr.mScopeRet.own", NoPtr.mScopeRet.mangleof);
            int v;
            nonAutoReturnParam(&v, m);
            show("nonAutoReturnParam.S", m);
            show("autoReturnParam.S", autoReturnParam());
            auto wp = autoReturnParamWithPtr(&v, m);
            show("autoReturnParamWithPtr.in", m);
            show("autoReturnParamWithPtr.out", typeof(wp).mangleof);
            show("autoReturnParamWithPtr.own", autoReturnParamWithPtr.mangleof);
            show("cFunction.S", cFunction());
            siblings();
            backrefs();
            show("sameName", app());
        }
        """,
    )


def test_local_type_in_auto_return_param_stops_when_mangled_outside(
    tmp_path: Path,
) -> None:
    write(
        tmp_path / "app" / "app.d",
        r"""
        module app;

        auto makeLocal(return int* p) {
            static struct S { int x; }
            return S(1);
        }

        void main() {
            int x;
            auto s = makeLocal(&x);
            enum m = typeof(s).mangleof;
            assert(m.length > 0);
        }
        """,
    )

    fused = run_sb("--frontend=fused", "app", cwd=tmp_path)

    assert fused.returncode != 0, output(fused)
    assert "not implemented" in output(fused)
    assert "`auto` function with a `return` parameter" in output(fused)


def test_local_type_runtime_typeinfo_and_allocations_match_dmd(
    tmp_path: Path,
) -> None:
    _assert_fused_matches_dmd(
        tmp_path,
        r"""
        struct OuterHolder {
            struct Arg { int x; }
            enum E { a = 3, b = 4 }
        }

        struct Box(T) { T v; }

        struct TemplateHolder(T) {
            enum E { a = 5, b = 6 }
        }

        void runTemplate(T)(T seed) {
            struct Item { T value; }
            static class Box {
                T value;
                this(T v) { value = v; }
            }
            enum Tag { first = 1, second = 2 }

            showInfo("tmpl.Item", typeid(Item));
            showInfo("tmpl.Box", typeid(Box));
            showInfo("tmpl.Tag", typeid(Tag));

            auto items = new Item[](8);
            foreach (i, ref item; items)
                item = Item(cast(T) (seed + i));
            T sum = 0;
            foreach (item; items)
                sum += item.value;
            assert(sum == cast(T) (8 * seed + 28));

            auto box = new Box(seed);
            assert(box.value == seed);

            auto tags = new Tag[](3);
            assert(tags.length == 3 && tags[0] == Tag.first);
        }

        void enumInTemplate(T)() {
            enum E { a = 1 }
            showInfo("enumInTemplate.E", typeid(E));
        }

        static this() {
            static class C { int a; }
            enum E { a }
            showInfo("static_ctor.C", typeid(C));
            showInfo("static_ctor.E", typeid(E));
        }

        static ~this() {
            static class C { int a; }
            enum E { a }
            showInfo("static_dtor.C", typeid(C));
            showInfo("static_dtor.E", typeid(E));
        }

        struct Special {
            int x;
            this(int v) {
                x = v;
                struct S { int a; }
                static class C { int a; }
                enum E { a }
                showInfo("ctor.S", typeid(S));
                showInfo("ctor.C", typeid(C));
                showInfo("ctor.E", typeid(E));
            }
            this(this) {
                struct S { int a; }
                static class C { int a; }
                enum E { a }
                showInfo("postblit.S", typeid(S));
                showInfo("postblit.C", typeid(C));
                showInfo("postblit.E", typeid(E));
            }
            ~this() {
                struct S { int a; }
                static class C { int a; }
                enum E { a }
                showInfo("dtor.S", typeid(S));
                showInfo("dtor.C", typeid(C));
                showInfo("dtor.E", typeid(E));
            }
        }

        struct TemplatedSpecial {
            this(T)(T v) {
                struct S { int a; }
                static class C { int a; }
                enum E { a }
                showInfo("tctor.S", typeid(S));
                showInfo("tctor.C", typeid(C));
                showInfo("tctor.E", typeid(E));
            }
        }

        @("local.alloc") unittest {
            struct Point { int x; int y; }
            union Word { int i; uint u; }
            static class Node {
                int v;
                this(int v) { this.v = v; }
            }
            enum Mode { idle = 2, busy = 5 }

            showInfo("ut.Point", typeid(Point));
            showInfo("ut.Word", typeid(Word));
            showInfo("ut.Node", typeid(Node));
            showInfo("ut.Mode", typeid(Mode));

            auto pts = new Point[](20);
            foreach (i, ref p; pts)
                p = Point(cast(int) i, cast(int) -i);
            long acc;
            foreach (p; pts)
                acc += p.x + p.y;
            assert(acc == 0);

            auto words = new Word[](4);
            words[2].i = 42;
            assert(words[2].u == 42);

            auto node = new Node(9);
            assert(node.v == 9);

            auto modes = new Mode[](4);
            assert(modes[0] == Mode.idle && modes[3] == Mode.idle);

            {
                struct Dup { int a; }
                showInfo("ut.Dup0", typeid(Dup));
                auto a = new Dup[](2);
                a[1].a = 11;
                assert(a[1].a == 11);
            }
            {
                struct Dup { long b; }
                showInfo("ut.Dup1", typeid(Dup));
                auto b = new Dup[](2);
                b[1].b = 22;
                assert(b[1].b == 22);
            }
        }

        void main() {
            void nested() {
                struct Nested { int v; }
                showInfo("nested.Nested", typeid(Nested));
                auto arr = new Nested[](5);
                arr[4].v = 13;
                assert(arr[4].v == 13);
            }
            nested();
            showInfo("OuterHolder.E", typeid(OuterHolder.E));
            showInfo("TemplateHolder!int.E", typeid(TemplateHolder!int.E));
            showInfo("TemplateHolder!Arg.E", typeid(TemplateHolder!(OuterHolder.Arg).E));
            showInfo("TemplateHolder!BoxArg.E", typeid(TemplateHolder!(Box!(OuterHolder.Arg)).E));
            enumInTemplate!(OuterHolder.Arg)();
            enumInTemplate!(Box!(OuterHolder.Arg))();
            runTemplate(10);
            auto s1 = Special(1);
            auto s2 = TemplatedSpecial(1.5);
            auto s3 = s1;
        }
        """,
    )


# Compare against native dmd: the dmd frontend backend's `TypeInfo_Class` uses
# unqualified `toPrettyChars()` on template arguments, whereas native dmd uses
# `toPrettyChars(true)`.
def test_local_type_as_class_template_argument_matches_native_dmd(
    tmp_path: Path,
) -> None:
    _assert_fused_matches_dmd(
        tmp_path,
        r"""
        class Holder(T) {}

        struct TStruct(U) {
            struct Inner { int x; }
            static class C { int x; }
        }

        template EponFn(U) {
            void EponFn() {
                struct bar { int x; }
                static class C { int x; }
                showInfo("EponFn.C", typeid(C));
                showInfo("Holder!(EponFn.bar)", typeid(Holder!bar));
                showInfo("Holder!(EponFn.C)", typeid(Holder!C));
            }
        }

        void foo(U)() {
            struct bar { int x; }
            static class C { int x; }
            showInfo("foo.C", typeid(C));
            showInfo("Holder!bar", typeid(Holder!bar));
            showInfo("Holder!C", typeid(Holder!C));
            showInfo("Holder!(Holder!bar)", typeid(Holder!(Holder!bar)));
        }

        void sameName(U)() {
            struct sameName { int x; }
            showInfo("Holder!sameName", typeid(Holder!sameName));
            showInfo("Holder!(Holder!sameName)", typeid(Holder!(Holder!sameName)));
        }

        struct Special {
            this(T)(T v) {
                struct S { int x; }
                showInfo("tctor.Holder!S", typeid(Holder!S));
            }
        }

        void main() {
            foo!int();
            sameName!int();
            EponFn!int();
            showInfo("TStruct!int.C", typeid(TStruct!int.C));
            showInfo("Holder!(TStruct!int.Inner)", typeid(Holder!(TStruct!int.Inner)));
            showInfo("Holder!(TStruct!int.C)", typeid(Holder!(TStruct!int.C)));
            auto s = Special(1.5);
        }
        """,
        compare_dmd_frontend=False,
    )


@pytest.mark.parametrize(
    "flags",
    [
        ["--frontend=dmd"],
        ["--frontend=fused"],
        ["--frontend=fused", "--no-jit"],
    ],
)
def test_imaginary_and_complex_basic_types(
    tmp_path: Path,
    flags: list[str],
) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;
        import std.meta : AliasSeq;
        import std.traits : isFloatingPoint, isNumeric, isScalarType, isSigned;

        alias Imaginary = AliasSeq!(ifloat, idouble, ireal);
        alias Complex = AliasSeq!(cfloat, cdouble, creal);
        alias All = AliasSeq!(Imaginary, Complex);

        static assert(is(Imaginary == AliasSeq!(ifloat, idouble, ireal)));
        static assert(is(Complex == AliasSeq!(cfloat, cdouble, creal)));

        static assert(is(ifloat) && is(idouble) && is(ireal));
        static assert(is(cfloat) && is(cdouble) && is(creal));
        static assert(is(Imaginary[0] == ifloat));
        static assert(is(Imaginary[1] == idouble));
        static assert(is(Imaginary[2] == ireal));
        static assert(is(Complex[0] == cfloat));
        static assert(is(Complex[1] == cdouble));
        static assert(is(Complex[2] == creal));

        static assert(ifloat.sizeof == float.sizeof);
        static assert(ifloat.alignof == float.alignof);
        static assert(idouble.sizeof == double.sizeof);
        static assert(idouble.alignof == double.alignof);
        static assert(ireal.sizeof == real.sizeof);
        static assert(ireal.alignof == real.alignof);
        static assert(cfloat.sizeof == 2 * float.sizeof);
        static assert(cfloat.alignof == float.alignof);
        static assert(cdouble.sizeof == 2 * double.sizeof);
        static assert(cdouble.alignof == double.alignof);
        static assert(creal.sizeof == 2 * real.sizeof);
        static assert(creal.alignof == real.alignof);

        static assert(ifloat.mangleof == "o");
        static assert(idouble.mangleof == "p");
        static assert(ireal.mangleof == "j");
        static assert(cfloat.mangleof == "q");
        static assert(cdouble.mangleof == "r");
        static assert(creal.mangleof == "c");

        static assert(ifloat.stringof == "ifloat");
        static assert(idouble.stringof == "idouble");
        static assert(ireal.stringof == "ireal");
        static assert(cfloat.stringof == "cfloat");
        static assert(cdouble.stringof == "cdouble");
        static assert(creal.stringof == "creal");

        static assert(const(ifloat).mangleof == "xo");
        static assert(immutable(cdouble).mangleof == "yr");
        static assert(shared(ireal).mangleof == "Oj");
        static assert(inout(creal).mangleof == "Ngc");
        static assert((ifloat*).mangleof == "Po");
        static assert((cfloat[]).mangleof == "Aq");
        static assert((cdouble[3]).mangleof == "G3r");
        static assert((cdouble[3]).sizeof == 3 * cdouble.sizeof);
        static assert((cdouble[3]).alignof == cdouble.alignof);
        static assert(const(ifloat).stringof == "const(ifloat)");
        static assert(immutable(cdouble).stringof == "immutable(cdouble)");
        static assert((ifloat*).stringof == "ifloat*");
        static assert((cfloat[]).stringof == "cfloat[]");

        static foreach (T; All) {
            static assert(__traits(isFloating, T));
            static assert(__traits(isArithmetic, T));
            static assert(__traits(isScalar, T));
            static assert(!__traits(isIntegral, T));
            static assert(!__traits(isUnsigned, T));
            static assert(!__traits(isZeroInit, T));
            static assert(!is(typeof(T.min)));
            static assert(is(typeof(T.init) == T));
            static assert(!isFloatingPoint!T);
            static assert(!isNumeric!T);
            static assert(!isSigned!T);
            static assert(!isScalarType!T);
        }

        static assert(ifloat.dig == float.dig && cfloat.dig == float.dig);
        static assert(
            idouble.mant_dig == double.mant_dig
            && cdouble.mant_dig == double.mant_dig
        );
        static assert(
            ireal.max_10_exp == real.max_10_exp
            && creal.max_10_exp == real.max_10_exp
        );
        static assert(
            ifloat.max_exp == float.max_exp
            && cfloat.max_exp == float.max_exp
        );
        static assert(
            idouble.min_10_exp == double.min_10_exp
            && cdouble.min_10_exp == double.min_10_exp
        );
        static assert(
            ireal.min_exp == real.min_exp
            && creal.min_exp == real.min_exp
        );

        static assert(is(ifloat : idouble));
        static assert(is(idouble : ifloat));
        static assert(is(ifloat : ireal));
        static assert(is(cfloat : cdouble));
        static assert(is(cdouble : cfloat));
        static assert(is(cfloat : creal));
        static assert(!is(ifloat : float));
        static assert(!is(float : ifloat));
        static assert(!is(ifloat : cfloat));
        static assert(!is(cfloat : ifloat));
        static assert(!is(float : cfloat));
        static assert(!is(cfloat : float));
        static assert(!is(int : ifloat));
        static assert(!is(int : cfloat));
        static assert(!is(ifloat : int));
        static assert(!is(cfloat : int));
        static assert(is(const(ifloat) : ifloat));
        static assert(is(immutable(cfloat) : cfloat));
        static assert(is(shared(ifloat) : ifloat));

        static assert(is(
            typeof(true ? *cast(ifloat*) null : *cast(idouble*) null) == idouble
        ));
        static assert(is(
            typeof(true ? *cast(cfloat*) null : *cast(cdouble*) null) == cdouble
        ));
        static assert(is(
            typeof(true ? *cast(float*) null : *cast(ifloat*) null) == float
        ));
        static assert(is(
            typeof(true ? *cast(double*) null : *cast(cfloat*) null) == cdouble
        ));
        static assert(is(
            typeof(true ? *cast(ifloat*) null : *cast(cdouble*) null) == cdouble
        ));
        static assert(is(
            typeof(true ? *cast(const(ifloat)*) null : *cast(ifloat*) null)
                == ifloat
        ));

        struct Layout {
            byte a;
            cfloat b;
            byte c;
            cdouble d;
            byte e;
            creal f;
        }
        static assert(Layout.b.offsetof == 4);
        static assert(Layout.d.offsetof == 16);
        static assert(Layout.f.offsetof == 48);
        static assert(Layout.sizeof == 80 && Layout.alignof == 16);
        static assert(!__traits(isZeroInit, Layout));

        void main() {
            assert(typeid(ifloat) !is null);
            assert(typeid(idouble) !is null);
            assert(typeid(ireal) !is null);
            assert(typeid(cfloat) !is null);
            assert(typeid(cdouble) !is null);
            assert(typeid(creal) !is null);
            assert(typeid(ifloat[]) !is null);
            assert(typeid(cfloat[]) !is null);
            assert(typeid(const(ifloat)) !is null);
        }
        """,
    )
    result = run_sb(*flags, "app", cwd=tmp_path)

    assert result.returncode == 0, output(result)


@pytest.mark.parametrize(
    "snippet, keyword",
    [
        ("void main() { ifloat x; }", "`ifloat`"),
        ("void main() { cdouble x; }", "`cdouble`"),
        (
            "enum E : ifloat { a } void main() { static assert(E.a == E.a); }",
            "`ifloat`",
        ),
        (
            "enum E : ifloat { a = ifloat.init }"
            " void main() { static assert(E.a != E.a); }",
            "`ifloat`",
        ),
    ],
)
def test_fused_stops_cleanly_at_imaginary_and_complex_runtime_values(
    tmp_path: Path,
    snippet: str,
    keyword: str,
) -> None:
    write(tmp_path / "app" / "app.d", f"module app;\n{snippet}\n")

    result = run_sb("--frontend=fused", "app", cwd=tmp_path)

    assert result.returncode != 0, output(result)
    assert "fused frontend: not implemented:" in output(result), output(result)
    assert keyword not in output(result), output(result)


@pytest.mark.parametrize(
    "flags",
    [
        ["--frontend=dmd"],
        ["--frontend=fused"],
        ["--frontend=fused", "--no-jit"],
    ],
)
def test_imaginary_and_complex_default_initializers(
    tmp_path: Path,
    flags: list[str],
) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;

        struct S {
            ifloat x;
            cfloat y;
        }

        class C {
            ifloat a;
            idouble b;
            ireal c;
            cfloat d;
            cdouble e;
            creal f;
            ifloat[2] sa;
            cdouble[2] sb;
            S s;
        }

        static immutable float floatNan;
        static immutable double doubleNan;
        static immutable real realNan;

        bool hasBytes(
            const(ubyte)* actual,
            const(void)* expected,
            size_t count,
        ) {
            auto want = cast(const(ubyte)*) expected;
            foreach (i; 0 .. count)
                if (actual[i] != want[i])
                    return false;
            return true;
        }

        void checkClassBytes(const(ubyte)* base) {
            assert(hasBytes(base + C.a.offsetof, &floatNan, float.sizeof));
            assert(hasBytes(base + C.b.offsetof, &doubleNan, double.sizeof));
            assert(hasBytes(base + C.c.offsetof, &realNan, real.sizeof));

            assert(hasBytes(base + C.d.offsetof, &floatNan, float.sizeof));
            assert(hasBytes(
                base + C.d.offsetof + float.sizeof,
                &floatNan,
                float.sizeof,
            ));

            assert(hasBytes(base + C.e.offsetof, &doubleNan, double.sizeof));
            assert(hasBytes(
                base + C.e.offsetof + double.sizeof,
                &doubleNan,
                double.sizeof,
            ));

            assert(hasBytes(base + C.f.offsetof, &realNan, real.sizeof));
            assert(hasBytes(
                base + C.f.offsetof + real.sizeof,
                &realNan,
                real.sizeof,
            ));

            foreach (i; 0 .. 2)
                assert(hasBytes(
                    base + C.sa.offsetof + i * float.sizeof,
                    &floatNan,
                    float.sizeof,
                ));

            foreach (i; 0 .. 2) {
                const start = C.sb.offsetof + i * 2 * double.sizeof;
                assert(hasBytes(base + start, &doubleNan, double.sizeof));
                assert(hasBytes(
                    base + start + double.sizeof,
                    &doubleNan,
                    double.sizeof,
                ));
            }

            const sBase = base + C.s.offsetof;
            assert(hasBytes(sBase + S.x.offsetof, &floatNan, float.sizeof));
            assert(hasBytes(sBase + S.y.offsetof, &floatNan, float.sizeof));
            assert(hasBytes(
                sBase + S.y.offsetof + float.sizeof,
                &floatNan,
                float.sizeof,
            ));
        }

        void main() {
            auto c = new C;
            checkClassBytes(cast(const(ubyte)*) cast(const(void)*) c);

            auto classInit = typeid(C).initializer();
            assert(classInit.length == __traits(classInstanceSize, C));
            checkClassBytes(cast(const(ubyte)*) classInit.ptr);

            auto classSym = __traits(initSymbol, C);
            assert(classSym.length == __traits(classInstanceSize, C));
            checkClassBytes(cast(const(ubyte)*) classSym.ptr);

            auto structSym = __traits(initSymbol, S);
            assert(structSym.length == S.sizeof);
            auto sBase = cast(const(ubyte)*) structSym.ptr;
            assert(hasBytes(sBase + S.x.offsetof, &floatNan, float.sizeof));
            assert(hasBytes(sBase + S.y.offsetof, &floatNan, float.sizeof));
            assert(hasBytes(
                sBase + S.y.offsetof + float.sizeof,
                &floatNan,
                float.sizeof,
            ));
        }
        """,
    )
    result = run_sb(*flags, "app", cwd=tmp_path)

    assert result.returncode == 0, output(result)


@pytest.mark.parametrize("runner", ["native", "dmd", "fused", "fused-no-jit"])
def test_op_assign_semantics(tmp_path: Path, runner: str) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;

        struct Destroyed {
            int tag;
            static int dtors;
            ~this() { ++dtors; }
        }

        struct Tag {
            int n;
        }

        struct Box {
            int value;
            int calls;

            ref Box opAssign(Box rhs) {
                value = rhs.value + 1;
                ++calls;
                return this;
            }

            int opAssign(int rhs) {
                value = rhs * 2;
                ++calls;
                return value + 100;
            }

            void opAssign(string text) {
                value = cast(int) text.length;
                ++calls;
            }

            Destroyed opAssign(double rhs) {
                value = cast(int) rhs;
                ++calls;
                return Destroyed(value);
            }
        }

        struct TemplateBox {
            int value;

            int opAssign(int rhs) {
                value = rhs;
                return value;
            }

            ref TemplateBox opAssign(T)(T rhs) if (is(T == Tag)) {
                value = rhs.n + 3;
                return this;
            }
        }

        struct ConstField {
            const int id;
            int value;

            void opAssign(int rhs) {
                value = rhs + id;
            }

            void opAssign(ConstField rhs) {
                value = rhs.value + id;
            }
        }

        struct ConstTarget {
            static int sink;

            int opAssign(int rhs) const {
                sink = rhs;
                return rhs + 1;
            }
        }

        struct NonIdentity {
            int value;

            void opAssign(int rhs) {
                value = rhs + 5;
            }
        }

        struct LifetimeNonIdentity {
            int value;
            static int postblits;
            static int dtors;

            this(this) @safe { ++postblits; }
            ~this() @safe { ++dtors; }

            void opAssign(int rhs) {
                value = rhs + 7;
            }
        }

        struct RefOnly {
            int value;

            void opAssign(ref RefOnly rhs) {
                value = rhs.value + 2;
            }
        }

        struct DisabledAssign {
            int value;
            @disable void opAssign(DisabledAssign);
        }

        struct OuterDisabled {
            DisabledAssign inner;
        }

        struct OuterDisabledArr {
            DisabledAssign[2] arr;
        }

        struct OuterDisabledWithDtor {
            DisabledAssign inner;
            ~this() {}
        }

        struct HandleLike {
            int id;
            static int postblits;
            static int dtors;
            static int assigns;

            this(this) @safe { ++postblits; }
            ~this() @safe { ++dtors; }

            ref HandleLike opAssign(HandleLike rhs) @safe return {
                ++assigns;
                const old = id;
                id = rhs.id;
                rhs.id = old;
                return this;
            }
        }

        struct InnerAssign {
            int value;

            void opAssign(InnerAssign rhs) {
                value = rhs.value + 100;
            }
        }

        struct OuterAssign {
            InnerAssign inner;
            int extra;
        }

        struct HolderCtor {
            Box box;
            int seen;

            this(Box initial, Box next) {
                this.box = initial;
                seen = this.box.calls;
                this.box = next;
            }
        }

        union TaggedUnion {
            int i;
            long l;

            void opAssign(int rhs) {
                i = rhs + 11;
            }
        }

        struct AliasedAssign {
            int value;

            void assignImpl(int rhs) {
                value = rhs + 20;
            }
            alias opAssign = assignImpl;
        }

        struct CondResult {
            int value;
            bool opAssign(int rhs) {
                value = rhs;
                return rhs != 0;
            }
        }

        struct EnumBase {
            int value;
            void opAssign(int rhs) { value = rhs; }
        }
        enum EnumOfStruct : EnumBase { a = EnumBase.init }

        struct TwoParamAssign {
            int value;
            void opAssign(TwoParamAssign rhs, int extra) {
                value = rhs.value + extra;
            }
        }

        struct DefaultSecondAssign {
            int value;
            void opAssign(DefaultSecondAssign rhs, int extra = 5) {
                value = rhs.value + extra;
            }
        }

        struct PtrImmAssign {
            int* p;
            int value;
            void opAssign(immutable PtrImmAssign rhs) {
                value = rhs.value + 99;
            }
        }

        struct PtrRefImmAssign {
            int* p;
            int value;
            void opAssign(ref immutable PtrRefImmAssign rhs) {
                value = rhs.value + 99;
            }
        }

        struct PtrSharedAssign {
            int* p;
            int value;
            void opAssign(shared PtrSharedAssign rhs) {
                value = rhs.value + 99;
            }
        }

        struct PtrSharedOverload {
            int* p;
            int value;
            void opAssign(shared PtrSharedOverload rhs) {
                value = rhs.value + 99;
            }
            void opAssign(int rhs) {
                value = rhs;
            }
        }

        struct PtrImmOverload {
            int* p;
            int value;
            void opAssign(immutable PtrImmOverload rhs) {
                value = rhs.value + 99;
            }
            void opAssign(int rhs) {
                value = rhs;
            }
        }

        struct PtrRefSharedAssign {
            int* p;
            int value;
            void opAssign(ref shared PtrRefSharedAssign rhs) {
                value = rhs.value + 99;
            }
        }

        struct DisabledShared {
            int* p;
            @disable void opAssign(shared DisabledShared rhs);
        }

        struct OuterDisabledShared {
            DisabledShared inner;
        }

        struct PlainLiteral {
            int x;
        }

        struct PostblitOnly {
            int x;
            this(this) { x += 10; }
        }

        struct ImmMethodAssign {
            int value;
            void opAssign(ImmMethodAssign rhs) immutable {}
        }

        struct AutoReturnAssign {
            int value;
            auto opAssign(AutoReturnAssign rhs) {
                value = rhs.value + 30;
                return this;
            }
            auto opAssign(int rhs) {
                value = rhs + 40;
                return value;
            }
        }

        class DisabledClassAssign {
            int value;
            this(int v) { value = v; }
            @disable void opAssign(DisabledClassAssign rhs) {}
        }

        class TwoParamClassAssign {
            int value;
            this(int v) { value = v; }
            void opAssign(TwoParamClassAssign rhs, int extra) {
                value = rhs.value + extra;
            }
        }

        class Base {
            int value;

            this(int v) { value = v; }

            int opAssign(int rhs) {
                value = rhs;
                return value;
            }

            int opAssign(T)(T rhs) if (is(T == double)) {
                value = cast(int) rhs + 1;
                return value;
            }
        }

        class Derived : Base {
            this(int v) { super(v); }

            override int opAssign(int rhs) {
                value = rhs * 2;
                return value;
            }

            int opAssign(Base rhs) {
                value = rhs.value + 100;
                return value;
            }
        }

        Box makeBox(int v) { return Box(v, 0); }

        Base makeDerived(int v) { return new Derived(v); }

        ref Box receiver(ref Box target, ref int order) {
            order = order * 10 + 1;
            return target;
        }

        int argument(ref int order) {
            order = order * 10 + 2;
            return 9;
        }

        int ctfeOpAssign() {
            Box a;
            Box b = Box(4, 0);
            a = b;
            const r = (a = 6);
            a = "hi";
            OuterAssign o1;
            OuterAssign o2 = OuterAssign(InnerAssign(7), 3);
            o1 = o2;
            const o3 = (OuterAssign(InnerAssign(1), 2) = o2);
            return a.value + r + o1.inner.value + o1.extra
                + o3.inner.value + o3.extra;
        }
        enum ctfeValue = ctfeOpAssign();
        static assert(ctfeValue == 2 + 112 + 107 + 3 + 107 + 3);

        void main() {
            // Value, ref, void, template, and destructor-bearing returns.
            Box a, b, c;
            c.value = 10;
            a = b = c;
            assert(b.value == 11 && b.calls == 1);
            assert(a.value == 12 && a.calls == 1);
            assert((a = 7) == 114 && a.value == 14 && a.calls == 2);
            a = "abcd";
            assert(a.value == 4 && a.calls == 3);
            assert(a.opAssign(3) == 106 && a.value == 6 && a.calls == 4);
            TemplateBox tb;
            tb = 2;
            assert(tb.value == 2);
            tb = Tag(5);
            assert(tb.value == 8);
            const dtorsBefore = Destroyed.dtors;
            a = 2.0;
            assert(a.value == 2 && Destroyed.dtors == dtorsBefore + 1);

            // Evaluation order: receiver once, before RHS.
            int order;
            const ordered = (receiver(a, order) = argument(order));
            assert(order == 12 && ordered == 118 && a.value == 18);

            // Rvalue receivers.
            assert((makeBox(1) = 4) == 108);
            assert((Box(1, 0) = 5) == 110);
            assert((Box.init = 6) == 112);
            assert((makeBox(1) = Box(8, 0)).value == 9);

            // Const field with user opAssign and const opAssign on const value.
            ConstField cf = ConstField(3, 0);
            cf = 10;
            assert(cf.value == 13);
            ConstField cf2 = ConstField(5, 20);
            cf = cf2;
            assert(cf.value == 23);

            const ConstTarget ct;
            assert((ct = 44) == 45 && ConstTarget.sink == 44);

            // Non-identity opAssign preserves built-in identity assignment.
            NonIdentity n1, n2;
            n1 = 10;
            assert(n1.value == 15);
            n2 = n1;
            assert(n2.value == 15);
            n1.opAssign(3);
            assert(n1.value == 8);
            static assert(!__traits(compiles, n1.opAssign(n2)));

            {
                LifetimeNonIdentity l1 = LifetimeNonIdentity(1);
                LifetimeNonIdentity l2 = LifetimeNonIdentity(2);
                l1 = 10;
                assert(l1.value == 17);
                l2 = l1;
                assert(l2.value == 17);
            }
            assert(LifetimeNonIdentity.postblits >= 1);
            assert(LifetimeNonIdentity.dtors >= 2);

            // opAssign(ref S) refuses rvalue instead of falling back to blit.
            RefOnly r1, r2;
            r2.value = 9;
            r1 = r2;
            assert(r1.value == 11);
            static assert(!__traits(compiles, { RefOnly r; r = RefOnly(1); }));

            // @disable opAssign directly and inside outer structs.
            static assert(!__traits(compiles, {
                DisabledAssign x, y;
                x = y;
            }));
            static assert(!__traits(compiles, {
                OuterDisabled x, y;
                x = y;
            }));
            static assert(!__traits(compiles, {
                OuterDisabledArr x, y;
                x = y;
            }));
            static assert(!__traits(compiles, {
                OuterDisabledWithDtor x, y;
                x = y;
            }));

            // Struct with ~this(), this(this), and user opAssign (like File).
            {
                HandleLike h1 = HandleLike(10);
                HandleLike h2 = HandleLike(20);
                h1 = h2;
                assert(h1.id == 20 && h2.id == 20);
                assert(HandleLike.assigns == 1);
                assert(HandleLike.postblits == 1);
                assert(HandleLike.dtors == 1);
                h1 = HandleLike(30);
                assert(h1.id == 30);
                assert(HandleLike.assigns == 2);
                assert(HandleLike.postblits == 1);
                assert(HandleLike.dtors == 2);
            }
            assert(HandleLike.dtors == 4);

            // Outer struct with field defining identity opAssign.
            OuterAssign o1, o2;
            o2.inner.value = 4;
            o2.extra = 8;
            o1 = o2;
            assert(o1.inner.value == 104 && o1.extra == 8);
            const litAssigned =
                (OuterAssign(InnerAssign(1), 2) = OuterAssign(InnerAssign(5), 9));
            assert(litAssigned.inner.value == 105 && litAssigned.extra == 9);
            const litFromVar = (OuterAssign(InnerAssign(1), 2) = o2);
            assert(litFromVar.inner.value == 104 && litFromVar.extra == 8);
            static assert(!__traits(compiles, {
                PlainLiteral(1) = PlainLiteral(2);
            }));
            static assert(!__traits(compiles, {
                PostblitOnly(1) = PostblitOnly(2);
            }));
            PostblitOnly pb = PostblitOnly(2);
            assert((PostblitOnly(1) = pb).x == 12);
            static assert(__traits(isPOD, InnerAssign));
            static assert(__traits(isPOD, OuterAssign));

            // Constructor first assignment constructs; second calls opAssign.
            HolderCtor holder = HolderCtor(Box(5, 0), Box(9, 0));
            assert(holder.seen == 0);
            assert(holder.box.value == 10 && holder.box.calls == 1);

            // Union, aliased, and auto-return opAssign.
            TaggedUnion u;
            u = 4;
            assert(u.i == 15);
            AliasedAssign aa;
            aa = 7;
            assert(aa.value == 27);
            AutoReturnAssign ar1, ar2;
            ar2.value = 2;
            assert((ar1 = ar2).value == 32);
            assert((ar1 = 5) == 45 && ar1.value == 45);

            // Non-identity single overloads preserve built-in assignment;
            // defaulted second parameter is identity opAssign.
            TwoParamAssign tp1, tp2;
            tp2.value = 13;
            tp1 = tp2;
            assert(tp1.value == 13);
            DefaultSecondAssign ds1, ds2;
            ds2.value = 13;
            ds1 = ds2;
            assert(ds1.value == 18);
            // Unique rvalue matches by-value immutable and shared opAssign
            // (making them identity opAssign), while ref does not.
            static assert(!__traits(compiles, {
                PtrImmAssign a, b;
                a = b;
            }));
            static assert(!__traits(compiles, {
                PtrImmOverload a, b;
                a = b;
            }));
            static assert(!__traits(compiles, {
                PtrSharedAssign a, b;
                a = b;
            }));
            static assert(!__traits(compiles, {
                PtrSharedOverload a, b;
                a = b;
            }));
            static assert(!__traits(compiles, {
                OuterDisabledShared a, b;
                a = b;
            }));
            PtrRefImmAssign pri1, pri2;
            pri2.value = 21;
            pri1 = pri2;
            assert(pri1.value == 21);
            PtrRefSharedAssign prs1, prs2;
            prs2.value = 23;
            prs1 = prs2;
            assert(prs1.value == 23);
            ImmMethodAssign im1, im2;
            im2.value = 22;
            im1 = im2;
            assert(im1.value == 22);

            // Assignment in condition is still rejected; enum does not unwrap.
            CondResult cr;
            static assert(!__traits(compiles, { if (cr = 3) {} }));
            if ((cr = 3) != false)
                assert(cr.value == 3);
            else
                assert(false);
            static assert(!__traits(compiles, { EnumOfStruct e; e = 4; }));
            static assert(__traits(compiles, {
                EnumOfStruct e;
                e = EnumOfStruct.a;
            }));
            EnumBase eb = EnumBase(9);
            EnumOfStruct eos = EnumOfStruct.a;
            eb = eos;
            assert(eb.value == 0);

            // Class opAssign: virtual dispatch, template, rvalue, and rebind.
            Base b1 = new Derived(1);
            Base b2 = new Base(2);
            assert((b1 = 21) == 42 && b1.value == 42);
            double bigDouble = 10.0;
            assert((b1 = bigDouble) == 11 && b1.value == 11);
            assert((makeDerived(1) = 7) == 14);
            Derived d1 = new Derived(3);
            Derived d2 = new Derived(4);
            assert((d1 = b2) == 102 && d1.value == 102);
            d1 = d2;
            assert(d1 is d2 && d1.value == 4);
            b1 = b2;
            assert(b1 is b2 && b1.value == 2);
            b1 = null;
            assert(b1 is null);
            DisabledClassAssign dc1 = new DisabledClassAssign(1);
            DisabledClassAssign dc2 = new DisabledClassAssign(2);
            dc1 = dc2;
            assert(dc1 is dc2 && dc1.value == 2);
            TwoParamClassAssign tpc1 = new TwoParamClassAssign(1);
            TwoParamClassAssign tpc2 = new TwoParamClassAssign(2);
            tpc1 = tpc2;
            assert(tpc1 is tpc2 && tpc1.value == 2);
            static assert(!__traits(compiles, {
                static class Bad { void opAssign(Bad rhs) {} }
            }));
            static assert(!__traits(compiles, {
                static class BadShared { void opAssign(shared BadShared rhs) {} }
            }));
            static assert(!__traits(compiles, {
                static class BadSharedOverload {
                    void opAssign(shared BadSharedOverload rhs) {}
                    void opAssign(int rhs) {}
                }
            }));
            static assert(!__traits(compiles, {
                static class BadImmOverload {
                    void opAssign(immutable BadImmOverload rhs) {}
                    void opAssign(int rhs) {}
                }
            }));
            static assert(__traits(compiles, {
                static class OkRefShared {
                    void opAssign(ref shared OkRefShared rhs) {}
                }
            }));
        }
        """,
    )

    if runner == "fused":
        result = run_sb("--frontend=fused", "app", cwd=tmp_path)
    elif runner == "fused-no-jit":
        result = run_sb("--frontend=fused", "--no-jit", "app", cwd=tmp_path)
    elif runner == "dmd":
        result = run_sb("--frontend=dmd", "app", cwd=tmp_path)
    else:
        result = run_app(tmp_path, runner)

    assert result.returncode == 0, output(result)


@pytest.mark.parametrize("runner", ["dmd", "fused", "fused-no-jit"])
def test_std_stdio_file_declaration_and_layout(
    tmp_path: Path, runner: str,
) -> None:
    write(
        tmp_path / "app" / "app.d",
        """
        module app;
        import std.stdio : File;

        enum s = File.sizeof;
        static assert(s > 0);

        void main() {
            File f;
            assert(File.sizeof == s);
        }
        """,
    )

    if runner == "fused":
        result = run_sb("--frontend=fused", "app", cwd=tmp_path)
    elif runner == "fused-no-jit":
        result = run_sb("--frontend=fused", "--no-jit", "app", cwd=tmp_path)
    else:
        result = run_sb("--frontend=dmd", "app", cwd=tmp_path)

    assert result.returncode == 0, output(result)


@pytest.mark.parametrize("runner", ["native", "dmd", "fused", "fused-no-jit"])
def test_op_assign_cross_module_visibility(
    tmp_path: Path, runner: str,
) -> None:
    write(
        tmp_path / "app" / "moda.d",
        """
        module moda;

        struct PrivInner {
            int x;
            private void opAssign(PrivInner rhs) { x = rhs.x + 1; }
        }

        struct ProtInner {
            int x;
            protected void opAssign(ProtInner rhs) { x = rhs.x + 1; }
        }

        struct SameModOuter {
            PrivInner inner;
        }

        struct PrivOverload {
            int x;
            private void opAssign(PrivOverload rhs) { x = rhs.x + 1; }
            public void opAssign(int rhs) { x = rhs; }
        }

        struct PubIdentityPrivOther {
            int x;
            public void opAssign(PubIdentityPrivOther rhs) { x = rhs.x + 1; }
            private void opAssign(int rhs) { x = rhs; }
        }
        """,
    )
    write(
        tmp_path / "app" / "pkg" / "a.d",
        """
        module pkg.a;

        struct PkgInner {
            int x;
            package void opAssign(PkgInner rhs) { x = rhs.x + 1; }
        }

        struct NamedPkgInner {
            int x;
            package(pkg) void opAssign(NamedPkgInner rhs) { x = rhs.x + 1; }
        }
        """,
    )
    write(
        tmp_path / "app" / "pkg" / "b.d",
        """
        module pkg.b;
        import pkg.a;

        struct SamePkgOuter {
            PkgInner inner;
            NamedPkgInner named;
        }
        """,
    )
    write(
        tmp_path / "app" / "app.d",
        """
        module app;
        import moda;
        import pkg.a;
        import pkg.b;

        struct CrossPrivOuter { PrivInner inner; }
        struct CrossProtOuter { ProtInner inner; }
        struct CrossPrivNested { CrossPrivOuter mid; }
        struct CrossPrivOverloadOuter { PrivOverload inner; }
        struct CrossPubIdPrivOtherOuter { PubIdentityPrivOther inner; }
        struct CrossPkgOuter { PkgInner inner; }
        struct CrossNamedPkgOuter { NamedPkgInner inner; }
        struct CrossPrivDtorOuter { PrivInner inner; ~this() {} }
        struct CrossModViaSameModOuter { SameModOuter mid; }

        void main() {
            static assert(!__traits(compiles, {
                CrossPrivOuter a, b;
                a = b;
            }));
            static assert(!__traits(compiles, {
                CrossProtOuter a, b;
                a = b;
            }));
            static assert(!__traits(compiles, {
                CrossPrivNested a, b;
                a = b;
            }));
            static assert(!__traits(compiles, {
                CrossPrivOverloadOuter a, b;
                a = b;
            }));
            static assert(!__traits(compiles, {
                CrossPkgOuter a, b;
                a = b;
            }));
            static assert(!__traits(compiles, {
                CrossNamedPkgOuter a, b;
                a = b;
            }));

            CrossPrivDtorOuter dt1, dt2;
            dt2.inner.x = 4;
            dt1 = dt2;
            assert(dt1.inner.x == 4);

            SameModOuter sm1 = SameModOuter(PrivInner(1));
            SameModOuter sm2 = SameModOuter(PrivInner(2));
            sm1 = sm2;
            assert(sm1.inner.x == 3);

            CrossModViaSameModOuter cm1, cm2;
            cm2.mid.inner.x = 6;
            cm1 = cm2;
            assert(cm1.mid.inner.x == 7);

            CrossPubIdPrivOtherOuter po1, po2;
            po2.inner.x = 10;
            po1 = po2;
            assert(po1.inner.x == 11);

            SamePkgOuter sp1, sp2;
            sp2.inner.x = 5;
            sp2.named.x = 8;
            sp1 = sp2;
            assert(sp1.inner.x == 6 && sp1.named.x == 9);
        }
        """,
    )

    if runner == "fused":
        result = run_sb("--frontend=fused", "app", cwd=tmp_path)
    elif runner == "fused-no-jit":
        result = run_sb("--frontend=fused", "--no-jit", "app", cwd=tmp_path)
    elif runner == "dmd":
        result = run_sb("--frontend=dmd", "app", cwd=tmp_path)
    else:
        dmd = shutil.which("dmd")
        assert dmd is not None
        sources = sorted(str(p) for p in (tmp_path / "app").rglob("*.d"))
        executable = tmp_path / "native"
        compiled = subprocess.run(
            [
                dmd,
                "-unittest",
                f"-I{tmp_path / 'app'}",
                f"-of={executable}",
                f"-od={tmp_path}",
                *sources,
            ],
            capture_output=True,
            check=False,
            text=True,
            timeout=120,
        )
        assert compiled.returncode == 0, output(compiled)
        result = subprocess.run(
            [str(executable)],
            capture_output=True,
            check=False,
            text=True,
            timeout=120,
            cwd=tmp_path,
        )

    assert result.returncode == 0, output(result)


@pytest.mark.parametrize(
    "snippet",
    [
        """
        struct S {
            int x;
            ~this() {}
            void opAssign(int v) { x = v; }
        }
        void main() {
            S a, b;
            static assert(__traits(compiles, a.opAssign(b)));
        }
        """,
        """
        struct S {
            int x;
            this(this) {}
            void opAssign(int v) { x = v; }
        }
        void main() {
            S a, b;
            a.opAssign(b);
        }
        """,
        """
        struct Inner {
            int x;
            void opAssign(Inner rhs) { x = rhs.x + 1; }
        }
        struct Outer {
            Inner inner;
            void opAssign(int v) { inner.x = v; }
        }
        void main() {
            Outer a, b;
            static assert(__traits(compiles, a.opAssign(b)));
        }
        """,
        """
        struct Inner {
            int x;
            void opAssign(Inner rhs) { x = rhs.x + 1; }
        }
        struct Outer {
            Inner inner;
        }
        void main() {
            Outer a, b;
            a.opAssign(b);
        }
        """,
    ],
)
def test_op_assign_explicit_generated_stops(
    tmp_path: Path, snippet: str,
) -> None:
    write(tmp_path / "app" / "app.d", f"module app;\n{snippet}\n")

    result = run_sb("--frontend=fused", "app", cwd=tmp_path)

    assert result.returncode != 0, output(result)
    assert (
        "fused frontend: not implemented: a member that D makes for a struct"
        in output(result)
    ), output(result)


# The tests can run in parallel (see build/pytest-workers.sh) because the
# state that they share, the `.snakebite` directory and the dub package store,
# is keyed by project path and published with an atomic rename.
if __name__ == "__main__":
    raise SystemExit(pytest.main([__file__, "-v"]))
