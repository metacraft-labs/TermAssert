## Reprobuild project file for TermAssert.
##
## TermAssert is the high-level TUI test harness that layers over the sibling
## libraries ``nim-pty`` (pseudo-terminals) and ``nim-libvterm`` (the screen
## model), plus the child-side ``TermAssertClient`` IPC library. It is a
## consumer, not a leaf: ``src/term_assert.nim`` imports ``nim_pty`` and
## ``nim_libvterm``, modules that live in the siblings' ``src/`` trees. The
## ``Justfile`` reaches them with ``--path:../<sibling>/src``; here each
## sibling is named in ``uses:`` and reprobuild threads its exported
## ``library`` ``src/`` onto this package's ``nim c --path:``, so no
## ``../<sibling>`` path is hard-coded.
##
## ``TermAssertClient`` (``library term_assert_client``) is consumed at RUN
## TIME: the child apps ``tests/test_app_exit_ipc.nim`` and
## ``tests/test_app_screenshot.nim`` import it, and the harness tests compile
## those child apps on demand with a fresh ``nim c`` from
## ``tests/test_helpers.nim``'s ``compileChildApp`` (relative to the real
## source tree, with the same ``--styleCheck`` gate as the ``Justfile``).
##
## ``nim-termctl`` is NOT a dependency: nothing under ``src/``, ``tests/`` or
## ``bench/`` imports ``nim_termctl``.
##
## **What ``repro build`` / ``repro test`` run.** The ``Justfile``'s
## ``build`` and ``test`` recipes are ``repro build`` and ``repro test``; the
## graph below is what they used to run directly, leg for leg:
##
##   * the old ``build`` compiled every file of the ``Justfile``'s ``tests``
##     list; here that is one BUILD edge per file, collected into
##     ``test-builds`` (what a bare ``repro build`` builds for a library);
##   * the old ``test`` (``test-orc`` -> ``_matrix orc release on``) compiled
##     and ran every file of the same list; here each BUILD edge has an
##     EXECUTE edge that runs the binary, collected into ``test``.
##
## The list is ``posixTestStems`` on Linux and macOS, the same as the
## ``Justfile``'s ``tests`` there. On Windows the ``Justfile`` runs the
## named-pipe IPC test alone; the graph runs it and also the
## nimcache-locality probe, which imports no harness or POSIX module.
## The other matrix recipes (``test-arc``, ``test-refc``,
## ``test-threads-off``) are not part of ``just test`` and stay direct.
##
## **Compile flags.** Every BUILD edge reproduces the ``_matrix orc release
## on`` point: ``mm = "orc"``, ``defines = @["release"]``, ``--threads:on``
## (the wrapper default), ``--passC:-w`` (silences the vendored libvterm C
## warnings) and ``--path:src --path:tests``. The ``Justfile``'s
## ``--styleCheck:usages --styleCheck:error`` is not part of the typed
## ``nim c`` surface; the repo-root ``config.nims`` sets it for every compile
## in this checkout, so the graph's compiles, which read that file, keep the
## style gate. ``import nim_pty`` needs ``-lutil`` on Linux (glibc keeps
## ``openpty`` / ``forkpty`` there); the DSL edge does not run the sibling's
## nimble file, so the Linux edges pass it explicitly.
##
## **Platforms.** ``src/term_assert/ipc.nim`` serves a Unix-domain socket on
## POSIX and a Win32 named pipe on Windows. The harness corpus needs a real
## pty and screen and has no Windows fallback, so it is POSIX-only; on
## Windows the graph carries ``tests/test_ipc_windows_pipe.nim``, whose body
## exists only there, and the nimcache-locality probe.
##
## The ``tests/test_app_*.nim`` files are child apps, not suites: the harness
## tests compile and spawn them, and ``just test`` never runs them on their
## own, so they get no edge. ``tests/test_helpers.nim`` is a shared module
## and ``bench/`` is ``just bench``; neither gets an edge.
##
## **Run-time compiles.** Each harness test compiles the child apps it
## drives (``compileChildApp`` in ``tests/test_helpers.nim``) with a fresh
## ``nim c`` started through ``execCmdEx``. That compile is a real input of
## the run: every EXECUTE edge declares the repository's ``src/``,
## ``tests/``, ``config.nims`` and ``term_assert.nimble`` as inputs and
## names ``nim``, the platform C backend and (off Windows) ``sh`` as tools,
## so the run finds them on its ``PATH`` and is re-run when any of them
## changes. The programs the harness spawns as children (``echo``, ``env``,
## and the ``cat`` / ``stty`` / ``sleep`` / ... of its ``sh -c`` scripts)
## are named the same way. The sibling ``TermAssertClient`` source the child apps import
## reaches the run through the ``uses:`` entry and the run's monitored
## reads.
##
## ``tests/test_nimcache_is_worktree_local.nim`` probes the repo-root
## ``config.nims`` with ``nim dump`` at run time, so its EXECUTE edge names
## ``nim`` and the files it reads.
##
## **Scheduling.** Every harness test compiles a child app at run time and
## drives it through a real pty with sub-second read deadlines. The EXECUTE
## edges therefore share a capacity-1 pool (``term_assert.serial``) so each
## gets the CPU its timing needs. This changes only scheduling; the BUILD
## edges stay parallel.
##
## **Tool provisioning.** On Linux and macOS the ``devEnv:`` block captures
## the flake dev shell (``useFlakeDevShell()``), so ``repro exec`` / ``repro
## build`` / ``repro test`` run with the declared tools (``nim``, the C
## compiler, ``sh`` and the coreutils the children are) on ``PATH`` even when
## the caller did not enter ``nix develop`` first, and ``path`` provisioning
## is the right default there. Windows has no Nix dev shell, so it obtains
## every declared tool (``nim`` and ``gcc``) from its pinned ``tarball``
## realization instead of accepting whatever the runner's ``PATH`` happens to
## hold.

