## test_harness_ipc_reply_write - a client that does not read its replies
## must not pin the harness in `sendReply`. The POSIX client socket is
## non-blocking: a full kernel buffer used to make `write` return EAGAIN
## and the reply loop spin forever. The harness then stopped reading the
## child's output and stopped honouring its own time limits.
##
## Each hanging scenario runs in a child copy of this process so a stuck
## `sendReply` fails the suite by the parent's time limit instead of
## hanging the runner. The child talks to a real harness (or a real
## `IpcServer`) over a real Unix socket. The fill loop writes until the
## server drops the non-reading client; it does not assume a kernel
## buffer size, and it never reads replies (that would drain the buffer).

when defined(windows):
  import std/unittest
  suite "TermAssert: IPC reply writes":
    test "POSIX non-blocking reply writes are not used on Windows":
      skip()
      ## The Windows named-pipe `sendReply` calls `WriteFile` and either
      ## finishes, short-writes, or disconnects. It has no EAGAIN retry
      ## loop, so the POSIX busy-spin cannot occur there. Named-pipe
      ## replies, a second client, and a client that closes are covered
      ## by `test_ipc_windows_pipe`.
else:
  import std/[unittest, times, monotimes, posix, os, osproc, strtabs, strutils, json]
  import term_assert
  import term_assert/ipc

  const
    scenarioEnv = "TERM_ASSERT_IPC_REPLY_WRITE_SCENARIO"
    parentBoundMs = 20_000
      ## Parent wait for one child scenario. Long enough for a bounded
      ## reply-write timeout of a few seconds plus a second client, short
      ## enough that today's busy-spin fails the suite instead of hanging.
    replyBoundMs = 2000
    pingLine = "{\"cmd\":\"ping\"}\n"
    pingReply = "{\"ok\":true,\"pong\":true}"
    requestCapBytes = 32 * 1024 * 1024
      ## Upper bound on request bytes while filling. The loop stops as
      ## soon as the server drops the client; this cap only fails a
      ## server that neither fills nor drops.

  proc connectUnix(path: string): cint =
    let sh = posix.socket(AF_UNIX, SOCK_STREAM, 0)
    doAssert sh.cint != -1, "socket: " & $int(osLastError())
    var addrUn: Sockaddr_un
    addrUn.sun_family = typeof(addrUn.sun_family)(AF_UNIX)
    doAssert path.len < sizeof(addrUn.sun_path), "socket path too long"
    copyMem(addr addrUn.sun_path[0], cstring(path), path.len)
    addrUn.sun_path[path.len] = '\0'
    if connect(sh, cast[ptr SockAddr](addr addrUn), SockLen(sizeof(addrUn))) == -1:
      let e = osLastError()
      discard posix.close(sh.cint)
      doAssert false, "connect(" & path & "): " & osErrorMsg(e)
    result = sh.cint
    let flags = fcntl(result, F_GETFL)
    if flags != -1:
      discard fcntl(result, F_SETFL, flags or O_NONBLOCK)

  proc writeAll(fd: cint; data: string) =
    var off = 0
    while off < data.len:
      let n = posix.write(fd, unsafeAddr data[off], data.len - off)
      if n < 0:
        let e = osLastError()
        if cint(e) == EINTR: continue
        doAssert false, "write: " & osErrorMsg(e)
      doAssert n > 0, "short write"
      off += n

  proc readReplyFd(sess: var TuiTestSession; fd: cint; boundMs: int): string =
    let dl = getMonoTime() + initDuration(milliseconds = boundMs)
    while getMonoTime() < dl:
      discard sess.drainOutput(10)
      var ch: char
      let n = posix.read(fd, addr ch, 1)
      if n == 1:
        if ch == '\n': return
        result.add ch
      elif n == 0:
        doAssert false, "IPC connection closed before a reply"
      else:
        let e = osLastError()
        if cint(e) != EAGAIN and cint(e) != EINTR:
          doAssert false, "read: " & osErrorMsg(e)
    doAssert false, "no IPC reply within " & $boundMs & " ms (got so far: " &
      result.escape() & ")"

  proc peerHungUp(fd: cint): bool =
    ## True when the server has closed its end. Does not read, so unread
    ## replies stay in the kernel buffer and can keep it full.
    var pfd: TPollfd
    pfd.fd = fd
    pfd.events = POLLIN
    let r = poll(addr pfd, 1.Tnfds, 0)
    if r <= 0: return false
    result = (pfd.revents and (POLLHUP or POLLERR or POLLNVAL)) != 0

  proc startIdleSession(): TuiTestSession =
    let sleepExe = findExe("sleep", followSymlinks = false)
    doAssert sleepExe.len > 0, "no sleep on PATH"
    result = newTuiTest(sleepExe, @["30"]).width(40).height(8).spawn()
    doAssert result.isAlive(), "the idle child (" & sleepExe & ") is not running"

  proc acceptWithin(s: var IpcServer; boundMs: int) =
    let dl = getMonoTime() + initDuration(milliseconds = boundMs)
    while getMonoTime() < dl:
      if acceptClientNb(s): return
    doAssert false, "no client accepted within " & $boundMs & " ms"

  proc readOneCommand(s: var IpcServer; boundMs: int): IpcCmd =
    var cmds: seq[IpcCmd]
    let dl = getMonoTime() + initDuration(milliseconds = boundMs)
    while getMonoTime() < dl:
      discard readPendingNb(s, cmds)
      if cmds.len > 0: return cmds[0]
    doAssert false, "no IPC command within " & $boundMs & " ms"

  proc handshake(sess: var TuiTestSession; fd: cint) =
    writeAll(fd, pingLine)
    let reply = readReplyFd(sess, fd, replyBoundMs)
    doAssert reply == pingReply, "handshake ping reply was " & reply.escape()

  proc serveSecondClient(sess: var TuiTestSession) =
    let fd = connectUnix(sess.ipcSocketPath())
    handshake(sess, fd)
    discard posix.close(fd)

  proc fillWithoutReading(sess: var TuiTestSession; fd: cint): int =
    ## Write ping requests and pump the harness until the server drops
    ## this client. Returns the request bytes written. Never reads.
    var pending = ""
    var written = 0
    while written < requestCapBytes:
      if pending.len == 0:
        pending = pingLine
      var off = 0
      var writeClosed = false
      while off < pending.len:
        let n = posix.write(fd, unsafeAddr pending[off], pending.len - off)
        if n < 0:
          let e = osLastError()
          if cint(e) == EINTR: continue
          if cint(e) == EAGAIN: break
          writeClosed = true
          break
        if n == 0:
          writeClosed = true
          break
        off += n
      if off > 0:
        written += off
        pending = pending[off .. ^1]
      discard sess.drainOutput(10)
      if writeClosed or peerHungUp(fd):
        return written
    doAssert false, "non-reading client was not dropped after " &
      $written & " request bytes"

  proc scenarioNormalClient() =
    var sess = startIdleSession()
    let fd = connectUnix(sess.ipcSocketPath())
    handshake(sess, fd)
    for _ in 0 ..< 20:
      writeAll(fd, pingLine)
      let reply = readReplyFd(sess, fd, replyBoundMs)
      doAssert reply == pingReply, "ping reply was " & reply.escape()
    discard posix.close(fd)
    serveSecondClient(sess)
    sess.close()

  proc scenarioFillThenSecondClient() =
    var sess = startIdleSession()
    let fd = connectUnix(sess.ipcSocketPath())
    # Stay connected, send requests, never read a reply.
    let wrote = fillWithoutReading(sess, fd)
    doAssert wrote >= pingLine.len, "fill client wrote no complete request"
    # The server has closed; leftover replies can be read now. A drop
    # that happened before any reply was queued would fail here.
    var leftover = 0
    var ch: char
    while true:
      let n = posix.read(fd, addr ch, 1)
      if n <= 0: break
      if ch == '\n': inc leftover
    doAssert leftover > 0, "non-reading client received no replies before the drop"
    discard posix.close(fd)
    # The harness must still pump: a later client is served.
    serveSecondClient(sess)
    # And the child's output path is alive: drain returns.
    discard sess.drainOutput(20)
    doAssert sess.isAlive(), "idle child died while the reply buffer filled"
    sess.close()

  proc scenarioFillWithEintr() =
    ## Signals during the bounded wait must not stretch the timeout.
    proc onUsr1(sig: cint) {.noconv.} =
      discard sig
    signal(SIGUSR1, onUsr1)
    var sess = startIdleSession()
    let fd = connectUnix(sess.ipcSocketPath())
    let t0 = getMonoTime()
    # Keep filling on this thread; a second thread is unnecessary: poll
    # is interrupted by SIGUSR1 delivered to this process. Raise from a
    # helper process so the wait is in progress.
    let shExe = findExe("sh", followSymlinks = false)
    doAssert shExe.len > 0, "no sh on PATH"
    let killer = startProcess(shExe, args = ["-c",
      "while kill -USR1 " & $getCurrentProcessId() &
      " 2>/dev/null; do :; done"], options = {poParentStreams})
    let wrote = fillWithoutReading(sess, fd)
    killer.terminate()
    discard killer.waitForExit(2000)
    if killer.running: killer.kill()
    killer.close()
    let took = (getMonoTime() - t0).inMilliseconds
    doAssert wrote >= pingLine.len, "fill client wrote no complete request"
    # A few seconds of reply-write timeout plus fill work. An EINTR that
    # restarted a fresh timeout on every signal would run far past this.
    doAssert took < 15_000, "fill with EINTR took " & $took & " ms"
    discard posix.close(fd)
    serveSecondClient(sess)
    sess.close()

  proc scenarioEarlyClose() =
    ## Request already read, then the client closes, then the reply is
    ## written. Restore SIGPIPE's default so a missing per-socket guard
    ## ends this process; Nim's runtime otherwise ignores SIGPIPE.
    signal(SIGPIPE, SIG_DFL)
    var srv = startIpcServer()
    let fd = connectUnix(srv.socketPath)
    acceptWithin(srv, replyBoundMs)
    writeAll(fd, pingLine)
    let cmd = readOneCommand(srv, replyBoundMs)
    doAssert cmd.kind == icPing
    discard posix.close(fd)
    sendReply(srv, true, %*{"pong": true})
    # Survived the write. A later client is accepted on the same server.
    let fd2 = connectUnix(srv.socketPath)
    acceptWithin(srv, replyBoundMs)
    writeAll(fd2, pingLine)
    let cmd2 = readOneCommand(srv, replyBoundMs)
    doAssert cmd2.kind == icPing
    sendReply(srv, true, %*{"pong": true})
    var got = ""
    let dl = getMonoTime() + initDuration(milliseconds = replyBoundMs)
    while getMonoTime() < dl and not got.endsWith("\n"):
      var ch: char
      let n = posix.read(fd2, addr ch, 1)
      if n == 1: got.add ch
      elif n < 0:
        let e = osLastError()
        if cint(e) != EAGAIN and cint(e) != EINTR:
          doAssert false, "read: " & osErrorMsg(e)
    doAssert got == pingReply & "\n", "second client reply was " & got.escape()
    discard posix.close(fd2)
    closeServer(srv)

  proc scenarioEarlyCloseHarness() =
    ## Same close-during-reply, through a live harness session.
    signal(SIGPIPE, SIG_DFL)
    var sess = startIdleSession()
    let fd = connectUnix(sess.ipcSocketPath())
    handshake(sess, fd)
    writeAll(fd, pingLine)
    discard posix.close(fd)
    discard sess.drainOutput(50)
    serveSecondClient(sess)
    sess.close()

  proc runScenario(name: string) =
    case name
    of "normal": scenarioNormalClient()
    of "fill": scenarioFillThenSecondClient()
    of "eintr": scenarioFillWithEintr()
    of "close": scenarioEarlyClose()
    of "close-harness": scenarioEarlyCloseHarness()
    else:
      doAssert false, "unknown scenario " & name

  proc runChild(scenario: string; boundMs: int) =
    var env = newStringTable(modeCaseSensitive)
    for k, v in envPairs():
      env[k] = v
    env[scenarioEnv] = scenario
    let p = startProcess(getAppFilename(), env = env, options = {poParentStreams})
    let dl = getMonoTime() + initDuration(milliseconds = boundMs)
    var timedOut = false
    while p.running:
      if getMonoTime() >= dl:
        timedOut = true
        p.terminate()
        discard p.waitForExit(2000)
        if p.running: p.kill()
        break
      # Bound the parent wait without a fixed sleep: poll with a short
      # timeout so a stuck child is noticed promptly.
      discard poll(nil, 0.Tnfds, 10)
    let code = p.waitForExit(2000)
    p.close()
    doAssert not timedOut, "scenario " & scenario & " exceeded " & $boundMs &
      " ms (sendReply likely busy-spun)"
    doAssert code == 0, "scenario " & scenario & " exited " & $code

  let childScenario = getEnv(scenarioEnv)
  if childScenario.len > 0:
    runScenario(childScenario)
    quit(QuitSuccess)

  suite "TermAssert: IPC reply writes":
    test "a client that reads replies is served, including a later client":
      runChild("normal", parentBoundMs)

    test "a client that never reads is dropped, and the next client is served":
      runChild("fill", parentBoundMs)

    test "EINTR during a full reply buffer does not extend the wait":
      runChild("eintr", parentBoundMs)

    test "a client that closes before the reply does not raise SIGPIPE":
      runChild("close", parentBoundMs)

    test "a harness client that closes after a request does not end the session":
      runChild("close-harness", parentBoundMs)
