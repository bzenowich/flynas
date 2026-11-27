import chronos, chronos/apps/http/httpserver
proc process(r: RequestFence): Future[HttpResponseRef] {.async: (raises: [CancelledError]).} =
  if r.isOk:
    let req = r.get()
    try:
      if req.meth == MethodPut:
        let reader = req.getBodyReader().get()
        var buf: array[65536, byte]
        var n = 0
        while not reader.atEof():
          let k = await reader.readOnce(addr buf[0], buf.len)
          n += k
        await reader.closeWait()
        return await req.respond(Http201, $n)
      return await req.respond(Http200, "hi")
    except CatchableError: return defaultResponse()
  defaultResponse()
let srv = HttpServerRef.new(initTAddress("0.0.0.0:18094"), process, maxRequestBodySize = 1 shl 30).get()
srv.start()
waitFor srv.join()