import repro_project_dsl
# ``useFlakeDevShell`` (the POSIX ``devEnv:`` below) lives in the stdlib's
# foreign-environment module.
import repro_dsl_stdlib/foreign_env

# ``ct_test_nim_unittest`` supplies ``buildNimUnittest.build(...)`` (the BUILD
# edges) and ``edge.testBinary.run(...)`` (the EXECUTE edges, which run the
# binary and key on its exit status; Nim ``unittest`` exits non-zero on a
# failed check).
import ct_test_nim_unittest

# The ``Justfile``'s ``posix-tests`` list, in its order (cheapest first).
# Keep the two in step: a file listed there and missing here is a leg
# ``just test`` would silently stop running.
const posixTestStems: seq[string] = @[
  "test_harness_spawn_echo",
  "test_harness_pilot_typing",
  "test_harness_region_text",
  "test_harness_wait_for_region_change",
  "test_harness_drain_output",
  "test_harness_signal_cleanup",
  "test_harness_tmux_sanitization",
  "test_harness_env_overrides",
  "test_harness_six_format_snapshot",
  "test_snapshot_encoder_fidelity",
  "test_styled_snapshot",
  "test_harness_screenshot_ipc",
  "test_harness_exit_ipc",
  "test_harness_ipc_error_reply",
  "test_harness_ipc_reply_write",
  "test_harness_mouse_events",
  "test_harness_mouse_drag",
  "test_harness_focus_reports",
  "test_harness_pending_input",
  "test_harness_key_modifiers",
  "test_harness_key_modes",
  "test_harness_answer_queries",
  "test_harness_close_bounded",
  "test_harness_hyperlink_assertion",
  "test_harness_notification_received",
  "test_harness_window_op_capture",
  "test_harness_synchronized_render_assertion",
  "test_harness_image_kitty",
  "test_harness_image_sixel",
  "test_harness_image_iterm2",
  "test_harness_image_assertion_workflow",
  "test_harness_parallel",
  "test_nimcache_is_worktree_local",
]

