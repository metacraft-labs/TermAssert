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
    stateFileEnv = "TERM_ASSERT_IPC_REPLY_WRITE_STATE"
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

  proc recordState(kind, value: string) =
    let statePath = getEnv(stateFileEnv)
    if statePath.len == 0: return
    let f = open(statePath, fmAppend)
    try:
      f.writeLine(kind & "=" & value)
      f.flushFile()
    finally:
      f.close()

  proc unrecordPid(pid: int) =
    if pid > 0:
      recordState("reaped", $pid)

  proc parseState(statePath: string):
      tuple[socks: seq[string], activePids: seq[cint], allPids: seq[cint]] =
    if not fileExists(statePath): return
    for line in readFile(statePath).splitLines():
      if line.startsWith("sock="):
        let sock = line[5 .. ^1]
        if sock.len > 0: result.socks.add sock
      elif line.startsWith("pid="):
        let raw = line[4 .. ^1]
        if raw.len > 0:
          let p = cint(parseInt(raw))
          result.allPids.add p
          result.activePids.add p
      elif line.startsWith("reaped="):
        let raw = line[7 .. ^1]
        if raw.len > 0:
          let p = cint(parseInt(raw))
          var kept: seq[cint]
          for x in result.activePids:
            if x != p: kept.add x
          result.activePids = kept

  proc pathExists(p: string): bool =
    var st: Stat
    posix.lstat(cstring(p), st) == 0

  proc isZombie(pid: cint): bool =
    ## A process that has ended but that its parent has not waited for yet.
    ## An orphan stays one for good where process 1 collects nobody, as in
    ## some containers, and `kill(pid, 0)` still finds it.
    when defined(linux):
      let stat =
        try: readFile("/proc/" & $pid & "/stat")
        except IOError: return false
      # The state follows the command name, which may hold ")" itself.
      let at = stat.rfind(')')
      result = at >= 0 and at + 2 < stat.len and stat[at + 2] in {'Z', 'X'}

  proc pidIsAlive(pid: cint): bool =
    if pid <= 0: return false
    if posix.kill(Pid(pid), 0) == 0: return not isZombie(pid)
    cint(osLastError()) == EPERM

  proc stopPid(pid: cint) =
    if pid <= 0: return
    discard posix.kill(Pid(pid), SIGTERM)
    let dl = getMonoTime() + initDuration(milliseconds = 500)
    while getMonoTime() < dl and pidIsAlive(pid):
      discard poll(nil, 0.Tnfds, 10)
    if pidIsAlive(pid):
      discard posix.kill(Pid(pid), SIGKILL)
      let dl2 = getMonoTime() + initDuration(milliseconds = 500)
      while getMonoTime() < dl2 and pidIsAlive(pid):
        discard poll(nil, 0.Tnfds, 10)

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

  var lastIdleChildPid = 0

  proc startIdleSession(): TuiTestSession =
    let shExe = findExe("sh", followSymlinks = false)
    let sleepExe = findExe("sleep", followSymlinks = false)
    doAssert shExe.len > 0, "no sh on PATH"
    doAssert sleepExe.len > 0, "no sleep on PATH"
    let pidFile = getTempDir() / ("TermAssert-idle-pid-" & $getCurrentProcessId() & ".txt")
    if fileExists(pidFile): removeFile(pidFile)
    result = newTuiTest(shExe, @["-c", "echo $$ > \"$1\"; exec \"$2\" 30", "_", pidFile, sleepExe])
      .width(40).height(8).spawn()
    recordState("sock", result.ipcSocketPath())
    doAssert result.isAlive(), "the idle child (" & sleepExe & ") is not running"
    let dl = getMonoTime() + initDuration(milliseconds = 2000)
    var childPid = ""
    while getMonoTime() < dl:
      if fileExists(pidFile):
        let content = readFile(pidFile)
        if '\n' in content:
          childPid = content.strip()
          break
      discard poll(nil, 0.Tnfds, 5)
    if fileExists(pidFile): removeFile(pidFile)
    doAssert childPid.len > 0, "idle child did not report its pid"
    lastIdleChildPid = parseInt(childPid)
    recordState("pid", childPid)

  proc closeIdleSession(sess: var TuiTestSession) =
    sess.close()
    unrecordPid(lastIdleChildPid)
    lastIdleChildPid = 0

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
    ## Write ping requests in batches and pump the harness until the server
    ## drops this client. Returns the request bytes written. Never reads.
    const batchLines = 256
    var batch = newStringOfCap(pingLine.len * batchLines)
    for _ in 0 ..< batchLines:
      batch.add pingLine
    var off = 0
    var written = 0
    while written < requestCapBytes:
      var writeClosed = false
      while written < requestCapBytes:
        if off == batch.len: off = 0
        let n = posix.write(fd, unsafeAddr batch[off], batch.len - off)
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
        written += n
      discard sess.drainOutput(0)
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
    closeIdleSession(sess)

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
    closeIdleSession(sess)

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
    let killerPid = killer.processID()
    recordState("pid", $killerPid)
    let wrote = fillWithoutReading(sess, fd)
    killer.terminate()
    discard killer.waitForExit(2000)
    if killer.running:
      killer.kill()
      discard killer.waitForExit(2000)
    killer.close()
    unrecordPid(killerPid)
    let took = (getMonoTime() - t0).inMilliseconds
    doAssert wrote >= pingLine.len, "fill client wrote no complete request"
    # A few seconds of reply-write timeout plus fill work. An EINTR that
    # restarted a fresh timeout on every signal would run far past this.
    doAssert took < 15_000, "fill with EINTR took " & $took & " ms"
    discard posix.close(fd)
    serveSecondClient(sess)
    closeIdleSession(sess)

  proc scenarioEarlyClose() =
    ## Request already read, then the client closes, then the reply is
    ## written. Restore SIGPIPE's default so a missing per-socket guard
    ## ends this process; Nim's runtime otherwise ignores SIGPIPE.
    signal(SIGPIPE, SIG_DFL)
    var srv = startIpcServer()
    recordState("sock", srv.socketPath)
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
    closeIdleSession(sess)

  proc cExit(code: cint) {.importc: "_exit", header: "<unistd.h>", noreturn.}

  proc measureReplyBufCapacity(replyLine: string): tuple[replies, bytes: int] =
    ## Count how many replies fill a Unix stream socket buffer on this OS
    ## without assuming a buffer size.
    var fds: array[2, cint]
    doAssert socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0,
      "socketpair: " & osErrorMsg(osLastError())
    defer:
      discard posix.close(fds[0])
      discard posix.close(fds[1])
    let flags = fcntl(fds[0], F_GETFL)
    if flags != -1:
      discard fcntl(fds[0], F_SETFL, flags or O_NONBLOCK)
    var replies = 0
    var bytes = 0
    while bytes < requestCapBytes:
      let n = posix.write(fds[0], unsafeAddr replyLine[0], replyLine.len)
      if n < 0:
        let e = cint(osLastError())
        if e == EINTR: continue
        if e == EAGAIN: break
        doAssert false, "probe write: " & osErrorMsg(osLastError())
      if n == 0: break
      bytes += n
      inc replies
      if n < replyLine.len: break
    (replies, bytes)

  proc scenarioSlowDrip() =
    ## A client pipelines enough invalid-JSON lines ("x\n", 2 bytes -> 36-byte
    ## error reply) to fill the OS reply buffer ~8 times over, bounded by
    ## counting rather than filling the whole request socket indiscriminately.
    ## A forked reader starts dripping once the first reply byte arrives and
    ## reports that start time so only reply-writing time is measured.
    const errLine = "x\n"
    const errReplyLine = "{\"ok\":false,\"error\":\"invalid JSON\"}\n"
    let (repliesToFill, replyBufBytes) = measureReplyBufCapacity(errReplyLine)
    doAssert repliesToFill > 0 and replyBufBytes > 0, "reply buffer probe failed"
    let targetRequests = min(max(repliesToFill * 8, 64), 65_536)
    let targetBytes = targetRequests * errLine.len

    var sess = startIdleSession()
    let fd = connectUnix(sess.ipcSocketPath())
    handshake(sess, fd)
    const batchLines = 2048
    var batch = newStringOfCap(errLine.len * batchLines)
    for _ in 0 ..< batchLines:
      batch.add errLine
    var written = 0
    while written < targetBytes:
      let want = min(batch.len, targetBytes - written)
      let n = posix.write(fd, unsafeAddr batch[0], want)
      if n < 0:
        let e = osLastError()
        if cint(e) == EINTR: continue
        if cint(e) == EAGAIN: break
        doAssert false, "write: " & osErrorMsg(e)
      if n == 0: break
      written += n
    doAssert written >= errLine.len * repliesToFill * 2,
      "did not queue enough pipelined requests (wrote " & $written & " bytes)"

    var startPipe: array[2, cint]
    doAssert posix.pipe(startPipe) == 0, "pipe: " & osErrorMsg(osLastError())
    let dripBytes = max(replyBufBytes, 4096)
    let tBase = getMonoTime()
    let readerPid = posix.fork()
    doAssert readerPid >= 0, "fork failed"
    if readerPid == 0:
      discard posix.close(startPipe[0])
      var pfd: TPollfd
      pfd.fd = fd
      pfd.events = POLLIN
      while true:
        let r = poll(addr pfd, 1.Tnfds, 10_000)
        if r < 0 and cint(osLastError()) == EINTR: continue
        break
      var startMs: int64 = (getMonoTime() - tBase).inMilliseconds
      discard posix.write(startPipe[1], addr startMs, sizeof(startMs))
      discard posix.close(startPipe[1])
      var buf: array[4096, char]
      for _ in 0 ..< 6:
        discard poll(nil, 0.Tnfds, 1500)
        var got = 0
        var eof = false
        while got < dripBytes:
          let want = min(buf.len, dripBytes - got)
          let n = posix.read(fd, addr buf[0], want)
          if n == 0:
            eof = true
            break
          if n < 0:
            let e = cint(osLastError())
            if e == EINTR: continue
            if e == EAGAIN: break
            eof = true
            break
          got += n
        if eof: break
      cExit(0)
    discard posix.close(startPipe[1])
    recordState("pid", $int(readerPid))
    discard sess.drainOutput(0)
    let endMs = (getMonoTime() - tBase).inMilliseconds
    discard posix.kill(readerPid, SIGTERM)
    var st: cint = 0
    discard waitpid(readerPid, st, 0)
    unrecordPid(int(readerPid))
    var startMs: int64 = -1
    let gotStart = posix.read(startPipe[0], addr startMs, sizeof(startMs))
    discard posix.close(startPipe[0])
    doAssert gotStart == sizeof(startMs) and startMs >= 0,
      "reader never observed first reply byte"
    let writeMs = endMs - startMs
    doAssert peerHungUp(fd), "slow-drip client was not dropped"
    doAssert writeMs < 7_000, "slow-drip reply writing stretched to " & $writeMs & " ms"
    discard posix.close(fd)
    serveSecondClient(sess)
    closeIdleSession(sess)

  proc scenarioHang() =
    ## Deliberately hangs after starting an idle session so the parent's
    ## timeout path can be verified to clean up socket and child PID.
    ## Ignore SIGHUP so the idle child does not exit coincidentally on PTY
    ## close when the scenario process is terminated.
    signal(SIGHUP, SIG_IGN)
    var sess = startIdleSession()
    discard sess
    discard poll(nil, 0.Tnfds, 30_000)

  proc scenarioPromptReaderSlowWork() =
    ## Harness work between replies (e.g., rendering screenshots) can exceed
    ## the reply-write deadline; a client that reads promptly and never fills
    ## its socket buffer must still receive every reply.
    var srv = startIpcServer()
    recordState("sock", srv.socketPath)
    let fd = connectUnix(srv.socketPath)
    acceptWithin(srv, replyBoundMs)
    const count = 20
    var payload = ""
    for _ in 0 ..< count:
      payload.add pingLine
    writeAll(fd, payload)
    var cmds: seq[IpcCmd]
    let readDl = getMonoTime() + initDuration(milliseconds = replyBoundMs)
    while cmds.len < count and getMonoTime() < readDl:
      discard readPendingNb(srv, cmds)
    doAssert cmds.len == count, "expected " & $count & " cmds, got " & $cmds.len
    let shortDeadline = getMonoTime() + initDuration(milliseconds = 50)
    var received = 0
    for _ in 0 ..< count:
      # Simulate 10 ms of harness work per command (200 ms total > 50 ms).
      discard poll(nil, 0.Tnfds, 10)
      sendReply(srv, true, %*{"pong": true}, shortDeadline)
      var got = ""
      let rdl = getMonoTime() + initDuration(milliseconds = replyBoundMs)
      while getMonoTime() < rdl and not got.endsWith("\n"):
        var ch: char
        let n = posix.read(fd, addr ch, 1)
        if n == 1: got.add ch
        elif n == 0:
          doAssert false, "client closed after " & $received & "/" & $count &
            " replies even though it read promptly"
        else:
          let e = osLastError()
          if cint(e) != EAGAIN and cint(e) != EINTR:
            doAssert false, "read: " & osErrorMsg(e)
      doAssert got == pingReply & "\n", "reply #" & $received & " was " & got.escape()
      inc received
    doAssert received == count
    discard posix.close(fd)
    closeServer(srv)

  proc scenarioDrainManyLines() =
    ## 50,000 short lines in one readPendingNb round must finish quickly,
    ## preserve order, skip empty lines, and retain a trailing partial line.
    var srv = startIpcServer()
    recordState("sock", srv.socketPath)
    let fd = connectUnix(srv.socketPath)
    acceptWithin(srv, replyBoundMs)
    var bufSize: cint = 262_144
    discard setsockopt(SocketHandle(fd), SOL_SOCKET, SO_SNDBUF,
                       addr bufSize, SockLen(sizeof(bufSize)))
    const errCount = 49_998
    var payload = newStringOfCap(errCount * 2 + 64)
    for _ in 0 ..< errCount:
      payload.add "x\n"
    payload.add pingLine
    payload.add "\n"
    payload.add "{\"cmd\":\"exit\"}\n"
    payload.add "{\"cmd\":\"pi"
    writeAll(fd, payload)
    var cmds: seq[IpcCmd]
    let t0 = getMonoTime()
    let ok = readPendingNb(srv, cmds)
    let took = (getMonoTime() - t0).inMilliseconds
    doAssert ok, "readPendingNb reported disconnect"
    doAssert cmds.len == errCount + 2,
      "expected " & $(errCount + 2) & " cmds in one round, got " & $cmds.len
    doAssert cmds[0].kind == icError
    doAssert cmds[errCount - 1].kind == icError
    doAssert cmds[errCount].kind == icPing
    doAssert cmds[errCount + 1].kind == icExit
    doAssert took < 500, "drainCommands on 50,000 lines took " & $took & " ms"
    # Complete the trailing partial line and check it arrives cleanly.
    writeAll(fd, "ng\"}\n")
    var tail: seq[IpcCmd]
    discard readPendingNb(srv, tail)
    doAssert tail.len == 1 and tail[0].kind == icPing,
      "trailing partial line did not complete cleanly (len=" & $tail.len & ")"
    discard posix.close(fd)
    closeServer(srv)

  proc runScenario(name: string) =
    case name
    of "normal": scenarioNormalClient()
    of "fill": scenarioFillThenSecondClient()
    of "eintr": scenarioFillWithEintr()
    of "slow-drip": scenarioSlowDrip()
    of "hang": scenarioHang()
    of "close": scenarioEarlyClose()
    of "close-harness": scenarioEarlyCloseHarness()
    of "prompt-slow-work": scenarioPromptReaderSlowWork()
    of "drain-many": scenarioDrainManyLines()
    else:
      doAssert false, "unknown scenario " & name

  proc cleanupScenarioState(statePath: string) =
    let st = parseState(statePath)
    for sock in st.socks:
      discard unlink(cstring(sock))
    for pid in st.activePids:
      stopPid(pid)

  proc runChildRaw(scenario: string; boundMs: int; statePath: string;
                   waitForRecord = false; recordLimitMs = 10_000):
      tuple[timedOut: bool, code: int] =
    var env = newStringTable(modeCaseSensitive)
    for k, v in envPairs():
      env[k] = v
    env[scenarioEnv] = scenario
    env[stateFileEnv] = statePath
    let p = startProcess(getAppFilename(), env = env, options = {poParentStreams})
    if waitForRecord:
      let recDl = getMonoTime() + initDuration(milliseconds = recordLimitMs)
      while p.running and getMonoTime() < recDl:
        let st = parseState(statePath)
        if st.socks.len > 0 and st.activePids.len > 0:
          break
        discard poll(nil, 0.Tnfds, 10)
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
    if timedOut or code != 0:
      cleanupScenarioState(statePath)
    (timedOut, code)

  proc runChild(scenario: string; boundMs: int) =
    let statePath = getTempDir() / ("TermAssert-state-" & $getCurrentProcessId() & "-" & scenario & ".txt")
    if fileExists(statePath): removeFile(statePath)
    defer:
      if fileExists(statePath): removeFile(statePath)
    let (timedOut, code) = runChildRaw(scenario, boundMs, statePath)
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

    test "a slow-drip client reading a little room per second still hits one round limit":
      runChild("slow-drip", parentBoundMs)

    test "a timed-out scenario cleans up its socket file and idle child process":
      let statePath = getTempDir() / ("TermAssert-hang-state-" & $getCurrentProcessId() & ".txt")
      if fileExists(statePath): removeFile(statePath)
      let (timedOut, _) = runChildRaw("hang", 50, statePath,
                                      waitForRecord = true, recordLimitMs = 10_000)
      check timedOut
      let st = parseState(statePath)
      if fileExists(statePath): removeFile(statePath)
      check st.socks.len > 0
      check st.activePids.len > 0
      for sock in st.socks:
        let exists = pathExists(sock)
        if exists: discard unlink(cstring(sock))
        check not exists
      for pid in st.activePids:
        let alive = pidIsAlive(pid)
        if alive: stopPid(pid)
        check not alive

    test "a waited-for helper PID is removed from the cleanup record":
      let statePath = getTempDir() / ("TermAssert-reaped-state-" & $getCurrentProcessId() & ".txt")
      if fileExists(statePath): removeFile(statePath)
      defer:
        if fileExists(statePath): removeFile(statePath)
      let (timedOut, code) = runChildRaw("slow-drip", parentBoundMs, statePath)
      check not timedOut
      check code == 0
      let st = parseState(statePath)
      check st.allPids.len >= 2
      check st.activePids.len == 0

    test "a client that closes before the reply does not raise SIGPIPE":
      runChild("close", parentBoundMs)

    test "a harness client that closes after a request does not end the session":
      runChild("close-harness", parentBoundMs)

    test "a client that reads promptly gets every reply even when round work exceeds the deadline":
      runChild("prompt-slow-work", parentBoundMs)

    test "drainCommands handles 50000 short lines in one round without quadratic copying":
      runChild("drain-many", parentBoundMs)
