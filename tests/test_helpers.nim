## test_helpers.nim - shared utilities for TermAssert integration tests.
##
## Every test compiles a tiny child app on demand (via `compileChildApp`),
## then spawns it under the harness. The child apps live in this same
## `tests/` directory with the prefix `test_app_`.

import std/[os, osproc, monotimes, times, compilesettings]

const tagDir = "test-logs"

const termAssertClientSrc = block:
  # The directory that provides `term_assert_client` to THIS test's own
  # compile: the first `--path` entry holding `term_assert_client.nim`. The
  # `Justfile` passes the sibling checkout's `src/`, the repro graph the
  # TermAssertClient `src/` it resolved, so a child app compiles against the
  # same client sources as the test that drives it, never against whatever a
  # fixed `../TermAssertClient/src` holds. Empty when the test was compiled
  # without the client on its path.
  var found = ""
  for dir in querySettingSeq(searchPaths):
    if found.len == 0 and fileExists(dir / "term_assert_client.nim"):
      found = dir
  found

proc childAppPath*(stem: string): string =
  ## Return the compiled-binary path for a child-app stem like
  ## "echo_keys". The binary is built into `test-logs/` so it doesn't
  ## clutter `tests/`.
  let here = currentSourcePath().parentDir()
  let outDir = here.parentDir() / tagDir
  outDir / stem

proc compileChildApp*(stem: string) =
  ## Compile `tests/<stem>.nim` into `test-logs/<stem>`, every time. The
  ## harness tests can then exec the binary directly.
  ##
  ## An existing binary is never reused: besides its own file, the child
  ## compiles `src/`, `config.nims` and the TermAssertClient sources, so a
  ## binary newer than `tests/<stem>.nim` can still come from older inputs,
  ## and the test would then pass or fail on code that is no longer there.
  ## Nim's per-checkout nimcache keeps the rebuild to the modules that changed.
  ## The old binary is removed first, so a failed compile leaves none behind.
  let here = currentSourcePath().parentDir()
  let src = here / (stem & ".nim")
  let outDir = here.parentDir() / tagDir
  createDir(outDir)
  let outBin = outDir / stem
  removeFile(outBin)
  var extraPaths = "--path:" & quoteShell(here.parentDir() / "src")
  if termAssertClientSrc.len > 0:
    extraPaths.add(" --path:" & quoteShell(termAssertClientSrc))
  let cmd = "nim c --styleCheck:usages --styleCheck:error --mm:orc -d:release --threads:on " &
            extraPaths & " -o:" & quoteShell(outBin) & " " & quoteShell(src)
  let (output, code) = execCmdEx(cmd)
  if code != 0:
    var msg = "failed to compile child app " & stem & ":\n" & output
    if termAssertClientSrc.len == 0:
      msg.add("\n(term_assert_client.nim was on no --path of this test's " &
              "compile, so the child app was compiled without it)")
    raise newException(IOError, msg)

proc waitWithDeadline*(deadlineMs: int; check: proc(): bool {.closure.}): bool =
  ## Wait until `check()` returns true or the deadline elapses. Polls
  ## every 10 ms.
  let dl = getMonoTime() + initDuration(milliseconds = deadlineMs)
  while getMonoTime() < dl:
    if check(): return true
    sleep(10)
  return false
