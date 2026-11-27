include karax/prelude
type Entry = object
  name: cstring
  size: int
var files: seq[Entry] = @[Entry(name: "a.jpg", size: 1200), Entry(name: "b.mp4", size: 99000000)]
var sel = -1
proc createDom(): VNode =
  buildHtml(tdiv):
    h1: text "Files"
    ul:
      for i, f in files:
        li(class = (if i == sel: "sel" else: "")):
          a(href = "/f/" & f.name): text f.name
          button:
            text "select"
            proc onclick(ev: Event; n: VNode) = sel = i
setRenderer createDom
