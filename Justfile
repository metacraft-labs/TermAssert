## Justfile - TermAssert.

set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

alias t := test
alias fmt := format

# Path-based deps to sibling repos in the workspace.
src-paths := "--path:src --path:tests --path:../nim-pty/src --path:../nim-libvterm/src --path:../TermAssertClient/src"

nim-flags := "--styleCheck:usages --styleCheck:error --passC:-w"

# Test list. The order is deliberate: cheapest tests first, modern-protocol
# tests at the end.
posix-tests := "tests/test_harness_spawn_echo.nim tests/test_harness_pilot_typing.nim tests/test_harness_region_text.nim tests/test_harness_wait_for_region_change.nim tests/test_harness_drain_output.nim tests/test_harness_signal_cleanup.nim tests/test_harness_tmux_sanitization.nim tests/test_harness_env_overrides.nim tests/test_harness_six_format_snapshot.nim tests/test_snapshot_encoder_fidelity.nim tests/test_styled_snapshot.nim tests/test_harness_screenshot_ipc.nim tests/test_harness_exit_ipc.nim tests/test_harness_ipc_error_reply.nim tests/test_harness_ipc_reply_write.nim tests/test_harness_mouse_events.nim tests/test_harness_mouse_drag.nim tests/test_harness_focus_reports.nim tests/test_harness_pending_input.nim tests/test_harness_key_modifiers.nim tests/test_harness_key_modes.nim tests/test_harness_answer_queries.nim tests/test_harness_close_bounded.nim tests/test_harness_hyperlink_assertion.nim tests/test_harness_notification_received.nim tests/test_harness_window_op_capture.nim tests/test_harness_synchronized_render_assertion.nim tests/test_harness_image_kitty.nim tests/test_harness_image_sixel.nim tests/test_harness_image_iterm2.nim tests/test_harness_image_assertion_workflow.nim tests/test_harness_parallel.nim tests/test_nimcache_is_worktree_local.nim"
# Windows runs only the named-pipe IPC test; the harness corpus is POSIX-only
# (repro.nim gates it the same way).
tests := if os() == "windows" { "tests/test_ipc_windows_pipe.nim tests/test_harness_ipc_reply_write.nim" } else { posix-tests }

# `build` and `test` go through the reprobuild graph (`repro.nim`), which has
# one compile edge and one run edge per file of `tests` above, at the
# orc/release/threads:on point with the same flags. `build` compiles every
# test file; `test` compiles and runs them. CI runs the same commands. The
# matrix recipes below (`test-orc`, `test-arc`, ...) call the compiler
# directly.
build:
    repro build

test:
    repro test

test-orc:
    just _matrix orc release on

test-arc:
    just _matrix arc release on

test-refc:
    just _matrix refc release on

test-threads-off:
    just _matrix orc release off

test-all: test-orc test-arc test-refc test-threads-off

_matrix mm mode threads:
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[{{mm}}/{{mode}}/threads:{{threads}}] $t"; \
      nim c {{nim-flags}} {{src-paths}} \
        --mm:{{mm}} -d:{{mode}} --threads:{{threads}} \
        -r $t 2>&1 | tee -a test-logs/{{mm}}-{{mode}}-threads-{{threads}}.log; \
    done

lint: lint-nim lint-nix

lint-nim:
    @mkdir -p test-logs
    nim check {{nim-flags}} {{src-paths}} --mm:orc src/term_assert.nim 2>&1 | tee test-logs/lint-nim.log
    @for t in {{tests}}; do \
      echo "Checking $t"; \
      nim check {{nim-flags}} {{src-paths}} --mm:orc --threads:on $t 2>&1 | tee -a test-logs/lint-nim.log; \
    done

lint-nix:
    nixfmt --check flake.nix

format: format-nim format-nix

format-nim:
    @if command -v nimpretty >/dev/null 2>&1; then \
      nimpretty src/term_assert.nim src/term_assert/*.nim tests/*.nim; \
    else \
      echo "nimpretty not available; skipping Nim formatting"; \
    fi

format-nix:
    nixfmt flake.nix

bump-version version:
    sed -i 's/^version[[:space:]]*=.*/version       = "{{version}}"/' term_assert.nimble

bench:
    @mkdir -p test-logs bench-results
    nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
        -r bench/bench_harness_spawn.nim 2>&1 | tee test-logs/bench.log

bench-quick:
    just bench

clean:
    rm -rf test-logs .nimcache nim-cache bench-results
    find tests -maxdepth 1 -type f -executable -name "test_*" -not -name "*.nim" -delete

# Entering the dev shell from another git repository must write nothing there.
# Runs `nix develop`, so it is not part of the in-shell test recipes.
test-dev-shell:
    bash tests/test_dev_shell_writes_nothing_elsewhere.sh
