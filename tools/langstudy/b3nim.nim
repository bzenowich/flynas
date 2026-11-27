## b3nim THREADS SECS: BLAKE3 C+NEON called from Nim, 8 MB and 64 KB updates.
import std/[os, strutils, monotimes, times, locks]
import blake3

var secs: int
var L: Lock
var total: float

proc worker(chunk: int) {.thread.} =
  var b = newSeq[byte](8 shl 20)
  for x in b.mitems: x = 0x5a
  let t0 = getMonoTime()
  var n = 0
  while (getMonoTime() - t0).inMilliseconds < secs * 1000:
    var h: Blake3
    h.init()
    var off = 0
    while off + chunk <= b.len:
      h.update(addr b[off], csize_t chunk)
      off += chunk
    discard h.digest()
    inc n
  let dt = (getMonoTime() - t0).inNanoseconds.float / 1e9
  withLock L: total += n.float * 8 * 1.048576 / dt

when isMainModule:
  let nt = paramStr(1).parseInt
  secs = paramStr(2).parseInt
  initLock L
  var h: Blake3
  h.init(); h.update("abc".toOpenArrayByte(0, 2))
  echo "blake3(abc)=", h.digest.hex[0..7], " (want 6437b3ac)"
  for chunk in [8 shl 20, 65536, 4096]:
    total = 0
    var th = newSeq[Thread[int]](nt)
    for t in th.mitems: createThread(t, worker, chunk)
    joinThreads(th)
    echo "Nim ", align($chunk, 7), "-byte updates, ", nt, " thread(s): ", formatFloat(total, ffDecimal, 1), " MB/s total"
