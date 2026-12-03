-- Mods that take over combat the same way Brawl does. They don't crash anything, both just keep
-- overriding each other, so tell the player once instead of letting it look like a Brawl bug.
local Conflicts = {
    {match = "real time combat", why = "runs its own real-time combat"},
    {match = "total ai control", why = "hands your companions to the game's AI, Brawl's companion AI fights it"},
}

local warned = false

local function check()
    if warned then
        return
    end
    local found = {}
    for _, uuid in ipairs(Ext.Mod.GetLoadOrder()) do
        local mod = Ext.Mod.GetMod(uuid)
        local name = mod and mod.Info and mod.Info.Name
        if name and uuid ~= ModuleUUID then
            for _, c in ipairs(Conflicts) do
                if name:lower():find(c.match, 1, true) then
                    found[#found + 1] = string.format("%s (%s)", name, c.why)
                end
            end
        end
    end
    if not found[1] then
        return
    end
    warned = true
    local text = "Brawl doesn't work together with: " .. table.concat(found, ", ") .. ". Turn one of them off."
    print("[Brawl] " .. text)
    local host = Osi.GetHostCharacter()
    if host then
        Utils.showNotification(host, text, 10)
    end
end

return {
    check = check,
}
