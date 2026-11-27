# A function the Clay UI could call: format a file size label.
proc human(n: int): string =
  if n < 1024: $n & " B" elif n < 1 shl 20: $(n div 1024) & " KB" else: $(n shr 20) & " MB"
var outbuf: array[64, char]
proc fmtSize(n: int32): ptr char {.exportc, codegenDecl: "__attribute__((export_name(\"fmtSize\"))) $# $#$#".} =
  let s = human(n.int)
  for i, c in s: outbuf[i] = c
  outbuf[s.len] = '\0'
  addr outbuf[0]
