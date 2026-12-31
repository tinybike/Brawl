-- One entry per hotkey. Keyboard binding is MCM "<id>_hotkey", controller is "controller_<id>_hotkey",
-- "..._hotkey_2" for the second button and "..._hotkey_override" to swallow the game's own action.
local Hotkeys = {
    {id = "mod_toggle", channel = "ModToggle", key = {ScanCode = "F11", Modifier = "NONE"}},
    {id = "mode_toggle", channel = "ModeToggle", key = {ScanCode = "F11", Modifier = "LCtrl"}},
    {id = "companion_ai_toggle", channel = "CompanionAIToggle", key = {ScanCode = "F11", Modifier = "LShift"}},
    {id = "queue_companion_ai_actions", channel = "QueueCompanionAIActions", key = {ScanCode = "C", Modifier = "LCtrl"}},
    {id = "full_auto_toggle", channel = "FullAutoToggle", key = {ScanCode = "F6", Modifier = "NONE"}},
    {id = "pause_toggle", key = {ScanCode = "SPACE", Modifier = "LShift"}, pad = {"RightStick", ""}},
    {id = "target_closer_enemy", channel = "TargetCloserEnemy", key = {ScanCode = "COMMA", Modifier = "NONE"}, pad = {"DPadLeft", ""}},
    {id = "target_farther_enemy", channel = "TargetFartherEnemy", key = {ScanCode = "PERIOD", Modifier = "NONE"}, pad = {"DPadRight", ""}},
    {id = "on_me", channel = "OnMe", key = {ScanCode = "NUM_1", Modifier = "LAlt"}},
    {id = "attack_my_target", channel = "AttackMyTarget", key = {ScanCode = "NUM_2", Modifier = "LAlt"}},
    {id = "attack_move", channel = "AttackMove", key = {ScanCode = "A", Modifier = "LAlt"}},
    {id = "move_party", channel = "MoveParty", key = {ScanCode = "NONE", Modifier = "NONE"}},
    {id = "request_heal", channel = "RequestHeal", key = {ScanCode = "E", Modifier = "LAlt"}},
    {id = "change_tactics", channel = "ChangeTactics", key = {ScanCode = "C", Modifier = "LAlt"}},
    {id = "leaderboard_toggle", channel = "LeaderboardToggle", key = {ScanCode = "V", Modifier = "LCtrl"}},
}
local defaultActionPadButtons = {"A", "B", "X", "Y"}
for i = 1, 9 do
    table.insert(Hotkeys, {
        id = "action_" .. i,
        channel = "ActionButton",
        padChannel = "ControllerActionButton",
        payload = tostring(i),
        key = {ScanCode = "NUM_" .. i, Modifier = "LShift"},
        pad = {defaultActionPadButtons[i] or "", ""},
    })
end
for _, hotkey in ipairs(Hotkeys) do
    hotkey.pad = hotkey.pad or {"", ""}
    hotkey.padOverride = false
end
local MovePartyChordEnabled = true
-- the server says when this changes, the hotkey toggle isn't saved to MCM
local ModEnabled = true
-- the only hotkeys that still do something while Brawl is off
local allowedWhileOff = {mod_toggle = true, mode_toggle = true, leaderboard_toggle = true}
if MCM then
    ModEnabled = MCM.Get("mod_enabled") ~= false
    for _, hotkey in ipairs(Hotkeys) do
        local padId = "controller_" .. hotkey.id .. "_hotkey"
        hotkey.key = MCM.Get(hotkey.id .. "_hotkey")
        hotkey.pad = {MCM.Get(padId), MCM.Get(padId .. "_2")}
        hotkey.padOverride = MCM.Get(padId .. "_override")
    end
    MovePartyChordEnabled = MCM.Get("move_party_chord_enabled")
end

-- MCM setting id -> setter, for when a binding changes in game
local HotkeySettings = {
    move_party_chord_enabled = function (value) MovePartyChordEnabled = value end,
}
for _, hotkey in ipairs(Hotkeys) do
    local padId = "controller_" .. hotkey.id .. "_hotkey"
    HotkeySettings[hotkey.id .. "_hotkey"] = function (value) hotkey.key = {ScanCode = value.ScanCode, Modifier = value.Modifier} end
    HotkeySettings[padId] = function (value) hotkey.pad[1] = value end
    HotkeySettings[padId .. "_2"] = function (value) hotkey.pad[2] = value end
    HotkeySettings[padId .. "_override"] = function (value) hotkey.padOverride = value end
end
local DirectlyControlledCharacter = nil
local DirectlyControlledCharacterIndex = 1
local AwaitingTarget = false
local IsControllerButtonPressed = {
    A = false,
    B = false,
    X = false,
    Y = false,
    DPadLeft = false,
    DPadRight = false,
    DPadUp = false,
    DPadDown = false,
    Back = false,
    Start = false,
    Touchpad = false,
    LeftStick = false,
    RightStick = false,
    TriggerLeft = false,
    TriggerRight = false,
}
local ModifiersHeld = {}  -- Modifier-key state tracking for mouse-chord bindings
local LeaderboardWindow = nil
local LoadoutsTabHandle = nil  -- IMGUI handle for the Loadouts TabItem (created once with the window)
local LoadoutsContentHandle = nil  -- Child container inside the tab; destroyed + recreated each time data refreshes
local LatestLoadoutsData = nil  -- Cached server payload for the Loadouts tab; rendered when tab/window opens or refreshed
local LoadoutsExpandedByUuid = {}  -- Persisted expanded/collapsed state of each character's section, survives destroy/rebuild
local LoadoutsLastActiveUuid = nil  -- Tracks active char so we can force-open the section on a switch
local AutoSpawnEncounterCheckbox = nil  -- handle, refreshed when server replies
local AutoSpawnEncounterState = false  -- cache, primes checkbox before server reply
local HostileToAllEncounterCheckbox = nil
local HostileToAllEncounterState = false
local AutoSpawnPerRoundCheckbox = nil
local AutoSpawnPerRoundState = false
local AutoSpawnPerRoundChanceInput = nil
local AutoSpawnPerRoundChance = 5
local WildEncountersCheckbox = nil
local WildEncountersState = false
local WildEncountersChanceInput = nil
local WildEncountersChance = 5
local cellRefs = {party = {}, enemy = {}}
local lightYellow = {1, 1, 0.8, 1}
local mediumYellow = {0.9, 0.9, 0.6, 0.9}
local lightBlue = {0.6, 0.8, 1, 1}
local lightRed = {1, 0.8, 0.8, 1}
local mediumGrey = {0.5, 0.5, 0.5, 0.7}

