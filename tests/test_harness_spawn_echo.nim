## test_harness_spawn_echo - the simplest possible end-to-end check:
## `newTuiTest("echo", @["hello"]).spawn()` ends with "hello" visible
## in the screen contents.

import std/[unittest, options, times, os, strutils]
import term_assert

proc requireBin(name: string): string =
  for dir in getEnv("PATH").split(':'):
    if dir.len == 0: continue
    let candidate = dir / name
    if fileExists(candidate): return candidate
  for fb in ["/bin/" & name, "/usr/bin/" & name]:
    if fileExists(fb): return fb
  raise newException(IOError, "binary not found: " & name)

# Both limits below are hang bounds, never a pass condition: the waits return
# as soon as "hello" is on the screen and the child has exited. A fixed idle
# threshold (`drainOutput(80)`) would instead read the screen after 80 ms of
# silence, which on a loaded host can come before `echo` has even run.
const hangBound = initDuration(seconds = 30)

proc screenAfterHello(sess: var TuiTestSession): string =
  sess.waitForText("hello", hangBound)
  sess.screenContents()

template checkEchoesHello(bin: string; args: seq[string]) =
  ## A template, so that a failed `check` fails the test it runs in.
  var sess = newTuiTest(bin, args).width(80).height(24).spawn()
  let txt = screenAfterHello(sess)
  check txt.contains("hello")
  let ec = sess.waitExit(hangBound)
  check ec.isSome
  check ec.get == 0
  sess.close()

suite "M28 harness: spawn echo":
  test "echo hello":
    checkEchoesHello(requireBin("echo"), @["hello"])

  test "echo hello from a child that starts late":
    # What a loaded host does to `echo`: nothing reaches the pty for a
    # while after spawn. The screen must be read once "hello" arrives, not
    # after some fixed stretch of silence.
    checkEchoesHello(requireBin("sh"),
      @["-c", "sleep 0.3; exec " & quoteShell(requireBin("echo")) & " hello"])
