## test_harness_exit_ipc - child requests a clean exit via the companion
## client; harness sees the exit code and pty closes.

import std/[unittest, times, options, os, strutils]
import term_assert
import test_helpers

suite "M28 harness: exit IPC":
  test "child requests exit 0":
    compileChildApp("test_app_exit_ipc")
    let bin = childAppPath("test_app_exit_ipc")
    var sess = newTuiTest(bin, @[]).width(80).height(24).spawn()
    let ec = sess.waitExit(initDuration(seconds = 5))
    check ec.isSome
    check ec.get == 0
    sess.close()

  test "a child binary newer than its source is rebuilt, not reused":
    # A child binary that is newer than `tests/<stem>.nim` can still be built
    # from older inputs: the child also compiles `src/` and the
    # TermAssertClient sources, which an edit can change while the child's own
    # file stays untouched. Plant such a binary, newer than its source and
    # behaving differently from the current sources, and check that the
    # harness runs a child built from the current sources instead.
    let bin = childAppPath("test_app_exit_ipc")
    createDir(bin.parentDir)
    writeFile(bin, "#!/bin/sh\nprintf 'stale-child\\r\\n'\nexit 42\n")
    setFilePermissions(bin, {fpUserRead, fpUserWrite, fpUserExec})
    setLastModificationTime(bin, getTime() + initDuration(hours = 1))
    compileChildApp("test_app_exit_ipc")
    var sess = newTuiTest(bin, @[]).width(80).height(24).spawn()
    let ec = sess.waitExit(initDuration(seconds = 5))
    check ec.isSome
    check ec.get == 0
    check "stale-child" notin sess.screenContents()
    sess.close()