-- Keybinding stuff from https://github.com/AtilioA/BG3-MCM & modified/re-used with permission

--- Utility function to check if a table contains a value
---@param tbl table The table to search
---@param element any The element to find
---@return boolean - Whether the table contains the element
function table.contains(tbl, element)
    if type(tbl) ~= "table" then
        return false
    end
    if tbl == nil or element == nil then
        return false
    end
    for _, value in pairs(tbl) do
        if value == element then
            return true
        end
    end
    return false
end

local KeybindingManager = {}

function KeybindingManager:IsActiveModifier(modifier)
    return table.contains({"LShift", "RShift", "LCtrl", "RCtrl", "LAlt", "RAlt"}, modifier)
end

function KeybindingManager:ExtractActiveModifiers(modifiers)
    local activeModifiers = {}
    for _, mod in ipairs(modifiers) do
        if self:IsActiveModifier(mod) then
            activeModifiers[mod] = true
        end
    end
    return activeModifiers
end

function KeybindingManager:AreAllModifiersPresent(eModifiers, activeModifiers)
    for _, mod in ipairs(eModifiers) do
        if self:IsActiveModifier(mod) and not activeModifiers[mod] then
            return false
        end
    end
    return true
end

function KeybindingManager:AreAllActiveModifiersPressed(eActiveModifiers, activeModifiers)
    for mod, _ in pairs(activeModifiers) do
        if not eActiveModifiers[mod] then
            return false
        end
    end
    return true
end

function KeybindingManager:IsModifierPressed(e, modifiers)
    local modifiersTable = type(modifiers) == "table" and modifiers or {modifiers}
    -- Necessary to ignore modifiers such as scroll lock, num lock, etc.
    local activeModifiers = self:ExtractActiveModifiers(modifiersTable)
    local eActiveModifiers = self:ExtractActiveModifiers(e.Modifiers)
    return self:AreAllModifiersPresent(e.Modifiers, activeModifiers) and self:AreAllActiveModifiersPressed(eActiveModifiers, activeModifiers)
end

-- SE 33 hands e.Key over as an enum, tostring gives the plain label on every version
local function isKeybindingPressed(e, keybinding)
    if not keybinding or tostring(e.Key) ~= keybinding.ScanCode then
        return false
    end
    return KeybindingManager:IsModifierPressed(e, keybinding.Modifier)
end

local function isControllerKeybindingPressed(keybinding)
    if keybinding[2] == "" then
        return IsControllerButtonPressed[keybinding[1]]
    end
    return IsControllerButtonPressed[keybinding[1]] and IsControllerButtonPressed[keybinding[2]]
end

-- thank u aahz
local function getDirectlyControlledCharacter()
    if DirectlyControlledCharacter ~= nil then
        return DirectlyControlledCharacter
    end
    -- nb: this is NOT reliably updated when changing control, just use for initial setup
    for _, entity in pairs(Ext.Entity.GetAllEntitiesWithComponent("ClientControl")) do
        if entity.UserReservedFor.UserID == 1 then
            DirectlyControlledCharacter = entity.Uuid.EntityUuid
            return DirectlyControlledCharacter
        end
    end
end

local function isInFTB(uuid)
    local entity = Ext.Entity.Get(uuid)
    return entity.FTBParticipant and entity.FTBParticipant.field_18 ~= nil
end

local function setDirectlyControlledCharacterIndex()
    local directlyControlledCharacterUuid = getDirectlyControlledCharacter()
    for _, child in ipairs(Ext.UI:GetRoot():Find("ContentRoot").Children) do
        if child.Name == "PlayerPortraits" then
            local assignedCharacters = child.DataContext.CurrentPlayer.AssignedCharacters
            for characterIndex, assignedCharacter in ipairs(assignedCharacters) do
                if assignedCharacter.EntityUUID == directlyControlledCharacterUuid then
                    DirectlyControlledCharacterIndex = characterIndex
                end
            end
            break
        end
    end
end

local function getPositionInfo()
    local pickingHelper = Ext.UI.GetPickingHelper(1)
    if pickingHelper and pickingHelper.Inner and pickingHelper.Inner.Position then
        local clickedOn = {}
        if pickingHelper.Inner.Inner and pickingHelper.Inner.Inner[1] and pickingHelper.Inner.Inner[1].GameObject then
            local clickedOnEntity = pickingHelper.Inner.Inner[1].GameObject
            if clickedOnEntity and clickedOnEntity.Uuid and clickedOnEntity.Uuid.EntityUuid then
                clickedOn.uuid = clickedOnEntity.Uuid.EntityUuid
            end
        end
        clickedOn.position = pickingHelper.Inner.Position
        -- _D(clickedOn)
        return clickedOn
    end
    return nil
end

local function postPauseToggle()
    local ctrl = getDirectlyControlledCharacter()
    if not ctrl then
        return
    end
    if isInFTB(ctrl) then
        Ext.ClientNet.PostMessageToServer("Brawl_ExitFTB", "")
    else
        Ext.ClientNet.PostMessageToServer("Brawl_EnterFTB", "")
    end
end

local function postRequestLoadouts()
    Ext.ClientNet.PostMessageToServer("Brawl_RequestLoadouts", "")
end

local function postSaveLoadout(characterUuid)
    Ext.ClientNet.PostMessageToServer("Brawl_SaveLoadout", Ext.Json.Stringify({characterUuid = characterUuid}))
end

local function postLoadLoadout(characterUuid, index)
    Ext.ClientNet.PostMessageToServer("Brawl_LoadLoadout", Ext.Json.Stringify({characterUuid = characterUuid, index = index}))
end

