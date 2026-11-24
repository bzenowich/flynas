-- What this host can do with VMs. FlyNAS runs app VMs wherever QEMU is
-- installed: x86_64 under NVMM (hardware virtualisation), aarch64 (the
-- Raspberry Pi) under TCG, which is pure emulation and much slower. The
-- helper is compiled per architecture and picks the matching QEMU itself;
-- this module only answers "can we, and how fast" for the API and the UI.

local _M = {}

local ARCHES = {
    x64   = { arch = "x86_64",  qemu = "/usr/local/bin/qemu-system-x86_64",
              accel = "nvmm", emulated = false },
    arm64 = { arch = "aarch64", qemu = "/usr/local/bin/qemu-system-aarch64",
              accel = "tcg",  emulated = true },
}

local function exists(path)
    local f = io.open(path, "rb")
    if f then f:close() return true end
    return false
end

-- { available, arch, accel, emulated }. `available` is re-checked on every
-- call (a cheap open), so installing QEMU needs no service restart.
function _M.info()
    local a = ARCHES[jit and jit.arch] or {}
    return {
        available = a.qemu ~= nil and exists(a.qemu),
        arch = a.arch or (jit and jit.arch) or "unknown",
        accel = a.accel,
        emulated = a.emulated or false,
    }
end

-- Reply 503 and return false when VMs cannot run here (no QEMU), so the
-- endpoints that would create or start a guest fail with a clear reason.
function _M.require_qemu()
    local i = _M.info()
    if i.available then return true end
    require("util.json").response({
        error = "virtual machines are unavailable: QEMU is not installed (" ..
            i.arch .. ")" }, 503)
    return false
end

return _M
