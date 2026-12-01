# types/

LuaCATS (`---@meta`) definitions for lua-language-server only: never on
`lua_package_path`, never deployed (docs/drive.md §7). The OpenResty /
ngx_lua / cjson / resty.* definitions are not here: `tools/luals/install.sh`
fetches a pinned copy of github.com/LuaCATS/openresty into
`tools/luals/defs/`, and `.luarc.json` adds both to `workspace.library`.