local function postOverwriteLoadout(characterUuid, index)
    Ext.ClientNet.PostMessageToServer("Brawl_OverwriteLoadout", Ext.Json.Stringify({characterUuid = characterUuid, index = index}))
end

local function postDeleteLoadout(characterUuid, index)
    Ext.ClientNet.PostMessageToServer("Brawl_DeleteLoadout", Ext.Json.Stringify({characterUuid = characterUuid, index = index}))
end

local function postRenameLoadout(characterUuid, index, name)
    Ext.ClientNet.PostMessageToServer("Brawl_RenameLoadout", Ext.Json.Stringify({characterUuid = characterUuid, index = index, name = name}))
end

local function postSetSummonReactionMode(mode)
    Ext.ClientNet.PostMessageToServer("Brawl_SetSummonReactionMode", mode)
end

local function postSetSharedCampChestAccess(value)
    Ext.ClientNet.PostMessageToServer("Brawl_SetSharedCampChestAccess", value and "1" or "0")
end

local function postSetCharacterArchetype(characterUuid, archetype)
    Ext.ClientNet.PostMessageToServer("Brawl_SetCharacterArchetype", Ext.Json.Stringify({characterUuid = characterUuid, archetype = archetype}))
end

-- Mirrors the Choices list in MCM_blueprint.json's "active_character_archetype" entry.  Empty string = no override (auto-detect).
local ARCHETYPE_CHOICES = {"", "melee", "mage", "ranged", "healer", "healer_melee", "melee_magic", "monk", "barbarian"}

local function postClickPosition()
    Ext.ClientNet.PostMessageToServer("Brawl_ClickPosition", Ext.Json.Stringify(getPositionInfo()))
end

local function postCancelQueuedMovement()
    Ext.ClientNet.PostMessageToServer("Brawl_CancelQueuedMovement", "")
end

-- Empty payload = hotkey press (server sets AwaitingTarget)
-- Position payload = chord/follow-up click (server executes immediately)
local function postMoveParty(positionInfo)
    Ext.ClientNet.PostMessageToServer("Brawl_MoveParty", positionInfo and Ext.Json.Stringify(positionInfo) or "")
end

local function fireHotkey(hotkey, fromPad)
    if hotkey.id == "pause_toggle" then
        postPauseToggle()
    elseif hotkey.id == "leaderboard_toggle" and not fromPad and LeaderboardWindow then
        LeaderboardWindow:Destroy()
        LeaderboardWindow = nil
        cellRefs.party = {}
        cellRefs.enemy = {}
        LoadoutsTabHandle = nil
        LoadoutsContentHandle = nil
    else
        Ext.ClientNet.PostMessageToServer("Brawl_" .. (fromPad and hotkey.padChannel or hotkey.channel), hotkey.payload or "")
    end
end

local function onKeyInput(e)
    local key = tostring(e.Key)
    -- Mouse events don't carry modifiers, so keep track of them here for the move-party chord
    if e.Event == "KeyDown" or e.Event == "KeyUp" then
        ModifiersHeld[key] = (e.Event == "KeyDown")
    end
    if e.Repeat == false and e.Event == "KeyDown" then
        local keybindingPressed = false
        for _, hotkey in ipairs(Hotkeys) do
            if (ModEnabled or allowedWhileOff[hotkey.id]) and isKeybindingPressed(e, hotkey.key) then
                fireHotkey(hotkey, false)
                keybindingPressed = true
            end
        end
        if keybindingPressed then
            e:PreventAction()
        end
    end
end

local function onControllerButtonPressed(button)
    local override = false
    if ModEnabled then
        Ext.ClientNet.PostMessageToServer("Brawl_ControllerButtonPressed", button)
        if button == "A" then
            postClickPosition()
        end
    end
    for _, hotkey in ipairs(Hotkeys) do
        if (ModEnabled or allowedWhileOff[hotkey.id]) and isControllerKeybindingPressed(hotkey.pad) then
            fireHotkey(hotkey, true)
            if hotkey.padOverride then
                override = true
            end
        end
    end
    return override
end

local function onControllerAxisInput(e)
    local axis = tostring(e.Axis)
    local override = false
    if axis == "TriggerLeft" or axis == "TriggerRight" then
        if IsControllerButtonPressed[axis] then
            if e.Value == 0.0 then
                IsControllerButtonPressed[axis] = false
            end
        else
            IsControllerButtonPressed[axis] = true
            override = onControllerButtonPressed(axis)
            if override then
                e:PreventAction()
            end
        end
    end
end

local function onControllerButtonInput(e)
    local button = tostring(e.Button)
    local override = false
    IsControllerButtonPressed[button] = e.Pressed
    if e.Pressed then
        override = onControllerButtonPressed(button)
        if override then
            e:PreventAction()
        end
    end
end

