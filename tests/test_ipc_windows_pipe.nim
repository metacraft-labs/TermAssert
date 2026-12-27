## test_ipc_windows_pipe - the Windows named-pipe endpoint of term_assert/ipc.nim.
##
## Runs only on Windows (the body is compiled only there; the Justfile and
## repro.nim list this file for Windows alone). The peer is a real Win32
## client opened with CreateFileW, the same call TermAssertClient's
## `connectHarness` makes. No mock or fake of the server is used: the bytes
## cross a real named pipe.

import std/[unittest, os, strutils, json]

when defined(windows):
  import std/[winlean, widestrs, monotimes, times]
  import term_assert/ipc

  proc clientWriteFile(h: Handle; buf: pointer; n: uint32; got: ptr uint32;
      ov: pointer): int32
    {.stdcall, dynlib: "kernel32", importc: "WriteFile".}
  proc clientReadFile(h: Handle; buf: pointer; n: uint32; got: ptr uint32;
      ov: pointer): int32
    {.stdcall, dynlib: "kernel32", importc: "ReadFile".}
  proc clientPeekNamedPipe(h: Handle; buf: pointer; bufSize: uint32;
      bytesRead: ptr uint32; totalAvail: ptr uint32;
      bytesLeft: ptr uint32): int32
    {.stdcall, dynlib: "kernel32", importc: "PeekNamedPipe".}

  proc connectClient(path: string): Handle =
    ## Opens the endpoint the way TermAssertClient does.
    let h = createFileW(newWideCString(path),
      GENERIC_READ or GENERIC_WRITE, 0, nil, OPEN_EXISTING,
      FILE_ATTRIBUTE_NORMAL, Handle(0))
    doAssert h != INVALID_HANDLE_VALUE, "CreateFileW failed: " & $int(osLastError())
    result = h

  proc sendLine(h: Handle; line: string) =
    var written: uint32 = 0
    let data = line & "\n"
    doAssert clientWriteFile(h, unsafeAddr data[0], uint32(data.len),
      addr written, nil) != 0
    doAssert int(written) == data.len

  proc readLineClient(h: Handle): string =
    ## Reads one newline-terminated line, byte by byte, from the reply stream.
    var one: array[1, byte]
    while true:
      var got: uint32 = 0
      doAssert clientReadFile(h, addr one[0], 1, addr got, nil) != 0
      doAssert got == 1, "reply stream ended before a newline"
      if one[0] == byte('\n'): return
      result.add char(one[0])

  proc readLineClientWithin(h: Handle; ms: int): string =
    ## Same as `readLineClient`, but fails if a complete line does not arrive
    ## within `ms` milliseconds. A missing error reply must not hang the suite.
    let dl = getMonoTime() + initDuration(milliseconds = ms)
    var one: array[1, byte]
    while getMonoTime() < dl:
      var avail: uint32 = 0
      doAssert clientPeekNamedPipe(h, nil, 0, nil, addr avail, nil) != 0,
        "PeekNamedPipe failed: " & $int(osLastError())
      if avail == 0:
        sleep(10)
        continue
      var got: uint32 = 0
      doAssert clientReadFile(h, addr one[0], 1, addr got, nil) != 0
      doAssert got == 1, "reply stream ended before a newline"
      if one[0] == byte('\n'): return
      result.add char(one[0])
    doAssert false, "no IPC reply within " & $ms & " ms (got so far: " &
      result.escape() & ")"

  proc answerLikeHarness(s: var IpcServer; cmds: seq[IpcCmd]) =
    ## The named-pipe test talks to `IpcServer` directly; the harness pump
    ## is what turns drained commands into replies. Mirror that mapping so
    ## a bad line is answered in the same order a session would answer it.
    for cmd in cmds:
      case cmd.kind
      of icPing:
        sendReply(s, true, %*{"pong": true})
      of icScreenshot, icExit:
        sendReply(s, true)
      of icError:
        sendReply(s, false, %*{"error": cmd.error})

  proc acceptWithin(s: var IpcServer; ms: int): bool =
    ## Polls acceptClientNb for up to `ms` milliseconds.
    for _ in 0 ..< ms div 10:
      if acceptClientNb(s): return true
      sleep(10)
    result = acceptClientNb(s)

  proc readUntil(s: var IpcServer; cmds: var seq[IpcCmd]; want: int;
      ms: int): bool =
    ## Reads until `cmds` holds `want` commands or the bound expires.
    for _ in 0 ..< ms div 10:
      discard readPendingNb(s, cmds)
      if cmds.len >= want: return true
      sleep(10)
    result = cmds.len >= want

  suite "Windows named-pipe IPC endpoint":

    test "allocated endpoint names are local pipes, distinct per session":
      let a = allocSocketPath()
      let b = allocSocketPath()
      check a.startsWith(r"\\.\pipe\TermAssert-")
      check a != b

    test "explicit non-pipe paths are refused before any Win32 call":
      expect IpcError:
        discard startIpcServer(r"C:\not\a\pipe.sock")

    test "ping, screenshot, exit then a second client after disconnect":
      var s = startIpcServer()
      defer: closeServer(s)
      let h = connectClient(s.socketPath)
      check acceptWithin(s, 5000)

      sendLine(h, """{"cmd":"ping"}""")
      sendLine(h, """{"cmd":"screenshot","label":"main"}""")
      sendLine(h, """{"cmd":"exit","code":0}""")
      var cmds: seq[IpcCmd]
      check readUntil(s, cmds, 3, 5000)
      check cmds[0].kind == icPing
      check cmds[1].kind == icScreenshot and cmds[1].label == "main"
      check cmds[2].kind == icExit and cmds[2].code == 0

      # Replies travel back on the same pipe in order.
      sendReply(s, true, %*{"pong": true})
      check readLineClient(h) == """{"ok":true,"pong":true}"""

      # The client goes away; the server reports it, and a new client attaches.
      check closeHandle(h) != 0
      var more: seq[IpcCmd]
      var gone = false
      for _ in 0 ..< 500:
        if not readPendingNb(s, more):
          gone = true
          break
        sleep(10)
      check gone

      let h2 = connectClient(s.socketPath)
      check acceptWithin(s, 5000)
      sendLine(h2, """{"cmd":"ping"}""")
      var again: seq[IpcCmd]
      check readUntil(s, again, 1, 5000)
      check again[0].kind == icPing
      check closeHandle(h2) != 0

    test "unreadable lines are drained as errors and answered in order":
      var s = startIpcServer()
      defer: closeServer(s)
      let h = connectClient(s.socketPath)
      check acceptWithin(s, 5000)

      proc roundTrip(line: string): seq[IpcCmd] =
        sendLine(h, line)
        result = @[]
        check readUntil(s, result, 1, 5000)
        answerLikeHarness(s, result)

      let invalid = roundTrip("not-json")
      check invalid[0].kind == icError
      check invalid[0].error == "invalid JSON"
      check readLineClientWithin(h, 2000) == """{"ok":false,"error":"invalid JSON"}"""

      let notObj = roundTrip("[1,2]")
      check notObj[0].kind == icError
      check notObj[0].error == "not an object"
      check readLineClientWithin(h, 2000) == """{"ok":false,"error":"not an object"}"""

      let noCmd = roundTrip("""{"label":"x"}""")
      check noCmd[0].kind == icError
      check noCmd[0].error == "no command"
      check readLineClientWithin(h, 2000) == """{"ok":false,"error":"no command"}"""

      let unknown = roundTrip("""{"cmd":"nope"}""")
      check unknown[0].kind == icError
      check unknown[0].error == "unknown command"
      check readLineClientWithin(h, 2000) == """{"ok":false,"error":"unknown command"}"""

      sendLine(h, """{"cmd":"ping"}""")
      var ping: seq[IpcCmd]
      check readUntil(s, ping, 1, 5000)
      check ping[0].kind == icPing
      answerLikeHarness(s, ping)
      check readLineClientWithin(h, 2000) == """{"ok":true,"pong":true}"""
      check closeHandle(h) != 0

    test "a bad line between two pings in one write keeps reply order":
      var s = startIpcServer()
      defer: closeServer(s)
      let h = connectClient(s.socketPath)
      check acceptWithin(s, 5000)
      var written: uint32 = 0
      let batch = "{\"cmd\":\"ping\"}\nnot-json\n{\"cmd\":\"ping\"}\n"
      doAssert clientWriteFile(h, unsafeAddr batch[0], uint32(batch.len),
        addr written, nil) != 0
      var cmds: seq[IpcCmd]
      check readUntil(s, cmds, 3, 5000)
      check cmds[0].kind == icPing
      check cmds[1].kind == icError and cmds[1].error == "invalid JSON"
      check cmds[2].kind == icPing
      answerLikeHarness(s, cmds)
      check readLineClientWithin(h, 2000) == """{"ok":true,"pong":true}"""
      check readLineClientWithin(h, 2000) == """{"ok":false,"error":"invalid JSON"}"""
      check readLineClientWithin(h, 2000) == """{"ok":true,"pong":true}"""
      check closeHandle(h) != 0

    test "a split line is held until the newline, and an empty line is ignored":
      var s = startIpcServer()
      defer: closeServer(s)
      let h = connectClient(s.socketPath)
      check acceptWithin(s, 5000)
      var written: uint32 = 0
      let partial = "{\"cmd\":\"pi"
      doAssert clientWriteFile(h, unsafeAddr partial[0], uint32(partial.len),
        addr written, nil) != 0
      var early: seq[IpcCmd]
      discard readPendingNb(s, early)
      check early.len == 0
      sendLine(h, "ng\"}")
      var cmds: seq[IpcCmd]
      check readUntil(s, cmds, 1, 5000)
      check cmds[0].kind == icPing
      answerLikeHarness(s, cmds)
      check readLineClientWithin(h, 2000) == """{"ok":true,"pong":true}"""

      sendLine(h, "")
      sendLine(h, """{"cmd":"ping"}""")
      var afterEmpty: seq[IpcCmd]
      check readUntil(s, afterEmpty, 1, 5000)
      check afterEmpty.len == 1
      check afterEmpty[0].kind == icPing
      answerLikeHarness(s, afterEmpty)
      check readLineClientWithin(h, 2000) == """{"ok":true,"pong":true}"""
      check closeHandle(h) != 0

    test "wrong-type optional fields keep the previous defaults":
      var s = startIpcServer()
      defer: closeServer(s)
      let h = connectClient(s.socketPath)
      check acceptWithin(s, 5000)
      sendLine(h, """{"cmd":"screenshot","label":1}""")
      sendLine(h, """{"cmd":"exit","code":"nope"}""")
      var cmds: seq[IpcCmd]
      check readUntil(s, cmds, 2, 5000)
      check cmds[0].kind == icScreenshot and cmds[0].label == ""
      check cmds[1].kind == icExit and cmds[1].code == 0
      check closeHandle(h) != 0
