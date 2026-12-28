## test_harness_ipc_error_reply - every non-empty IPC request line gets
## exactly one reply, in request order, over a real Unix-socket connection.
## A line the harness cannot understand must not leave the client blocked
## in its read; the connection stays usable for the next request.

import std/[unittest, times, monotimes, posix, json, strutils, os]
import term_assert

const replyBoundMs = 2000
  ## Hang bound for one reply. The harness answers from the pump, so a
  ## healthy reply arrives well inside this; a missing reply fails here
  ## instead of blocking the suite forever.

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

proc readReply(sess: var TuiTestSession; fd: cint; boundMs: int): string =
  ## Pump the harness and read one newline-terminated reply, or fail when
  ## `boundMs` elapses with no complete line.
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

proc startIdleSession(): TuiTestSession =
  # `sleep` comes from PATH: NixOS has no /bin/sleep. followSymlinks = false keeps
  # the name: a coreutils multi-call link resolved to its target would start
  # `coreutils 30`, which exits at once. A missing or dead program
  # would leave a dead child that no IPC case below could tell apart.
  let sleepExe = findExe("sleep", followSymlinks = false)
  doAssert sleepExe.len > 0, "no sleep on PATH"
  result = newTuiTest(sleepExe, @["30"]).width(40).height(8).spawn()
  doAssert result.isAlive(), "the idle child (" & sleepExe & ") is not running"

proc attachClient(sess: var TuiTestSession): cint =
  result = connectUnix(sess.ipcSocketPath())
  # Drive accept + a handshake ping so later cases start on a live connection.
  writeAll(result, "{\"cmd\":\"ping\"}\n")
  let reply = readReply(sess, result, replyBoundMs)
  doAssert reply == "{\"ok\":true,\"pong\":true}",
    "handshake ping reply was " & reply.escape()

proc expectErrorThenPing(sess: var TuiTestSession; fd: cint; line, problem: string) =
  writeAll(fd, line & "\n")
  let errLine = readReply(sess, fd, replyBoundMs)
  let err = parseJson(errLine)
  check err.kind == JObject
  check err.hasKey("ok") and err["ok"].kind == JBool and err["ok"].bval == false
  check err.hasKey("error") and err["error"].kind == JString
  check err["error"].str.contains(problem)
  check errLine.len <= 80
  check not errLine.contains(line)
  writeAll(fd, "{\"cmd\":\"ping\"}\n")
  let pong = readReply(sess, fd, replyBoundMs)
  check pong == "{\"ok\":true,\"pong\":true}"

suite "TermAssert: IPC error replies":
  test "valid ping, screenshot and exit replies stay byte-for-byte":
    var sess = startIdleSession()
    let fd = attachClient(sess)
    writeAll(fd, "{\"cmd\":\"screenshot\",\"label\":\"main\"}\n")
    check readReply(sess, fd, replyBoundMs) == "{\"ok\":true}"
    writeAll(fd, "{\"cmd\":\"exit\",\"code\":0}\n")
    check readReply(sess, fd, replyBoundMs) == "{\"ok\":true}"
    writeAll(fd, "{\"cmd\":\"ping\"}\n")
    check readReply(sess, fd, replyBoundMs) == "{\"ok\":true,\"pong\":true}"
    discard posix.close(fd)
    sess.close()

  test "invalid JSON is answered, then ping still works":
    var sess = startIdleSession()
    let fd = attachClient(sess)
    expectErrorThenPing(sess, fd, "not-json", "invalid JSON")
    discard posix.close(fd)
    sess.close()

  test "a JSON value that is not an object is answered, then ping still works":
    var sess = startIdleSession()
    let fd = attachClient(sess)
    expectErrorThenPing(sess, fd, "[1,2]", "not an object")
    expectErrorThenPing(sess, fd, "\"hello\"", "not an object")
    expectErrorThenPing(sess, fd, "42", "not an object")
    discard posix.close(fd)
    sess.close()

  test "an object with no command is answered, then ping still works":
    var sess = startIdleSession()
    let fd = attachClient(sess)
    expectErrorThenPing(sess, fd, "{\"label\":\"x\"}", "no command")
    discard posix.close(fd)
    sess.close()

  test "an unknown command is answered, then ping still works":
    var sess = startIdleSession()
    let fd = attachClient(sess)
    expectErrorThenPing(sess, fd, "{\"cmd\":\"nope\"}", "unknown command")
    discard posix.close(fd)
    sess.close()

  test "a bad line between two good ones in one write keeps reply order":
    var sess = startIdleSession()
    let fd = attachClient(sess)
    writeAll(fd, "{\"cmd\":\"ping\"}\nnot-json\n{\"cmd\":\"ping\"}\n")
    check readReply(sess, fd, replyBoundMs) == "{\"ok\":true,\"pong\":true}"
    let errLine = readReply(sess, fd, replyBoundMs)
    let err = parseJson(errLine)
    check err["ok"].bval == false
    check err["error"].str.contains("invalid JSON")
    check readReply(sess, fd, replyBoundMs) == "{\"ok\":true,\"pong\":true}"
    discard posix.close(fd)
    sess.close()

  test "a request split across writes is answered once it is complete":
    var sess = startIdleSession()
    let fd = attachClient(sess)
    writeAll(fd, "{\"cmd\":\"pi")
    # Incomplete: no reply yet. Pump a few times, then finish the line.
    for _ in 0 ..< 5:
      discard sess.drainOutput(10)
    var ch: char
    let n = posix.read(fd, addr ch, 1)
    check n < 0
    writeAll(fd, "ng\"}\n")
    check readReply(sess, fd, replyBoundMs) == "{\"ok\":true,\"pong\":true}"
    discard posix.close(fd)
    sess.close()

  test "an empty line is ignored and does not produce a reply":
    var sess = startIdleSession()
    let fd = attachClient(sess)
    writeAll(fd, "\n{\"cmd\":\"ping\"}\n")
    check readReply(sess, fd, replyBoundMs) == "{\"ok\":true,\"pong\":true}"
    # A second reply would mean the empty line was answered.
    for _ in 0 ..< 8:
      discard sess.drainOutput(10)
    var ch: char
    let n = posix.read(fd, addr ch, 1)
    check n < 0
    discard posix.close(fd)
    sess.close()

  test "wrong-type fields do not raise out of the pump":
    var sess = startIdleSession()
    let fd = attachClient(sess)
    # Today's parser treats a non-string label as "" and a non-int code as 0.
    writeAll(fd, "{\"cmd\":\"screenshot\",\"label\":1}\n")
    check readReply(sess, fd, replyBoundMs) == "{\"ok\":true}"
    writeAll(fd, "{\"cmd\":\"exit\",\"code\":\"nope\"}\n")
    check readReply(sess, fd, replyBoundMs) == "{\"ok\":true}"
    writeAll(fd, "{\"cmd\":\"ping\"}\n")
    check readReply(sess, fd, replyBoundMs) == "{\"ok\":true,\"pong\":true}"
    discard posix.close(fd)
    sess.close()