local function onMouseButtonInput(e)
    if e.Pressed and ModEnabled then
        -- "Move Party" is hardcoded to LShift+Right Mouse Button click when MovePartyChordEnabled is set to true.
        -- (Mouse events don't carry modifier info so use ModifiersHeld, tracked via the keyboard listener.)
        if MovePartyChordEnabled and e.Button == 3 and (ModifiersHeld["LSHIFT"] or ModifiersHeld["RSHIFT"]) then
            local positionInfo = getPositionInfo()
            if positionInfo and positionInfo.position then
                postMoveParty(positionInfo)
            end
            -- Override the default (cancel) right click behavior
            e:PreventAction()
        elseif e.Button == 1 then
            postClickPosition()
            if AwaitingTarget then
                e:PreventAction()
            end
        elseif e.Button == 3 then
            postCancelQueuedMovement()
        end
    end
end

---@param struct userdata|table|any
---@param property string
---@param default any|nil
---@return any
-- thank u hippo
function getProperty(struct, property, default)
    local ok, value = pcall(function ()
        return struct[property]
    end)
    if ok then
        return value
    end
    return default
end

-- SE 33 wants Noesis touched from Ext.UI.Defer, older SE doesn't have it
local function withUI(fn)
    if Ext.UI.Defer then
        Ext.UI.Defer(fn)
    else
        fn()
    end
end

-- thank u hippo
local function getSubtitleWidgetIndex()
    for subtitleWidgetIndex = 1, 12 do
        if getProperty(Ext.UI.GetRoot():Child(1):Child(1):Child(subtitleWidgetIndex), "XAMLPath", ""):match("OverheadInfo") then
            return subtitleWidgetIndex
        end
    end
end

-- thank u hippo
local function showNotification(notification)
    withUI(function ()
        local subtitleWidgetIndex = getSubtitleWidgetIndex()
        if subtitleWidgetIndex then
            local dataContext = Ext.UI.GetRoot():Child(1):Child(1):Child(subtitleWidgetIndex).DataContext
            dataContext.CurrentSubtitleDuration = (notification.duration ~= "") and tonumber(notification.duration) or 2
            dataContext.CurrentSubtitle = notification.text
        end
    end)
end

local function getDisplayName(uuid)
    local entity = Ext.Entity.Get(uuid)
    if not entity then
        return ""
    end
    if entity.CustomName and entity.CustomName.Name then
        return entity.CustomName.Name
    end
    if not entity.DisplayName or not entity.DisplayName.NameKey or not entity.DisplayName.NameKey.Handle or not entity.DisplayName.NameKey.Handle.Handle then
        return ""
    end
    return Ext.Loca.GetTranslatedString(entity.DisplayName.NameKey.Handle.Handle)
end

local function isPartyMember(uuid)
    if uuid then
        local entity = Ext.Entity.Get(uuid)
        if entity and entity.PartyMember then
            return true
        end
    end
    return false
end

local function renderCharacterSection(parent, char)
    local headerLabel = char.name or "(unknown)"
    if char.isActive then headerLabel = headerLabel .. "  (Active)" end
    if char.isSummon then headerLabel = headerLabel .. "  [Summon]" end
    local header = parent:AddTree(headerLabel .. "##" .. char.uuid)
    header.CollapsingHeader = true
    local capturedUuid = char.uuid
    header.OnExpand = function() LoadoutsExpandedByUuid[capturedUuid] = true end
    header.OnCollapse = function() LoadoutsExpandedByUuid[capturedUuid] = false end
    header:SetOpen(LoadoutsExpandedByUuid[char.uuid] == true, "Always")
    -- Archetype dropdown (auto-detect when blank).  Label rendered as a separate Text + SameLine so it sits to the left of the combo.
    header:AddText("Archetype")
    local archetypeCombo = header:AddCombo("##archetype_" .. char.uuid)
    archetypeCombo.SameLine = true
    archetypeCombo.Options = ARCHETYPE_CHOICES
    local currentIdx = -1
    for i, v in ipairs(ARCHETYPE_CHOICES) do
        if v == (char.archetype or "") then currentIdx = i - 1; break end
    end
    archetypeCombo.SelectedIndex = currentIdx
    archetypeCombo.OnChange = function()
        local newArchetype = ARCHETYPE_CHOICES[archetypeCombo.SelectedIndex + 1] or ""
        postSetCharacterArchetype(char.uuid, newArchetype)
    end
    if char.loadouts and #char.loadouts > 0 then
        for i, loadout in ipairs(char.loadouts) do
            local btnLoad = header:AddButton("Load##" .. char.uuid .. "_" .. i)
            btnLoad.OnClick = function() postLoadLoadout(char.uuid, i) end
            local btnOverwrite = header:AddButton("Save##overwrite_" .. char.uuid .. "_" .. i)
            btnOverwrite.SameLine = true
            btnOverwrite.OnClick = function() postOverwriteLoadout(char.uuid, i) end
            local btnDelete = header:AddButton("Delete##" .. char.uuid .. "_" .. i)
            btnDelete.SameLine = true
            btnDelete.OnClick = function() postDeleteLoadout(char.uuid, i) end
            local nameInput = header:AddInputText("##loadoutname_" .. char.uuid .. "_" .. i, loadout.name or "")
            nameInput.SameLine = true
            nameInput.EnterReturnsTrue = true
            nameInput.OnChange = function(c) postRenameLoadout(char.uuid, i, c.Text or "") end
        end
    else
        header:AddText("No saved loadouts.")
    end
    local btnSave = header:AddButton("Save Loadout##" .. char.uuid)
    btnSave.OnClick = function() postSaveLoadout(char.uuid) end
end

-- Read the party-portrait order from PlayerPortraits.AssignedCharacters; same source the topbar uses.  Returns {[uuid] = index} for sorting.
local function getPartyPortraitOrder()
    local order = {}
    local root = Ext.UI:GetRoot()
    local content = root and root:Find("ContentRoot")
    if not content or not content.Children then return order end
    for _, child in ipairs(content.Children) do
        if child.Name == "PlayerPortraits" then
            local assigned = child.DataContext and child.DataContext.CurrentPlayer and child.DataContext.CurrentPlayer.AssignedCharacters
            if assigned then
                for i, ac in ipairs(assigned) do
                    if ac.EntityUUID then order[ac.EntityUUID] = i end
                end
            end
            break
        end
    end
    return order
end

local function refreshLoadoutsTab()
    if not LoadoutsTabHandle then return end
    local snapshotExpanded = {}
    for k, v in pairs(LoadoutsExpandedByUuid) do snapshotExpanded[k] = v end
    if LoadoutsContentHandle then
        LoadoutsContentHandle:Destroy()
        LoadoutsContentHandle = nil
    end
    LoadoutsExpandedByUuid = snapshotExpanded
    LoadoutsContentHandle = LoadoutsTabHandle:AddGroup("LoadoutsContent")
    local root = LoadoutsContentHandle
    local data = LatestLoadoutsData
    if not data then
        root:AddText("Loading loadouts...")
        return
    end
    local currentActiveUuid
    for _, char in ipairs(data.characters or {}) do
        if char.isActive then currentActiveUuid = char.uuid; break end
    end
    if currentActiveUuid and currentActiveUuid ~= LoadoutsLastActiveUuid then
        LoadoutsExpandedByUuid[currentActiveUuid] = true
    end
    LoadoutsLastActiveUuid = currentActiveUuid
    if data.characters and #data.characters > 0 then
        local portraitOrder = getPartyPortraitOrder()
        local uiSortValid = next(portraitOrder) ~= nil
        if uiSortValid then
            for _, char in ipairs(data.characters) do
                if not char.isSummon and not portraitOrder[char.uuid] then
                    uiSortValid = false
                    break
                end
            end
        end
        if uiSortValid then
            table.sort(data.characters, function (a, b)
                local ai = portraitOrder[a.uuid] or 9999
                local bi = portraitOrder[b.uuid] or 9999
                if ai ~= bi then return ai < bi end
                return (a.name or "") < (b.name or "")
            end)
        end
        for _, char in ipairs(data.characters) do
            renderCharacterSection(root, char)
        end
    else
        root:AddText("No characters available.")
    end
    -- Summon override is host-only.  Non-host clients don't see these checkboxes.
    if data.isHost then
        root:AddSeparator()
        root:AddSeparatorText("Summons (host)")
        local cbAllOn = root:AddCheckbox("All summon reactions ON (autofire)")
        cbAllOn.Checked = data.summonMode == "all_on"
        cbAllOn.OnChange = function(c)
            postSetSummonReactionMode(c.Checked and "all_on" or "manual")
        end
        local cbAllOff = root:AddCheckbox("All summon reactions OFF")
        cbAllOff.Checked = data.summonMode == "all_off"
        cbAllOff.OnChange = function(c)
            postSetSummonReactionMode(c.Checked and "all_off" or "manual")
        end
        root:AddText("(If neither checked, summons use their own per-character loadouts.)")
        root:AddSeparator()
        root:AddSeparatorText("Multiplayer (host)")
        local cbSharedChest = root:AddCheckbox("Shared camp chest access in multiplayer games")
        cbSharedChest.Checked = data.sharedCampChestAccess == true
        cbSharedChest.OnChange = function(c)
            postSetSharedCampChestAccess(c.Checked)
        end
        root:AddText("(When loading equipment loadouts at camp, allow pulling items from any user's camp chest.)")
    end
end

local function showLeaderboard(payload)
    if LeaderboardWindow then
        LeaderboardWindow:Destroy()
        cellRefs.party = {}
        cellRefs.enemy = {}
        LoadoutsTabHandle = nil
        LoadoutsContentHandle = nil
    end
    local data = payload.board or {}
    local leaderboardEnabled = payload.enabled == true
    local damageWidth, takenWidth, killsWidth, healingWidth, receivedWidth = #"Damage", #"Taken", #"Kills", #"Healing", #"Healed"
    local nameWidth, partyCount, enemyCount = 0, 0, 0
    for uuid, stats in pairs(data) do
        nameWidth = math.max(nameWidth, #stats.name)
        damageWidth = math.max(damageWidth, #tostring(stats.damageDone or 0))
        takenWidth = math.max(takenWidth, #tostring(stats.damageTaken or 0))
        killsWidth = math.max(killsWidth, #tostring(stats.kills or 0))
        healingWidth = math.max(healingWidth, #tostring(stats.healingDone or 0))
        receivedWidth = math.max(receivedWidth, #tostring(stats.healingTaken or 0))
        if isPartyMember(uuid) then
            partyCount = partyCount + 1
        else
            enemyCount = enemyCount + 1
        end
    end
    local numColumns = 6
    local windowWidth = (nameWidth + damageWidth + takenWidth + killsWidth + healingWidth + receivedWidth)*8 + (numColumns - 1)*16 + 100
    local rowCount = 3 + partyCount + enemyCount
    local windowHeight = rowCount*18 + 20 + 60  -- extra room for the tab bar
    LeaderboardWindow = Ext.IMGUI.NewWindow("Brawl")
    LeaderboardWindow:SetSize({windowWidth, windowHeight})
    LeaderboardWindow.Closeable = true
    LeaderboardWindow.NoFocusOnAppearing = true
    local tabs = LeaderboardWindow:AddTabBar("BrawlTabs")
    local leaderboardTab = tabs:AddTabItem("Leaderboard")
    local partyTable = leaderboardTab:AddTable("PartyTotals", numColumns)
    cellRefs.partyTable = partyTable
    do
        local hdr = partyTable:AddRow()
        local btnToggle = hdr:AddCell():AddButton(leaderboardEnabled and "Disable" or "Enable")
        btnToggle.OnClick = function()
            Ext.ClientNet.PostMessageToServer("Brawl_LeaderboardSetEnabled", tostring(not leaderboardEnabled))
        end
        hdr:AddCell():AddText("Damage"):SetColor("Text", mediumYellow)
        hdr:AddCell():AddText("Taken"):SetColor("Text", mediumYellow)
        hdr:AddCell():AddText("Kills"):SetColor("Text", mediumYellow)
        hdr:AddCell():AddText("Healing"):SetColor("Text", mediumYellow)
        hdr:AddCell():AddText("Healed"):SetColor("Text", mediumYellow)
    end
    local nameColor = leaderboardEnabled and lightBlue or mediumGrey
    local enemyNameColor = leaderboardEnabled and lightRed or mediumGrey
    local party = {}
    for uuid, stats in pairs(data) do
        if isPartyMember(uuid) then
            party[#party + 1] = {uuid = uuid, stats = stats}
        end
    end
    -- Match in-game sidebar order; fall back to damageDone for party members missing from the portrait list.
    local portraitOrder = getPartyPortraitOrder()
    table.sort(party, function (a, b)
        local ai = portraitOrder[a.uuid]
        local bi = portraitOrder[b.uuid]
        if ai and bi then return ai < bi end
        if ai then return true end
        if bi then return false end
        return (a.stats.damageDone or 0) > (b.stats.damageDone or 0)
    end)
    local function applyDisabledColor(cell)
        if not leaderboardEnabled then cell:SetColor("Text", mediumGrey) end
    end
    for _, e in ipairs(party) do
        local row = partyTable:AddRow()
        row:AddCell():AddText(e.stats.name):SetColor("Text", nameColor)
        local dmgCell = row:AddCell():AddText(tostring(e.stats.damageDone or 0))
        local takenCell = row:AddCell():AddText(tostring(e.stats.damageTaken or 0))
        local killsCell = row:AddCell():AddText(tostring(e.stats.kills or 0))
        local healCell = row:AddCell():AddText(tostring(e.stats.healingDone or 0))
        local recvCell = row:AddCell():AddText(tostring(e.stats.healingTaken or 0))
        applyDisabledColor(dmgCell)
        applyDisabledColor(takenCell)
        applyDisabledColor(killsCell)
        applyDisabledColor(healCell)
        applyDisabledColor(recvCell)
        cellRefs.party[e.uuid] = {damage = dmgCell, taken = takenCell, kills = killsCell, healing = healCell, received = recvCell}
    end
    leaderboardTab:AddSeparator()
    local enemyTable = leaderboardTab:AddTable("EnemyTotals", numColumns)
    cellRefs.enemyTable = enemyTable
    local enemy = {}
    for uuid, stats in pairs(data) do
        if not isPartyMember(uuid) then
            enemy[#enemy + 1] = {uuid = uuid, stats = stats}
        end
    end
    table.sort(enemy, function (a, b)
        return (a.stats.damageDone or 0) > (b.stats.damageDone or 0)
    end)
    for _, e in ipairs(enemy) do
        local row = enemyTable:AddRow()
        row:AddCell():AddText(e.stats.name):SetColor("Text", enemyNameColor)
        local dmgCell = row:AddCell():AddText(tostring(e.stats.damageDone or 0))
        local takenCell = row:AddCell():AddText(tostring(e.stats.damageTaken or 0))
        local killsCell = row:AddCell():AddText(tostring(e.stats.kills or 0))
        local healCell = row:AddCell():AddText(tostring(e.stats.healingDone or 0))
        local recvCell = row:AddCell():AddText(tostring(e.stats.healingTaken or 0))
        applyDisabledColor(dmgCell)
        applyDisabledColor(takenCell)
        applyDisabledColor(killsCell)
        applyDisabledColor(healCell)
        applyDisabledColor(recvCell)
        cellRefs.enemy[e.uuid] = {damage = dmgCell, taken = takenCell, kills = killsCell, healing = healCell, received = recvCell}
    end
    LoadoutsTabHandle = tabs:AddTabItem("Loadouts")
    refreshLoadoutsTab()
    -- Ask the server for current loadout data; response will trigger another refreshLoadoutsTab.
    postRequestLoadouts()

    local encountersTab = tabs:AddTabItem("Encounters")
    local cbAutoSpawn = encountersTab:AddCheckbox("Spawn an encounter at the beginning of every fight")
    cbAutoSpawn.Checked = AutoSpawnEncounterState
    cbAutoSpawn.OnChange = function()
        AutoSpawnEncounterState = cbAutoSpawn.Checked
        Ext.ClientNet.PostMessageToServer("Encounters.SetAutoSpawnOnCombatStart", tostring(cbAutoSpawn.Checked))
    end
    AutoSpawnEncounterCheckbox = cbAutoSpawn
    local cbPerRound = encountersTab:AddCheckbox("Chance to spawn an encounter each round")
    cbPerRound.Checked = AutoSpawnPerRoundState
    cbPerRound.OnChange = function()
        AutoSpawnPerRoundState = cbPerRound.Checked
        Ext.ClientNet.PostMessageToServer("Encounters.SetAutoSpawnPerRoundEnabled", tostring(cbPerRound.Checked))
    end
    AutoSpawnPerRoundCheckbox = cbPerRound
    local chanceInput = encountersTab:AddInputText("##perRoundChance", tostring(AutoSpawnPerRoundChance) .. "%")
    chanceInput.SameLine = true
    chanceInput.EnterReturnsTrue = true
    chanceInput.OnChange = function(c)
        local n = tonumber((c.Text or ""):match("%d+")) or 0
        if n < 0 then n = 0 elseif n > 100 then n = 100 end
        AutoSpawnPerRoundChance = n
        c.Text = tostring(n) .. "%"
        Ext.ClientNet.PostMessageToServer("Encounters.SetAutoSpawnPerRoundChance", tostring(n))
    end
    AutoSpawnPerRoundChanceInput = chanceInput
    local cbWild = encountersTab:AddCheckbox("Chance to spawn random encounters in the wild (per ~20m walked)")
    cbWild.Checked = WildEncountersState
    cbWild.OnChange = function()
        WildEncountersState = cbWild.Checked
        Ext.ClientNet.PostMessageToServer("Encounters.SetRandomEncountersInWildEnabled", tostring(cbWild.Checked))
    end
    WildEncountersCheckbox = cbWild
    local wildChanceInput = encountersTab:AddInputText("##wildChance", tostring(WildEncountersChance) .. "%")
    wildChanceInput.SameLine = true
    wildChanceInput.EnterReturnsTrue = true
    wildChanceInput.OnChange = function(c)
        local n = tonumber((c.Text or ""):match("%d+")) or 0
        if n < 0 then n = 0 elseif n > 100 then n = 100 end
        WildEncountersChance = n
        c.Text = tostring(n) .. "%"
        Ext.ClientNet.PostMessageToServer("Encounters.SetRandomEncountersInWildChance", tostring(n))
    end
    WildEncountersChanceInput = wildChanceInput
    local cbHostileToAll = encountersTab:AddCheckbox("Hostile to all nearby NPCs (not just party)")
    cbHostileToAll.Checked = HostileToAllEncounterState
    cbHostileToAll.OnChange = function()
        HostileToAllEncounterState = cbHostileToAll.Checked
        Ext.ClientNet.PostMessageToServer("Encounters.SetHostileToAll", tostring(cbHostileToAll.Checked))
    end
    HostileToAllEncounterCheckbox = cbHostileToAll
    local btnSpawn = encountersTab:AddButton("Fight!")
    btnSpawn.OnClick = function()
        local payload = Ext.Json.Stringify({difficultyOffset = 0, hostileToAll = cbHostileToAll.Checked})
        Ext.ClientNet.PostMessageToServer("Encounters.SpawnAtPlayer", payload)
    end
    encountersTab:AddText("Click to spawn some level-appropriate enemies at your location."):SetColor("Text", mediumYellow)
    Ext.ClientNet.PostMessageToServer("Encounters.RequestAutoSpawnState", "")
    Ext.ClientNet.PostMessageToServer("Encounters.RequestHostileToAllState", "")
    Ext.ClientNet.PostMessageToServer("Encounters.RequestAutoSpawnPerRoundEnabled", "")
    Ext.ClientNet.PostMessageToServer("Encounters.RequestAutoSpawnPerRoundChance", "")
    Ext.ClientNet.PostMessageToServer("Encounters.RequestRandomEncountersInWildEnabled", "")
    Ext.ClientNet.PostMessageToServer("Encounters.RequestRandomEncountersInWildChance", "")
end

local function updateLeaderboard(data)
    for uuid, stats in pairs(data) do
        local refs = cellRefs.party[uuid] or cellRefs.enemy[uuid]
        if refs then
            refs.damage.Label = tostring(stats.damageDone or 0)
            refs.taken.Label = tostring(stats.damageTaken or 0)
            refs.kills.Label = tostring(stats.kills or 0)
            refs.healing.Label = tostring(stats.healingDone or 0)
            refs.received.Label = tostring(stats.healingTaken or 0)
        else
            if isPartyMember(uuid) then
                local row = cellRefs.partyTable:AddRow()
                row:AddCell():AddText(stats.name):SetColor("Text", lightBlue)
                local dmgCell = row:AddCell():AddText(tostring(stats.damageDone or 0))
                local takenCell = row:AddCell():AddText(tostring(stats.damageTaken or 0))
                local killsCell = row:AddCell():AddText(tostring(stats.kills or 0))
                local healCell = row:AddCell():AddText(tostring(stats.healingDone or 0))
                local recvCell = row:AddCell():AddText(tostring(stats.healingTaken or 0))
                cellRefs.party[uuid] = {damage = dmgCell, taken = takenCell, kills = killsCell, healing = healCell, received = recvCell}
            else
                local row = cellRefs.enemyTable:AddRow()
                row:AddCell():AddText(stats.name):SetColor("Text", lightRed)
                local dmgCell = row:AddCell():AddText(tostring(stats.damageDone or 0))
                local takenCell = row:AddCell():AddText(tostring(stats.damageTaken or 0))
                local killsCell = row:AddCell():AddText(tostring(stats.kills or 0))
                local healCell = row:AddCell():AddText(tostring(stats.healingDone or 0))
                local recvCell = row:AddCell():AddText(tostring(stats.healingTaken or 0))
                cellRefs.enemy[uuid] = {damage = dmgCell, taken = takenCell, kills = killsCell, healing = healCell, received = recvCell}
            end
        end
    end
end

local function disableDynamicCombatCamera()
    local globalSwitches = Ext.Utils.GetGlobalSwitches()
    globalSwitches.GameCameraEnableDynamicCombatCamera = false
end

-- thank u focus
local function directlyControlCharacterByIndex(characterIndex)
    if characterIndex then
        for _, child in ipairs(Ext.UI:GetRoot():Find("ContentRoot").Children) do
            if child.Name == "PlayerPortraits" and child.DataContext and child.DataContext.CurrentPlayer and child.DataContext.CurrentPlayer.AssignedCharacters then
                local character = child.DataContext.CurrentPlayer.AssignedCharacters[characterIndex]
                if character then
                    print("setting to character index", character, characterIndex)
                    child.DataContext.SelectCharacter:Execute(character)
                end
                break
            end
        end
    end
end

local function selectCharacterByUuid(targetUuid)
    withUI(function () pcall(function ()
        local root = Ext.UI.GetRoot()
        if root then
            for _, child in ipairs(root:Find("ContentRoot").Children) do
                if child.Name == "PlayerPortraits" then
                    for _, character in ipairs(child.DataContext.CurrentPlayer.AssignedCharacters) do
                        if character.EntityUUID == targetUuid then
                            child.DataContext.SelectCharacter:Execute(character)
                            return
                        end
                    end
                    return
                end
            end
        end
    end) end)
end

-- the last time the player touched anything, or the server asked for a selection itself
local LastInputAt = 0

local function onNetMessage(data)
    local channel = data.Channel:match("^Brawl_(.+)")
    if channel == "GainedControl" then
        DirectlyControlledCharacter = data.Payload
    elseif channel == "ModEnabled" then
        ModEnabled = data.Payload == "1"
        if not ModEnabled then
            AwaitingTarget = false
        end
    elseif channel == "AwaitingTarget" then
        AwaitingTarget = data.Payload == "1"
    elseif channel == "SelectCharacter" then
        LastInputAt = Ext.Utils.MonotonicTime()
        selectCharacterByUuid(data.Payload)
    elseif channel == "Notification" then
        showNotification(Ext.Json.Parse(data.Payload))
    elseif channel == "Leaderboard" then
        showLeaderboard(Ext.Json.Parse(data.Payload))
    elseif channel == "LeaderboardRefresh" then
        if LeaderboardWindow then
            showLeaderboard(Ext.Json.Parse(data.Payload))
        end
    elseif channel == "UpdateLeaderboard" then
        if LeaderboardWindow then
            updateLeaderboard(Ext.Json.Parse(data.Payload))
        end
    elseif channel == "Loadouts" then
        LatestLoadoutsData = Ext.Json.Parse(data.Payload)
        refreshLoadoutsTab()
    elseif data.Channel == "Encounters.AutoSpawnState" then
        AutoSpawnEncounterState = (data.Payload == "true")
        if AutoSpawnEncounterCheckbox then
            pcall(function() AutoSpawnEncounterCheckbox.Checked = AutoSpawnEncounterState end)
        end
    elseif data.Channel == "Encounters.HostileToAllState" then
        HostileToAllEncounterState = (data.Payload == "true")
        if HostileToAllEncounterCheckbox then
            pcall(function() HostileToAllEncounterCheckbox.Checked = HostileToAllEncounterState end)
        end
    elseif data.Channel == "Encounters.AutoSpawnPerRoundEnabledState" then
        AutoSpawnPerRoundState = (data.Payload == "true")
        if AutoSpawnPerRoundCheckbox then
            pcall(function() AutoSpawnPerRoundCheckbox.Checked = AutoSpawnPerRoundState end)
        end
    elseif data.Channel == "Encounters.AutoSpawnPerRoundChanceState" then
        local n = tonumber(data.Payload) or 5
        AutoSpawnPerRoundChance = n
        if AutoSpawnPerRoundChanceInput then
            pcall(function() AutoSpawnPerRoundChanceInput.Text = tostring(n) .. "%" end)
        end
    elseif data.Channel == "Encounters.RandomEncountersInWildEnabledState" then
        WildEncountersState = (data.Payload == "true")
        if WildEncountersCheckbox then
            pcall(function() WildEncountersCheckbox.Checked = WildEncountersState end)
        end
    elseif data.Channel == "Encounters.RandomEncountersInWildChanceState" then
        local n = tonumber(data.Payload) or 5
        WildEncountersChance = n
        if WildEncountersChanceInput then
            pcall(function() WildEncountersChanceInput.Text = tostring(n) .. "%" end)
        end
    elseif channel == "DisableDynamicCombatCamera" then
        disableDynamicCombatCamera()
    -- elseif data.Channel == "NextCombatRound" then
    --     setDirectlyControlledCharacterIndex()
    -- elseif data.Channel == "CombatRoundStarted" then
    --     directlyControlCharacterByIndex(DirectlyControlledCharacterIndex)
    end
end

local function onMCMSettingSaved(payload)
    if payload and payload.modUUID == ModuleUUID and payload.settingId and HotkeySettings[payload.settingId] then
        HotkeySettings[payload.settingId](payload.value)
    end
end

-- In real time every party member has a live turn at once, and the game's camera latches onto whichever of
-- your characters just got one, so it kept wandering off to companions mid-fight. Keep it on the one you control.
local cameraGuardOn, cameraGuardTicks = true, 0
-- the character the player picked, and when we last asked the game to put it back
local chosenUuid, reselectedAt, reselectTries = nil, 0, 0

-- in multiplayer every player's selected character has ClientControl, the server tells us which one is ours
local function getOwnControlled()
    local selected = Ext.Entity.GetAllEntitiesWithComponent("ClientControl")
    local lastUuid = getDirectlyControlledCharacter()
    local last = lastUuid and Ext.Entity.Get(lastUuid)
    local userId = last and last.UserReservedFor and last.UserReservedFor.UserID
    if not userId then
        return #selected == 1 and selected[1] or nil
    end
    for _, entity in ipairs(selected) do
        if entity.UserReservedFor and entity.UserReservedFor.UserID == userId then
            return entity
        end
    end
end

local function keepCameraOnControlled()
    cameraGuardTicks = cameraGuardTicks + 1
    if cameraGuardTicks % 30 == 1 then
        cameraGuardOn = ModEnabled and not (MCM and MCM.Get("turn_based_swarm_mode"))
    end
    if not cameraGuardOn then
        return
    end
    local controlled = getOwnControlled()
    if not controlled or not controlled.Uuid then
        return
    end
    local now = Ext.Utils.MonotonicTime()
    local fighting = controlled.TurnBased and controlled.TurnBased.IsActiveCombatTurn
    -- The game hands control to whoever has the highest initiative when a round turns over, and the camera
    -- goes with it. A change nobody asked for during the fight gets put back, unless that character went down.
    if controlled.Uuid.EntityUuid ~= chosenUuid then
        local chosen = chosenUuid and Ext.Entity.Get(chosenUuid)
        local chosenUp = chosen and chosen.Health and chosen.Health.Hp > 0
        -- a character handed to another player, or a change the game keeps forcing (cutscene, possession), wins
        local sameUser = chosen and chosen.UserReservedFor and controlled.UserReservedFor
            and chosen.UserReservedFor.UserID == controlled.UserReservedFor.UserID
        if fighting and chosenUp and sameUser and reselectTries < 3 and now - LastInputAt > 600 then
            if now - reselectedAt > 300 then
                reselectedAt = now
                reselectTries = reselectTries + 1
                selectCharacterByUuid(chosenUuid)
            end
            return
        end
        chosenUuid = controlled.Uuid.EntityUuid
        reselectTries = 0
    elseif now - reselectedAt > 2000 then
        reselectTries = 0
    end
    if not fighting then
        return
    end
    local camera = Ext.Entity.GetAllEntitiesWithComponent("GameCameraBehavior")[1]
    local behavior = camera and camera.GameCameraBehavior
    local following = behavior and behavior.Targets and behavior.Targets[1]
    if following and following.PartyMember and following.Uuid and following.Uuid.EntityUuid ~= controlled.Uuid.EntityUuid then
        behavior.Targets[1] = controlled
    end
end

local function onSessionLoaded()
    -- every frame, so the camera never gets to start moving toward the companion
    Ext.Events.Tick:Subscribe(keepCameraOnControlled)
    local function touched() LastInputAt = Ext.Utils.MonotonicTime() end
    Ext.Events.KeyInput:Subscribe(touched)
    Ext.Events.MouseButtonInput:Subscribe(touched)
    Ext.Events.ControllerButtonInput:Subscribe(touched)
    Ext.Events.KeyInput:Subscribe(onKeyInput)
    Ext.Events.ControllerButtonInput:Subscribe(onControllerButtonInput)
    Ext.Events.ControllerAxisInput:Subscribe(onControllerAxisInput)
    Ext.Events.MouseButtonInput:Subscribe(onMouseButtonInput)
    Ext.Events.NetMessage:Subscribe(onNetMessage)
    -- APoCS settling signal: ecl::camera component is client-only, so listen here and ping server.
    Ext.Entity.OnCreateDeferred("CameraArriveWatcher", function(entity)
        Ext.ClientNet.PostMessageToServer("Brawl_APoCSCameraReady", "")
    end)
end

Ext.Events.SessionLoaded:Subscribe(onSessionLoaded)
if MCM then
    Ext.ModEvents.BG3MCM["MCM_Setting_Saved"]:Subscribe(onMCMSettingSaved)
end
