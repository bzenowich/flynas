-- What this host can do with VMs. FlyNAS runs app VMs wherever QEMU is
-- installed: x86_64 under NVMM (hardware virtualisation), aarch64 (the
-- Raspberry Pi) under NVMM when its arm64 backend is loaded (/dev/nvmm
-- exists) and under TCG otherwise, which is pure emulation and much
-- slower. The helper is compiled per architecture and picks the matching
-- QEMU and accelerator itself, by the same /dev/nvmm test; this module only
-- answers "can we, and how fast" for the API and the UI.

local _M = {}

local ARCHES = {
    x64   = { arch = "x86_64",  qemu = "/usr/local/bin/qemu-system-x86_64",
              accel = "nvmm", emulated = false },
    -- app_cpus: under TCG each vCPU is one host thread doing the emulation,
    -- so a 1-vCPU guest gets one Pi core at best and Docker-based apps crawl
    -- (Vaultwarden at 1 vCPU had no dockerd after 20 min). App VMs therefore
    -- get all 4 cores; overcommitting several VMs is fine, since idle vCPUs
    -- sleep in WFI. Hosts without app_cpus use the template's default.
    arm64 = { arch = "aarch64", qemu = "/usr/local/bin/qemu-system-aarch64",
              accel = "tcg",  emulated = true, app_cpus = 4,
              nvmm = { accel = "nvmm", emulated = false } },
}

local function exists(path)
    local f = io.open(path, "rb")
    if f then f:close() return true end
    return false
end

-- /dev/nvmm is root's (0600): www cannot open it, but the error still
-- tells a present device ("Permission denied") from an absent one.
local function have_nvmm()
    local f, err = io.open("/dev/nvmm", "rb")
    if f then f:close() return true end
    return err ~= nil and err:find("Permission denied", 1, true) ~= nil
end

-- The host's entry, with the hardware-accelerated variant swapped in when
-- the arch has one and NVMM is loaded.
local function host()
    local a = ARCHES[jit and jit.arch] or {}
    if a.nvmm and have_nvmm() then
        return { arch = a.arch, qemu = a.qemu, accel = a.nvmm.accel,
                 emulated = a.nvmm.emulated, app_cpus = a.app_cpus }
    end
    return a
end

-- { available, arch, accel, emulated }. `available` is re-checked on every
-- call (a cheap open), so installing QEMU or loading nvmm needs no restart.
function _M.info()
    local a = host()
    return {
        available = a.qemu ~= nil and exists(a.qemu),
        arch = a.arch or (jit and jit.arch) or "unknown",
        accel = a.accel,
        emulated = a.emulated or false,
    }
end

-- Default vCPU count for an app VM on this host: the host's app_cpus when
-- set (arm64, TCG or NVMM), else the template's own default.
function _M.app_cpus(template_default)
    local a = host()
    return a.app_cpus or template_default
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
