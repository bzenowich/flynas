-- drive/mime.lua: Content-Type from a file name's extension (docs/drive-api.md
-- §3 "mime"). Pure Lua, no ngx: used in the worker and in thread-pool VMs.
local T = {
    jpg = "image/jpeg", jpeg = "image/jpeg", png = "image/png", gif = "image/gif",
    webp = "image/webp", avif = "image/avif", bmp = "image/bmp", svg = "image/svg+xml",
    ico = "image/x-icon", heic = "image/heic", heif = "image/heif", tif = "image/tiff",
    tiff = "image/tiff",
    mp4 = "video/mp4", m4v = "video/mp4", mov = "video/quicktime", webm = "video/webm",
    mkv = "video/x-matroska", avi = "video/x-msvideo", ogv = "video/ogg",
    mp3 = "audio/mpeg", m4a = "audio/mp4", aac = "audio/aac", ogg = "audio/ogg",
    oga = "audio/ogg", opus = "audio/ogg", wav = "audio/wav", flac = "audio/flac",
    pdf = "application/pdf", zip = "application/zip", gz = "application/gzip",
    tar = "application/x-tar", ["7z"] = "application/x-7z-compressed",
    json = "application/json", xml = "application/xml", wasm = "application/wasm",
    txt = "text/plain", md = "text/markdown", csv = "text/csv", log = "text/plain",
    html = "text/html", htm = "text/html", css = "text/css", js = "text/javascript",
    mjs = "text/javascript", ts = "text/plain", lua = "text/plain", py = "text/plain",
    c = "text/plain", h = "text/plain", cpp = "text/plain", go = "text/plain",
    rs = "text/plain", sh = "text/plain", yaml = "text/plain", yml = "text/plain",
    toml = "text/plain", ini = "text/plain", conf = "text/plain",
    doc = "application/msword", xls = "application/vnd.ms-excel",
    ppt = "application/vnd.ms-powerpoint",
    docx = "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    xlsx = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    pptx = "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    odt = "application/vnd.oasis.opendocument.text",
    ods = "application/vnd.oasis.opendocument.spreadsheet",
    epub = "application/epub+zip",
}

local _M = {}

---@param name string
---@return string
function _M.of(name)
    local ext = name:match("%.([^.]+)$")
    return ext and T[ext:lower()] or "application/octet-stream"
end

return _M
