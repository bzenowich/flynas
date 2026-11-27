# Plain std/dom file list: fetch JSON, render rows, click to download.
import std/[dom, jsffi, jsfetch, asyncjs, json, strutils]
type Entry = object
  name: string
  size: int
proc human(n: int): string =
  if n < 1024: $n & " B" elif n < 1 shl 20: $(n div 1024) & " KB" else: formatFloat(n / (1 shl 20), ffDecimal, 1) & " MB"
proc render(items: seq[Entry]) =
  let ul = document.getElementById("files")
  ul.innerHTML = ""
  for it in items:
    let li = document.createElement("li")
    let a = document.createElement("a")
    a.setAttribute("href", cstring("/f/" & it.name))
    a.textContent = cstring(it.name & "  (" & human(it.size) & ")")
    li.appendChild(a)
    ul.appendChild(li)
proc load() {.async.} =
  let r = await fetch(cstring"/api/list")
  let txt = await r.text()
  render(parseJson($txt).to(seq[Entry]))
discard load()
