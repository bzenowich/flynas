## nimsrv: language-study file server in Nim (ORC, OS threads, std/posix).
## A pool of threads blocks in accept() on one listening socket, like a
## pre-forked server; each serves one keep-alive connection at a time.
## PUT /f/NAME streams the body to DIR/NAME while hashing it with BLAKE3
## (the official C+NEON code compiled in, see blake3.nim). GET /f/NAME
## answers with sendfile(2), single "Range: bytes=a-b" supported.
import std/[posix, os, strutils, parseutils]
import blake3

const BufSize = 256 * 1024
var dir = "/data/r6pi/langtest"
var lfd: SocketHandle

proc c_sendfile(fd, s: cint, offset: Off, nbytes: csize_t, hdtr: pointer,
                sbytes: ptr Off, flags: cint): cint {.importc: "sendfile", header: "<sys/uio.h>".}

proc sendAll(s: SocketHandle, p: pointer, n: int): bool =
  var off = 0
  while off < n:
    let w = send(s, cast[pointer](cast[int](p) + off), n - off, 0)
    if w <= 0: return false
    off += w
  true
proc sendStr(s: SocketHandle, x: string): bool = sendAll(s, unsafeAddr x[0], x.len)

proc reply(s: SocketHandle, code: int, msg: string, body = ""): bool =
  sendStr(s, "HTTP/1.1 " & $code & " " & msg & "\r\nContent-Length: " & $body.len &
          "\r\nContent-Type: application/json\r\n\r\n" & body)

proc serve(s: SocketHandle, buf: ptr UncheckedArray[byte]) =
  var have = 0
  while true:
    # read the request head
    var hend = -1
    while hend < 0:
      if have > 0:
        for i in 0 .. have - 4:
          if buf[i] == 13 and buf[i+1] == 10 and buf[i+2] == 13 and buf[i+3] == 10: hend = i; break
        if hend >= 0: break
      if have >= 16384: return
      let r = recv(s, addr buf[have], BufSize - have, 0)
      if r <= 0: return
      have += r
    var head = newString(hend)
    copyMem(addr head[0], buf, hend)
    let rest = have - (hend + 4)            # body bytes already in buf
    moveMem(buf, addr buf[hend + 4], rest)
    have = rest
    let lines = head.split("\r\n")
    let req = lines[0].split(' ')
    if req.len < 2: return
    var clen = 0
    var rangeA, rangeB = -1
    for l in lines[1 .. ^1]:
      let c = l.find(':')
      if c < 0: continue
      let k = l[0 ..< c].toLowerAscii
      let v = l[c+1 .. ^1].strip
      if k == "content-length": clen = parseInt(v)
      elif k == "range" and v.startsWith("bytes="):
        let i = parseInt(v, rangeA, 6)
        if i > 0 and v.len > 6 + i + 1: discard parseInt(v, rangeB, 7 + i)
    let name = if req[1].startsWith("/f/"): req[1][3 .. ^1] else: ""
    if name.len == 0 or '/' in name or name[0] == '.':
      discard reply(s, 400, "Bad Request"); return
    let path = dir / name
    case req[0]
    of "PUT":
      let tmp = path & ".part"
      let fd = posix.open(cstring tmp, O_WRONLY or O_CREAT or O_TRUNC, 0o644)
      if fd < 0: discard reply(s, 500, "Error"); return
      var h: Blake3
      h.init()
      var left = clen
      var ok = true
      while left > 0:
        if have == 0:
          let r = recv(s, buf, min(BufSize, left), 0)
          if r <= 0: ok = false; break
          have = r
        let n = min(have, left)
        h.update(buf, csize_t n)
        if posix.write(fd, buf, n) != n: ok = false; break
        left -= n
        moveMem(buf, addr buf[n], have - n)   # only non-zero if pipelined
        have -= n
      discard posix.close(fd)
      if not ok: discard posix.unlink(cstring tmp); return
      moveFile(tmp, path)
      if not reply(s, 201, "Created", "{\"size\":" & $clen & ",\"blake3\":\"" & h.digest.hex & "\"}"): return
    of "GET", "HEAD":
      let fd = posix.open(cstring path, O_RDONLY)
      if fd < 0:
        if not reply(s, 404, "Not Found"): return
        continue
      var st: Stat
      discard fstat(fd, st)
      let size = st.st_size.int
      var a = 0
      var b = size - 1
      var hdr = "HTTP/1.1 200 OK\r\n"
      if rangeA >= 0 and rangeA < size:
        a = rangeA
        if rangeB >= a and rangeB < size: b = rangeB
        hdr = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes " & $a & "-" & $b & "/" & $size & "\r\n"
      hdr.add "Content-Type: application/octet-stream\r\nContent-Length: " & $(b - a + 1) & "\r\n\r\n"
      var ok = sendStr(s, hdr)
      if ok and req[0] == "GET":
        var off = a
        while off <= b:
          var sent: Off = 0
          let r = c_sendfile(fd, cint s, Off off, csize_t(b + 1 - off), nil, addr sent, 0)
          off += sent.int
          if r < 0 and errno != EINTR and errno != EAGAIN: ok = false; break
      discard posix.close(fd)
      if not ok: return
    else:
      discard reply(s, 405, "Method Not Allowed"); return

proc worker(id: int) {.thread.} =
  let buf = cast[ptr UncheckedArray[byte]](allocShared(BufSize))
  while true:
    let s = accept(lfd, nil, nil)
    if s.int < 0: continue
    var one: cint = 1
    discard setsockopt(s, IPPROTO_TCP, TCP_NODELAY, addr one, sizeof(one).SockLen)
    {.cast(gcsafe).}: serve(s, buf)   # reads the global dir string (set before threads start)
    discard posix.close(s)

when isMainModule:
  let port = if paramCount() >= 1: paramStr(1).parseInt else: 18092
  let nthreads = if paramCount() >= 2: paramStr(2).parseInt else: 32
  if paramCount() >= 3: dir = paramStr(3)
  createDir(dir)
  lfd = socket(AF_INET, SOCK_STREAM, 0)
  var one: cint = 1
  discard setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, addr one, sizeof(one).SockLen)
  var sa: Sockaddr_in
  sa.sin_family = TSa_Family(AF_INET)
  sa.sin_port = htons(uint16 port)
  if bindSocket(lfd, cast[ptr SockAddr](addr sa), sizeof(sa).SockLen) != 0: quit "bind: " & $strerror(errno)
  discard listen(lfd, 128)
  echo "nimsrv on :", port, ", ", nthreads, " threads, dir ", dir
  var th = newSeq[Thread[int]](nthreads)
  for i in 0 ..< nthreads: createThread(th[i], worker, i)
  joinThreads(th)