# Windows: the ``Justfile``'s Windows ``tests`` list (the named-pipe IPC
# test), plus the nimcache-locality probe, which imports no harness or POSIX
# module and so runs there too.
const windowsTestStems: seq[string] = @[
  "test_ipc_windows_pipe",
  "test_harness_ipc_reply_write",
  "test_nimcache_is_worktree_local",
]

# The test that probes ``config.nims`` with ``nim dump`` when it runs.
const nimcacheProbeStem = "test_nimcache_is_worktree_local"

package term_assert:
  # POSIX takes its toolchain from the flake dev shell; Windows has no Nix.
  devEnv:
    when not defined(windows):
      useFlakeDevShell()

  # Windows: pinned tarball realizations (no Nix there). POSIX: the tools
  # the captured Nix dev shell puts on PATH.
  defaultToolProvisioning(when defined(windows): "tarball" else: "path")

  uses:
    # Toolchain floor — the PATH-resolvable binaries the build needs. ``nim``
    # compiles every test binary (matching the nimble file's ``requires
    # "nim >= 2.0.0"``) and the run-time child-app compiles; ``gcc`` is the C
    # back-end ``nim c`` shells out to (it also compiles the vendored libvterm
    # C sources pulled in by ``import nim_libvterm``) and the linker that
    # consumes ``-lutil`` on Linux.
    "nim >=2.0"
    when defined(macosx):
      "clang"
    else:
      "gcc >=12"
    # The harness tests compile their child apps at run time through
    # ``execCmdEx``, which runs ``/bin/sh -c`` off Windows, and the children
    # they drive are real programs looked up on ``PATH``: ``echo`` and
    # ``env`` directly, and ``cat``, ``dd``, ``od``, ``sleep``, ``stty``,
    # ``tr`` and ``true`` from the ``sh -c`` scripts. A run's ``PATH`` holds
    # only the tools it names, so each is declared here and named on every
    # run (``childTools`` below).
    when not defined(windows):
      "sh"
      "echo"
      "env"
      "cat"
      "dd"
      "od"
      "sleep"
      "stty"
      "tr"
      "true"
    # Nim library-source producers, named by their WORKSPACE-PROJECT
    # (directory) names — the selector reprobuild matches against the develop
    # override / committed ``LockedDep`` — NOT the library idents. Each sibling
    # exports a ``library`` whose ``src/`` reprobuild threads onto this
    # package's ``nim c --path:`` via the ``nimPathDirs`` aux channel — NO
    # hardcoded ``../<sib>/src``:
    #   * ``nim-pty``          exports ``library nim_pty`` — ``import nim_pty``
    #     in ``src/term_assert.nim`` (umbrella ``src/nim_pty.nim``).
    #   * ``nim-libvterm``     exports ``library nim_libvterm`` —
    #     ``import nim_libvterm`` in ``src/term_assert.nim`` +
    #     ``src/term_assert/snapshot.nim`` (umbrella ``src/nim_libvterm.nim``;
    #     brings the vendored libvterm C).
    #   * ``TermAssertClient`` exports ``library term_assert_client`` —
    #     ``import term_assert_client`` in the ``test_app_exit_ipc`` /
    #     ``test_app_screenshot`` child apps that the harness tests compile at
    #     run time (umbrella ``src/term_assert_client.nim``).
    "nim-pty"
    "nim-libvterm"
    "TermAssertClient"

  # Library declaration — the ``src/`` tree is importable when this package is
  # consumed via ``uses: "term_assert"``. The umbrella is
  # ``src/term_assert.nim``; consumers may also import the submodules under
  # ``src/term_assert/`` (``ipc``, ``snapshot``) directly.
  library term_assert

  build:
    # Reprobuild's two-edge test template: one
    # compile BUILD edge + one EXECUTE edge per harness test file. BUILD
    # halves collect into ``test-builds`` (compile verification); EXECUTE
    # halves collect into ``test`` so ``repro test`` / ``repro build test``
    # materialise the runnable closure (each execute edge transitively depends
    # on its build edge).
    #
    # ``paths = @["src", "tests"]`` supplies ``--path:src`` (for ``import
    # term_assert``) and ``--path:tests`` (for ``import test_helpers``); the
    # sibling ``nim-pty`` / ``nim-libvterm`` ``src/`` trees are threaded by
    # the ``uses:`` channels, NOT hardcoded. Flags reproduce the repo's
    # default matrix point (``_matrix orc release on``): ``mm = "orc"``,
    # ``defines = @["release"]``, ``threadsOn`` (default). ``extraPassC =
    # @["-w"]`` silences the vendored libvterm C warnings; ``extraPassL`` adds
    # ``-lutil`` on Linux for the pty backend's ``openpty``/``forkpty``.
    var testBuildActions: seq[BuildActionDef] = @[]
    var testExecuteActions: seq[BuildActionDef] = @[]

    # ``-lutil`` is Linux-only (glibc splits ``openpty``/``forkpty`` into
    # ``libutil``, pulled in by ``import nim_pty``).
    const linuxPassL =
      when defined(linux): @["-lutil"]
      else: @[]

    # The repository's own sources a compile or a run reads.
    const ownSourceInputs =
      @["src", "tests", "config.nims", "term_assert.nimble"]
    # The tools a harness run invokes: ``nim`` and its C backend for the
    # child-app compile, and off Windows the ``sh`` that ``execCmdEx`` starts
    # plus the programs the children are (see ``uses:``).
    const childTools =
      @["echo", "env", "cat", "dd", "od", "sleep", "stty", "tr", "true"]
    const runtimeTools =
      when defined(windows): @["nim", "gcc"]
      elif defined(macosx): @["nim", "clang", "sh"] & childTools
      else: @["nim", "gcc", "sh"] & childTools

    # Capacity-1 pool for the EXECUTE edges (see "Scheduling" above).
    let harnessPool = buildPool("term_assert.serial", 1'u32)
    discard harnessPool

    proc emitTestPair(stem: string;
                      buildActions, executeActions: var seq[BuildActionDef]) =
      let source = "tests/" & stem & ".nim"
      let edge = buildNimUnittest.build(
        source = source,
        binary = "build/test-bin/" & stem,
        defines = @["release"],
        paths = @["src", "tests"],
        mm = "orc",
        extraPassC = @["-w"],
        extraPassL = linuxPassL,
        # ``config.nims`` carries the style gate and the nimcache placement.
        extraInputs = ownSourceInputs,
        actionId = "term_assert.test_build." & stem)
      # ``nim c`` drives the C backend by bare name, and an edge's PATH holds
      # only the tools it names, so the compile names its backend.
      when defined(macosx):
        appendRegisteredActionToolIdentityRefs(edge.action.id, ["clang"])
      else:
        appendRegisteredActionToolIdentityRefs(edge.action.id, ["gcc"])
      buildActions.add(edge.action)
      let isProbe = stem == nimcacheProbeStem
      # ``registerImplicitName = false``: the BUILD edge owns the binary
      # basename as the implicit target name.
      let executeEdge = edge.testBinary.run(
        actionId = "term_assert.test_execute." & stem,
        pool = "term_assert.serial",
        registerImplicitName = false,
        requiredBinaries = (if isProbe: @["nim"] else: @[]),
        # A run compiles child apps from ``tests/`` against ``src/`` (see
        # "Run-time compiles" above), so those trees are inputs of the run.
        extraInputs = ownSourceInputs)
      # The run-time child compile's tools: ``nim``, the C backend it
      # drives and, off Windows, the ``sh`` that ``execCmdEx`` starts.
      appendRegisteredActionToolIdentityRefs(executeEdge.id, runtimeTools)
      executeActions.add(executeEdge)

    when defined(windows):
      for stem in windowsTestStems:
        emitTestPair(stem, testBuildActions, testExecuteActions)
    else:
      for stem in posixTestStems:
        emitTestPair(stem, testBuildActions, testExecuteActions)

    discard collect("test", testExecuteActions)
    discard collect("test-builds", testBuildActions)
