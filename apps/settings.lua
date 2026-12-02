--[[
    Drunken OS - Settings Compatibility Wrapper (v2.0)
    Settings have been merged into System -> Themes.
]]

local settings_app = {}

function settings_app.run(context)
    local ok, sys = pcall(require, "apps.system")
    if ok and sys and sys.selectTheme then
        return sys.selectTheme(context)
    end
    if context and context.showMessage then
        context.showMessage("Settings", "Themes moved to System -> Themes.")
    end
end

return settings_app
