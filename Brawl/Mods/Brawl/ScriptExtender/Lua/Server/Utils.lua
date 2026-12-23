local function getBasename(path)
    path = path:gsub("\\", "/")
    local name = path:match(".*/([^/]+)$") or path
    return name:match("(.+)%..+$") or name
end

-- debug log file: versions and load order on top, then the last LOG_MAX lines. Rewritten every couple of
-- seconds so it's still there after a crash to desktop
local LOG_FILE = "Brawl/debug.log"
local LOG_MAX = 3000
local LOG_SAVE_DELAY = 2000
local logHeader = {}
-- ring buffer, logNext is the slot the next line goes in (and the oldest line once it's full)
local logLines = {}
local logNext = 1
local logTimer

local function flushLog()
    if logTimer then
        Ext.Timer.Cancel(logTimer)
        logTimer = nil
    end
    local out = {}
    for _, line in ipairs(logHeader) do
        out[#out + 1] = line
    end
    local count = #logLines
    for i = 0, count - 1 do
        out[#out + 1] = logLines[(logNext - 1 + i) % count + 1]
    end
    Ext.IO.SaveFile(LOG_FILE, table.concat(out, "\n") .. "\n")
end

local function formatLogLine(...)
    local parts = {}
    for i = 1, select("#", ...) do
        local v = select(i, ...)
        if type(v) == "table" or type(v) == "userdata" then
            local ok, s = pcall(Ext.DumpExport, v)
            v = ok and s or tostring(v)
        end
        parts[#parts + 1] = tostring(v)
    end
    return string.format("%.3f %s", Ext.Utils.MonotonicTime()/1000, table.concat(parts, " "))
end

local function fileLog(...)
    logLines[logNext] = formatLogLine(...)
    logNext = logNext % LOG_MAX + 1
    if not logTimer then
        logTimer = Ext.Timer.WaitFor(LOG_SAVE_DELAY, function ()
            logTimer = nil
            flushLog()
        end)
    end
end

local function debugDisplay(fn, src, ...)
    if not Constants.DEBUG_LOGGING then
        return
    elseif Constants.DEBUG_LOGGING == true or (src and Constants.DEBUG_LOGGING[getBasename(src)]) then
        fn(...)
        fileLog(getBasename(src or "?"), ...)
    end
end

local function startDebugLog()
    logLines = {}
    logNext = 1
    local mods = {}
    for _, uuid in ipairs(Ext.Mod.GetLoadOrder()) do
        local mod = Ext.Mod.GetMod(uuid)
        if mod then
            mods[#mods + 1] = mod.Info.Name .. " " .. table.concat(mod.Info.ModVersion, ".")
        end
    end
    logHeader = {
        formatLogLine("Brawl", table.concat(Ext.Mod.GetMod(ModuleUUID).Info.ModVersion, "."), "SE", Ext.Utils.Version(), "swarm", tostring(State and State.Settings.TurnBasedSwarmMode)),
        formatLogLine("load order:", table.concat(mods, " | ")),
    }
    flushLog()
end

-- the game's turn order is a list of groups plus a list of indexes into it, log both whenever we touch it
local function logTurnOrder(tag, combatEntity)
    if not Constants.DEBUG_LOGGING then return end
    local turnOrder = combatEntity and combatEntity.TurnOrder
    if not turnOrder then
        fileLog("[TurnOrder]", tag, "no combat entity")
        return
    end
    local indexField = Constants.TURN_GROUPS == "CurrentGroups" and "CurrentTurnOrder" or "TurnOrderIndices"
    local indexes = {}
    for _, idx in ipairs(turnOrder[indexField]) do
        indexes[#indexes + 1] = tostring(idx)
    end
    local groups = {}
    for i, group in ipairs(turnOrder[Constants.TURN_GROUPS]) do
        local names = {}
        for _, member in ipairs(group.Members) do
            local uuid = member.Entity and member.Entity.Uuid and member.Entity.Uuid.EntityUuid
            names[#names + 1] = uuid and (Utils.getDisplayName(uuid) or uuid) or "nil"
        end
        groups[#groups + 1] = string.format("%d:%s[%s]", i - 1, tostring(group.Initiative), table.concat(names, ","))
    end
    fileLog("[TurnOrder]", tag, "round", turnOrder.Round, "groups", #turnOrder[Constants.TURN_GROUPS], "indexes", table.concat(indexes, ","), table.concat(groups, " "))
end

local function debugPrint(...)
    if not Constants.DEBUG_LOGGING then return end
    debugDisplay(_P, (debug.getinfo(2, "S") or {}).short_src, ...)
end

local function debugDump(...)
    if not Constants.DEBUG_LOGGING then return end
    debugDisplay(_D, (debug.getinfo(2, "S") or {}).short_src, ...)
end

local function dumpAllEntityKeys(entity)
    local components = entity:GetAllComponents()
    local keys = {}
    for k, _ in pairs(components) do
        keys[#keys + 1] = k
    end
    table.sort(keys, function (a, b) return a < b end)
    for _, k in ipairs(keys) do
        _P(k)
    end
end

local function dumpInventory(entity)
    if entity and entity.InventoryOwner and entity.InventoryOwner.Inventories then
        _P(M.Utils.getDisplayName(entity.Uuid.EntityUuid), "has", #entity.InventoryOwner.Inventories, "INVENTORIES")
        for i, inventory in ipairs(entity.InventoryOwner.Inventories) do
            _P("INVENTORY", i, inventory.InventoryData.Type)
            if inventory.InventoryContainer and inventory.InventoryContainer.Items then
                for slot, item in pairs(inventory.InventoryContainer.Items) do
                    if item.Item and item.Item.Uuid and item.Item.Uuid.EntityUuid then
                        _P(slot, M.Utils.getDisplayName(item.Item.Uuid.EntityUuid), item.Item.Uuid.EntityUuid)
                    end
                end
            end
        end
    end
end

local function getEquipmentInventory(entity)
    if entity and entity.InventoryOwner and entity.InventoryOwner.Inventories then
        for i, inventory in ipairs(entity.InventoryOwner.Inventories) do
            if inventory.InventoryData and inventory.InventoryData.Type == "Equipment" then
                return inventory
            end
        end
    end
end

local function getEquippedMeleeWeapon(uuid)
    if uuid then
        local inv = getEquipmentInventory(Ext.Entity.Get(uuid))
        if inv and inv.InventoryContainer and inv.InventoryContainer.Items and inv.InventoryContainer.Items[Constants.MELEE_WEAPON_SLOT] then
            return inv.InventoryContainer.Items[Constants.MELEE_WEAPON_SLOT].Item
        end
    end
end

local function getEquippedRangedWeapon(uuid)
    if uuid then
        local inv = getEquipmentInventory(Ext.Entity.Get(uuid))
        if inv and inv.InventoryContainer and inv.InventoryContainer.Items and inv.InventoryContainer.Items[Constants.RANGED_WEAPON_SLOT] then
            return inv.InventoryContainer.Items[Constants.RANGED_WEAPON_SLOT].Item
        end
    end
end

local function getMeleeWeaponRange(uuid)
    local item = getEquippedMeleeWeapon(uuid)
    if not item or not item.Weapon or not item.Weapon.WeaponRange then
        return Constants.MELEE_RANGE
    end
    return item.Weapon.WeaponRange
end

local function getRangedWeaponRange(uuid)
    local item = getEquippedRangedWeapon(uuid)
    if not item or not item.Weapon or not item.Weapon.WeaponRange then
        return Constants.RANGED_RANGE_MAX
    end
    return item.Weapon.WeaponRange
end

local function getInitiativeDie()
    return Ext.Stats.GetStatsManager().ExtraData.InitiativeDie
end

local function dumpEntityToFile(entityUuid)
    Ext.IO.SaveFile(entityUuid .. ".json", Ext.DumpExport(Ext.Entity.Get(entityUuid):GetAllComponents()))
end

-- asked for constantly (every debug line builds one even with logging off), names barely ever change
local nameCache = {}

local function getDisplayName(entityUuid)
    if entityUuid == nil then
        return nil
    end
    local now = Ext.Utils.MonotonicTime()
    local cached = nameCache[entityUuid]
    if cached and now - cached.time < 10000 then
        return cached.name
    end
    local displayName = M.Osi.GetDisplayName(entityUuid)
    local name = displayName ~= nil and M.Osi.ResolveTranslatedString(displayName) or nil
    nameCache[entityUuid] = {time = now, name = name}
    return name
end

local function isAliveAndCanFight(entityUuid)
    if Constants.IS_TRAINING_DUMMY[entityUuid] == true then
        return true
    end
    local isDead = M.Osi.IsDead(entityUuid)
    if isDead == nil then
        return false
    end
    if isDead == 1 then
        return false
    end
    local hitpoints = M.Osi.GetHitpoints(entityUuid)
    if hitpoints == nil then
        return false
    end
    if hitpoints == 0 then
        return false
    end
    local canFight = M.Osi.CanFight(entityUuid)
    if canFight == nil then
        return false
    end
    if canFight == 0 then
        return false
    end
    return true
end

-- thank u hippo (modified from hippo0o/bg3-mods & AtilioA/BG3-volition-cabinet)
local function getNearby(source, radius)
    local entity = Ext.Entity.Get(source)
    local nearby = {}
    if entity and entity.Transform then
        local sourcePosition = entity.Transform.Transform.Translate
        local radiusSquared = radius*radius
        -- characters only, the Uuid query also walks every item in the level
        local entities = Ext.Entity.GetAllEntitiesWithComponent("ServerCharacter")
        for _, e in ipairs(entities) do
            if e and e.Transform and e.Transform.Transform then
                local position = e.Transform.Transform.Translate
                local dx = sourcePosition[1] - position[1]
                local dy = sourcePosition[2] - position[2]
                local dz = sourcePosition[3] - position[3]
                if dx*dx + dy*dy + dz*dz <= radiusSquared and e.Uuid then
                    local uuid = e.Uuid.EntityUuid
                    if uuid and M.Utils.isAliveAndCanFight(uuid) then
                        nearby[#nearby + 1] = uuid
                    end
                end
            end
        end
    end
    return nearby
end

local function checkNearby()
    local nearby = M.Utils.getNearby(M.Osi.GetHostCharacter(), 50)
    for _, uuid in ipairs(nearby) do
        _P(M.Utils.getDisplayName(uuid), uuid, M.Osi.CanJoinCombat(uuid))
    end
end

local function isDowned(entityUuid)
    return M.Osi.IsDead(entityUuid) == 0 and M.Osi.GetHitpoints(entityUuid) == 0
end

local function isPlayerOrAlly(entityUuid)
    return M.Osi.IsPlayer(entityUuid) == 1 or M.Osi.IsAlly(M.Osi.GetHostCharacter(), entityUuid) == 1
end

-- the portals in the Gauntlet of Shar are items that fight, the game keeps the fight going until they're gone
local function isHostileObject(uuid)
    if Osi.IsItem(uuid) ~= 1 or Osi.IsDestroyed(uuid) == 1 or Osi.IsOnStage(uuid) ~= 1 then
        return false
    end
    return Osi.CanFight(uuid) == 1 and (Osi.GetHitpoints(uuid) or 0) > 0 and Osi.IsEnemy(Osi.GetHostCharacter(), uuid) == 1
end

local function hasHostileObject(combatGuid)
    for _, row in ipairs(Osi.DB_Is_InCombat:Get(nil, combatGuid) or {}) do
        if isHostileObject(string.sub(row[1], -36)) then
            return true
        end
    end
    return false
end

local function isPugnacious(potentialEnemyUuid, uuid)
    if uuid == nil then
        uuid = M.Osi.GetHostCharacter()
        if uuid == nil then
            return nil
        end
    end
    return M.Osi.IsEnemy(uuid, potentialEnemyUuid) == 1
end

-- from https://github.com/Norbyte/bg3se/blob/main/Docs/API.md#helper-functions
local function peerToUserId(peerId)
    return (peerId & 0xffff0000) | 0x0001
end

local function userToPeerId(userId)
    return (userId & 0xffff0000) | ((userId & 0x0000ffff) - 1)
end

-- thank u focus
---@return "EASY"|"MEDIUM"|"HARD"|"HONOUR"
local function getDifficulty()
    local difficulty = M.Osi.GetRulesetModifierString("cac2d8bd-c197-4a84-9df1-f86f54ad4521")
    if difficulty == "HARD" and M.Osi.GetRulesetModifierBool("338450d9-d77d-4950-9e1e-0e7f12210bb3") == 1 then
        return "HONOUR"
    end
    return difficulty
end

local function split(inputstr, sep)
    if sep == nil then
        sep = "%s" -- whitespace
    else
        sep = string.gsub(sep, "([^%w])", "%%%1")
    end
    local t = {}
    for str in string.gmatch(inputstr, "([^" .. sep .. "]+)") do
        table.insert(t, str)
    end
    return t
end

local function isZoneSpell(spellName)
    return (spellName .. "_"):sub(1, 5) == "Zone_"
end

local function isProjectileSpell(spellName)
    return (spellName .. "_"):sub(1, 11) == "Projectile_"
end

local function convertSpellRangeToNumber(range, uuid)
    if range == "RangedMainWeaponRange" then
        return M.Utils.getRangedWeaponRange(uuid)
    elseif range == "ThrownObjectRange" then
        return Constants.THROWN_RANGE_MAX
    elseif range == "MeleeMainWeaponRange" then
        return M.Utils.getMeleeWeaponRange(uuid)
    else
        return tonumber(range)
    end
end

local function getPersistentModVars(label)
    local modVars = Ext.Vars.GetModVariables(ModuleUUID)
    if label ~= nil then
        return modVars[label]
    end
    return modVars
end

local spellRanges = {}

local function getSpellRange(spellName)
    if not spellName then
        return "MeleeMainWeaponRange"
    end
    if spellRanges[spellName] then
        return spellRanges[spellName]
    end
    local spell = Ext.Stats.Get(spellName)
    local range
    if M.Utils.isZoneSpell(spellName) then
        range = spell.Range
    elseif spell.TargetRadius ~= "" then
        range = spell.TargetRadius
    elseif spell.AreaRadius ~= "" then
        range = spell.AreaRadius
    else
        range = "MeleeMainWeaponRange"
    end
    spellRanges[spellName] = range
    return range
end

local function isVisible(uuid, targetUuid)
    if M.Osi.HasActiveStatus(uuid, "TRUESIGHT") == 1 or M.Osi.HasActiveStatus(uuid, "MOD_Generic_Truesight") == 1 then
        return true
    end
    local hasSeeInvisibility = M.Osi.HasActiveStatus(uuid, "SEE_INVISIBILITY") == 1 or M.Osi.HasActiveStatus(uuid, "MAG_SEE_INVISIBILITY_HIDDEN_IGNORE_RESTING") == 1
    if hasSeeInvisibility and M.Osi.GetDistanceTo(uuid, targetUuid) <= 9 then
        return true
    end
    return M.Osi.IsInvisible(targetUuid) == 0 and M.Osi.HasActiveStatus(targetUuid, "SNEAKING") == 0
end

local function isMeleeArchetype(archetype)
    return archetype:find("melee") ~= nil or archetype:find("beast") ~= nil
end

local function isHealerArchetype(archetype)
    return archetype:find("healer") ~= nil
end

local function isOnSameLevel(uuid1, uuid2)
    local level1 = M.Osi.GetRegion(uuid1)
    local level2 = M.Osi.GetRegion(uuid2)
    return level1 ~= nil and level2 ~= nil and level1 == level2
end

local function getForwardVector(entityUuid)
    local entity = Ext.Entity.Get(entityUuid)
    local rotationQuat = entity.Transform.Transform.RotationQuat
    local x = rotationQuat[1]
    local y = rotationQuat[2]
    local z = rotationQuat[3]
    local w = rotationQuat[4]
    local forwardX = 2*(x*z - w*y)
    local forwardY = 2*(y*z + w*x)
    local forwardZ = w*w - x*x - y*y + z*z
    local magnitude = math.sqrt(forwardX^2 + forwardY^2 + forwardZ^2)
    return forwardX/magnitude, forwardY/magnitude, forwardZ/magnitude
end

local function getPointInFrontOf(entityUuid, distance)
    local entity = Ext.Entity.Get(entityUuid)
    local forwardX, forwardY, forwardZ = M.Utils.getForwardVector(entityUuid)
    local translate = entity.Transform.Transform.Translate
    return translate[1] + forwardX*distance, translate[2] + forwardY*distance, translate[3] + forwardZ*distance
end

local function isCounterspell(spellName)
    for _, counterspell in ipairs(Constants.COUNTERSPELLS) do
        if spellName == counterspell then
            return true
        end
    end
    return false
end

-- Resolve enemy tier index for an entity.  Checks Brawl-Encounters spawned records first (no runtime
-- dependency on Mods.ToT being loaded), then falls back to an active ToT scenario's enemy list.
local function getEnemyTier(uuid)
    if Encounters and Encounters.Tracking and Encounters.Tracking.spawned then
        local rec = Encounters.Tracking.spawned[uuid]
        if rec and rec.tier then
            return M.Utils.getTierIndex(rec.tier)
        end
    end
    if Mods.ToT and Mods.ToT.PersistentVars and Mods.ToT.PersistentVars.Scenario and Mods.ToT.PersistentVars.Scenario.Enemies then
        for _, enemyGroup in ipairs(Mods.ToT.PersistentVars.Scenario.Enemies) do
            for _, enemy in ipairs(enemyGroup) do
                if enemy.GUID == uuid then
                    return M.Utils.getTierIndex(enemy.Tier)
                end
            end
        end
    end
end

local function isExcludedEnemyTier(uuid)
    if State.Session.ExcludeEnemyTierIndex ~= nil then
        local enemyTier = getEnemyTier(uuid)
        if enemyTier and enemyTier >= State.Session.ExcludeEnemyTierIndex then
            return true
        end
    end
    return false
end

local function isActiveCombatTurn(uuid)
    if uuid then
        local entity = Ext.Entity.Get(uuid)
        if entity and entity.TurnBased and entity.TurnBased.IsActiveCombatTurn then
            return true
        end
    end
    return false
end

local function removeNegativeStatuses(uuid)
    -- Osi.RemoveStatusesWithGroup(uuid, "SG_Charmed")
    -- Osi.RemoveStatusesWithGroup(uuid, "SG_Petrified")
    -- Osi.RemoveStatusesWithGroup(uuid, "SG_Cursed")
    -- Osi.RemoveStatusesWithGroup(uuid, "SG_Stunned")
    -- Osi.RemoveStatusesWithGroup(uuid, "SG_Incapacitated")
    -- Osi.RemoveStatusesWithGroup(uuid, "SG_Blinded")
    -- Osi.RemoveStatusesWithGroup(uuid, "SG_Polymorph")
    -- Osi.RemoveStatusesWithGroup(uuid, "SG_Condition")
    -- Osi.RemoveStatusesWithGroup(uuid, "SG_Prone")
    -- Osi.RemoveStatusesWithGroup(uuid, "SG_Surface")
    -- Osi.RemoveStatusesWithGroup(uuid, "SG_Dominated")
    -- Osi.RemoveStatus(uuid, "SILENCED")
    Osi.RemoveStatus(uuid, "ATT_FEEBLEMIND", "")
    Osi.RemoveStatus(uuid, "ATT_TIMECOMPRESSION", "")
end

local function clearOsirisQueue(uuid)
    debugPrint("clearOsirisQueue", uuid, getDisplayName(uuid))
    if State.Settings.TurnBasedSwarmMode then
        Movement.clearActiveMovements(uuid)
        Swarm.cancelActionSequenceFailsafeTimer(uuid)
    end
    Osi.PurgeOsirisQueue(uuid, 1)
    Osi.FlushOsirisQueue(uuid)
end

local function contains(t, v)
    for _, x in ipairs(t) do
        if x == v then
            return true
        end
    end
    return false
end

local function startsWith(str, prefix)
    return str:sub(1, #prefix) == prefix
end

local function isToT()
    return Mods.ToT ~= nil and Mods.ToT.IsActive()
end

local function isBlinded(uuid)
    return M.Osi.HasActiveStatusWithGroup(uuid, "SG_Blinded") == 1
end

local function isSilenced(uuid)
    -- nb: what other labels can silences have? :/
    if M.Osi.HasActiveStatus(uuid, "SILENCED") == 1 then
        return true
    elseif M.Osi.HasActiveStatus(uuid, "SHA_SILENTLIBRARY_LIBRARIANSILENCE_STATUS") == 1 then
        return true
    end
    return false
end

local function isHarmful(spellFlags)
    if spellFlags then
        for _, spellFlag in ipairs(spellFlags) do
            if spellFlag == "IsHarmful" then
                return true
            end
        end
    end
    return false
end

local function hasBeneficialStatus(entityUuid, statusLabel)
    local entity = Ext.Entity.Get(entityUuid)
    if entity and entity.ServerCharacter and entity.ServerCharacter.StatusManager and entity.ServerCharacter.StatusManager.Statuses then
        for _, status in ipairs(entity.ServerCharacter.StatusManager.Statuses) do
            if status.StatusId == statusLabel and status.SourceSpell and status.SourceSpell.OriginatorPrototype then
                local stats = Ext.Stats.Get(status.SourceSpell.OriginatorPrototype)
                if stats then
                    if stats.VerbalIntent == "Buff" or stats.VerbalIntent == "Healing" then
                        return true
                    elseif not isHarmful(stats.SpellFlags) then
                        return true
                    end
                end
            end
        end
    end
    return false
end

-- thank u hippo0o
local function remove(uuid)
    Osi.PROC_RemoveAllPolymorphs(uuid)
    Osi.PROC_RemoveAllDialogEntriesForSpeaker(uuid)
    Osi.SetOnStage(uuid, 0)
    Osi.SetHasDialog(uuid, 0)
    Osi.RequestDelete(uuid)
    Osi.RequestDeleteTemporary(uuid)
    Osi.UnloadItem(uuid)
    Osi.Die(uuid, 2, Constants.NULL_UUID, 0, 1)
end

local function changeHagHairStat(uuid, oldStat, newStat)
    if startsWith(oldStat, "HAG_HAIR_") and startsWith(newStat, "HAG_HAIR_") then
        local entity = Ext.Entity.Get(uuid)
        local numOldStats = 0
        if entity and entity.StatusContainer and entity.StatusContainer.Statuses then
            for _, status in pairs(entity.StatusContainer.Statuses) do
                if status == oldStat then
                    numOldStats = numOldStats + 1
                end
            end
        end
        print(M.Utils.getDisplayName(uuid), "changeHagHairStat", oldStat, newStat, numOldStats)
        if numOldStats > 0 then
            Osi.RemoveStatus(uuid, oldStat)
            for i = 1, numOldStats do
                Osi.ApplyStatus(uuid, newStat, -1)
            end
        end
    end
end

local function createDummyObject(position)
    local dummyUuid = Osi.CreateAt(Constants.INVISIBLE_TEMPLATE_UUID, position[1], position[2], position[3], 0, 0, "")
    local dummyEntity = Ext.Entity.Get(dummyUuid)
    dummyEntity.GameObjectVisual.Scale = 0.0
    dummyEntity:Replicate("GameObjectVisual")
    Ext.Timer.WaitFor(1000, function ()
        Osi.RequestDelete(dummyUuid)
    end)
    return dummyUuid
end

local function showNotification(uuid, text, duration)
    if State.isPlayerControllingDirectly(uuid) then
        duration = duration or math.ceil(Constants.MOD_STATUS_MESSAGE_DURATION / 1000)
        Ext.ServerNet.PostMessageToClient(uuid, "Brawl_Notification", Ext.Json.Stringify({text = text, duration = duration}))
    end
end

local function applyAttackMoveTargetVfx(targetUuid)
    -- Osi.ApplyStatus(targetUuid, "HEROES_FEAST_CHEST", 1)
    Osi.ApplyStatus(targetUuid, "END_HIGHHALLINTERIOR_DROPPODTARGET_VFX", 1)
    Osi.ApplyStatus(targetUuid, "MAG_ARCANE_VAMPIRISM_VFX", 1)
end

local function applyOnMeTargetVfx(targetUuid)
    Osi.ApplyStatus(targetUuid, "GUIDED_STRIKE", 1)
    Osi.ApplyStatus(targetUuid, "MAG_ARCANE_VAMPIRISM_VFX", 1)
    -- Osi.ApplyStatus(targetUuid, "END_HIGHHALLINTERIOR_DROPPODTARGET_VFX", 1)
    -- Osi.ApplyStatus(targetUuid, "PASSIVE_DISCIPLE_OF_LIFE", 1)
    -- Osi.ApplyStatus(targetUuid, "EPI_SPECTRALVOICEVFX", 1)
end

local function isPlayerTurnEnded(uuid)
    local entity = Ext.Entity.Get(uuid)
    if entity and entity.TurnBased and entity.TurnBased.RequestedEndTurn == false then
        return false
    end
    return true
end

local function getTrackingDistance()
    return State.Settings.TurnBasedSwarmMode and Constants.TRACKING_DISTANCE_TBSM or Constants.TRACKING_DISTANCE_RT
end

local function canAct(uuid)
    if not uuid or M.Utils.isDowned(uuid) or not M.Utils.isAliveAndCanFight(uuid) then
        return false
    end
    for _, noActionStatus in ipairs(Constants.NO_ACTION_STATUSES) do
        local hit
        if M.Utils.startsWith(noActionStatus, "SG_") then
            hit = M.Osi.HasActiveStatusWithGroup(uuid, noActionStatus) == 1
        else
            hit = M.Osi.HasActiveStatus(uuid, noActionStatus) == 1
        end
        if hit then
            debugPrint(M.Utils.getDisplayName(uuid), "has a no action status", noActionStatus)
            return false
        end
    end
    return true
end

local function canMove(uuid)
    local entity = Ext.Entity.Get(uuid)
    if entity and entity.CanMove and entity.CanMove.Flags then
        for _, flag in ipairs(entity.CanMove.Flags) do
            if flag == "CanMove" then
                return true
            end
        end
    end
    return false
end

-- Thanks Focus
local function hasLoseControlStatus(uuid)
    local entity = Ext.Entity.Get(uuid)
    if entity and entity.StatusLoseControl ~= nil then
        return true
    end
    return false
end

local function isHostileTarget(uuid, targetUuid)
    local isBrawlerPlayerOrAlly = M.Utils.isPlayerOrAlly(uuid)
    local isPotentialTargetPlayerOrAlly = M.Utils.isPlayerOrAlly(targetUuid)
    local isHostile = false
    if isBrawlerPlayerOrAlly and isPotentialTargetPlayerOrAlly then
        isHostile = false
    elseif isBrawlerPlayerOrAlly and not isPotentialTargetPlayerOrAlly then
        isHostile = M.Osi.IsEnemy(uuid, targetUuid) == 1
    elseif not isBrawlerPlayerOrAlly and isPotentialTargetPlayerOrAlly then
        isHostile = M.Osi.IsEnemy(uuid, targetUuid) == 1
    elseif not isBrawlerPlayerOrAlly and not isPotentialTargetPlayerOrAlly then
        -- Brawl-spawned encounter enemies are never hostile to each other
        local spawned = Encounters and Encounters.Tracking and Encounters.Tracking.spawned
        if spawned and spawned[uuid] and spawned[targetUuid] then
            isHostile = false
        else
            isHostile = M.Osi.IsEnemy(uuid, targetUuid) == 1
        end
    else
        debugPrint(M.Utils.getDisplayName(uuid), "isHostileTarget: what happened here?", uuid, targetUuid, M.Utils.getDisplayName(targetUuid))
    end
    return isHostile
end

local function getEnemyFactions()
    local enemyFactions = {}
    for uuid, _ in pairs(M.Roster.getBrawlers()) do
        if M.Utils.isPugnacious(uuid) then
            local faction = Osi.GetFaction(uuid)
            if faction and not enemyFactions[faction] then
                enemyFactions[faction] = uuid
            end
        end
    end
    return enemyFactions
end

local function getNarrativeCombatLabel(combatGuid)
    local narrativeCombat = Osi.DB_GLO_NarrativeCombat_ID:Get(nil, combatGuid)
    if narrativeCombat and #narrativeCombat > 0 and narrativeCombat[1][1] then
        debugPrint("Narrative combat identifier", narrativeCombat[1][1])
        return narrativeCombat[1][1]
    end
end

-- the party's combat, not just the first one in the world: a background NPC fight would get our turn order edits.
-- party members drop out of combat while paused, so fall back to the helper's fight, then any brawler's
local function getCombatEntity()
    local host = M.Osi.GetHostCharacter()
    local combatGuid = host and M.Osi.CombatGetGuidFor(host)
    if not combatGuid then
        for uuid in pairs(State.Session.Players or {}) do
            combatGuid = M.Osi.CombatGetGuidFor(uuid)
            if combatGuid then break end
        end
    end
    if not combatGuid and State.Session.CombatHelper then
        combatGuid = M.Osi.CombatGetGuidFor(State.Session.CombatHelper)
    end
    if not combatGuid and M.Roster then
        for uuid in pairs(M.Roster.getBrawlers()) do
            combatGuid = M.Osi.CombatGetGuidFor(uuid)
            if combatGuid then break end
        end
    end
    if combatGuid then
        for _, entity in ipairs(Ext.Entity.GetAllEntitiesWithComponent("ServerEnterRequest") or {}) do
            if entity.CombatState and entity.CombatState.MyGuid == combatGuid then
                return entity
            end
        end
    end
end

-- Add uuid to a specific combat via ServerEnterRequest, bypassing Osi.EnterCombat's create-or-merge ambiguity.
-- combatGuid optional; without it, joins the first combat entity (Brawl's primary tracked combat).
local function joinCombat(uuid, combatGuid)
    local entity = Ext.Entity.Get(uuid)
    if not entity then return false end
    if M.Osi.CanJoinCombat(uuid) ~= 1 then return false end
    local candidates = Ext.Entity.GetAllEntitiesWithComponent("ServerEnterRequest")
    if not candidates then return false end
    for _, ce in ipairs(candidates) do
        if ce.ServerEnterRequest and ce.ServerEnterRequest.EnterRequests then
            local match = combatGuid == nil or (ce.CombatState and ce.CombatState.MyGuid == combatGuid)
            if match then
                ce.ServerEnterRequest.EnterRequests[entity] = true
                return true
            end
        end
    end
    return false
end

local function hasStatus(entity, targetStatus)
    if entity and entity.StatusContainer and entity.StatusContainer.Statuses then
        for _, status in pairs(entity.StatusContainer.Statuses) do
            if status == targetStatus then
                return true
            end
        end
    end
    return false
end

local function hasPassive(entity, targetPassive)
    if entity and entity.PassiveContainer and entity.PassiveContainer.Passives then
        for _, passiveEntity in ipairs(entity.PassiveContainer.Passives) do
            if passiveEntity.Passive and passiveEntity.Passive.PassiveId == targetPassive then
                return true
            end
        end
    end
    return false
end

local function getAbility(entity, ability)
    if entity and entity.Stats and entity.Stats.Abilities and Constants.ABILITIES[ability] then
        return entity.Stats.Abilities[Constants.ABILITIES[ability]]
    end
end

local function getTierIndex(enemyTier)
    if enemyTier then
        for i, tier in ipairs(Constants.TOT_ENEMY_TIERS) do
            if enemyTier == tier then
                return i
            end
        end
    end
end

local function isConcentrating(uuid)
    local entity = Ext.Entity.Get(uuid)
    if entity then
        local concentration = entity.Concentration
        if concentration and concentration.SpellId and concentration.SpellId.OriginatorPrototype ~= "" then
            return true
        end
    end
    return false
end

local function isValidHostileTarget(uuid, targetUuid)
    if not M.Utils.isVisible(uuid, targetUuid) then
        return false
    elseif not M.Utils.isAliveAndCanFight(targetUuid) and not M.Utils.isDowned(targetUuid) then
        return false
    else
        local entity = Ext.Entity.Get(targetUuid)
        if entity then
            if M.Utils.hasStatus(entity, "SANCTUARY") then
                return false
            elseif M.Utils.hasStatus(entity, "INVULNERABLE") then
                return false
            elseif M.Utils.hasStatus(entity, "BANISHED") then
                return false
            end
        end
    end
    return true
end

local function isCombatHelper(uuid)
    if uuid == State.Session.CombatHelper then
        return true
    end
    for _, refreshers in pairs(State.Session.RefresherCombatHelper) do
        for _, refresherUuid in ipairs(refreshers) do
            if uuid == refresherUuid then
                return true
            end
        end
    end
    return false
end

local function isInCurrentCombat(uuid)
    local combatEntity = getCombatEntity()
    if not combatEntity or not combatEntity.CombatState then
        return false
    end
    local combatGuid = M.Osi.CombatGetGuidFor(uuid)
    return combatGuid ~= nil and combatGuid == combatEntity.CombatState.MyGuid
end

local function checkDivineIntervention(spellName, casterUuid)
    if spellName == "Shout_DivineIntervention_Healing" or spellName == "Shout_DivineIntervention_Healing_Improvement" then
        local areaRadius = Ext.Stats.Get(spellName).AreaRadius
        for uuid, _ in pairs(State.Session.Players) do
            if M.Osi.GetDistanceTo(uuid, casterUuid) <= areaRadius then
                removeNegativeStatuses(uuid)
            end
        end
    end
end

local function getSpellNameBySlot(uuid, slot)
    local entity = Ext.Entity.Get(uuid)
    -- NB: is this always index 6?
    if entity and entity.HotbarContainer and entity.HotbarContainer.Containers and entity.HotbarContainer.Containers.DefaultBarContainer then
        local customBar = entity.HotbarContainer.Containers.DefaultBarContainer[6]
        if not customBar then
            return nil
        end
        for _, element in ipairs(customBar.Elements) do
            if element.Slot == slot then
                if element.SpellId then
                    return element.SpellId.OriginatorPrototype
                else
                    return nil
                end
            end
        end
    end
end

-- thank u focus
---@return Guid
local function createUuid()
    return string.gsub("xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx", "[xy]", function (c)
        return string.format("%x", c == "x" and Ext.Math.Random(0, 0xf) or Ext.Math.Random(8, 0xb))
    end)
end

local function getCurrentRegion()
    local uuid = M.Osi.GetHostCharacter()
    if uuid then
        return M.Osi.GetRegion(uuid)
    end
end

-- Sweep every character in the host's region and set CanJoinCombat=1.  Can fix old save files made with prior Brawl versions that left
-- characters stuck at CanJoinCombat=0, which prevents them from being engaged.
local function repairCanJoinCombatInRegion()
    local region = M.Utils.getCurrentRegion()
    if not region then
        _P("repairCanJoinCombatInRegion: no current region")
        return 0
    end
    local count = 0
    for _, e in ipairs(Ext.Entity.GetAllEntitiesWithComponent("Uuid")) do
        if e and e.Uuid then
            local uuid = e.Uuid.EntityUuid
            if uuid and M.Osi.IsCharacter(uuid) == 1 and M.Osi.GetRegion(uuid) == region then
                Osi.SetCanJoinCombat(uuid, 1)
                count = count + 1
            end
        end
    end
    _P("repairCanJoinCombatInRegion: set CanJoinCombat=1 on", count, "characters in", region)
    return count
end

-- Force-reset every party member's CombatParticipant.InitiativeRoll to the "not yet rolled" sentinel (-100).
-- For salvaging old saves where stuck/garbage init values (-99 etc) are persisting across combats. Engine re-rolls on next combat.
local function resetPartyInitiatives()
    local count = 0
    for _, pm in pairs(Osi.DB_PartyMembers:Get(nil)) do
        local pmUuid = pm[1]
        if pmUuid then
            local entity = Ext.Entity.Get(pmUuid)
            if entity and entity.CombatParticipant then
                entity.CombatParticipant.InitiativeRoll = -100
                if entity.CombatParticipant.CombatHandle and entity.CombatParticipant.CombatHandle.CombatState and entity.CombatParticipant.CombatHandle.CombatState.Initiatives then
                    entity.CombatParticipant.CombatHandle.CombatState.Initiatives[entity] = -100
                    entity.CombatParticipant.CombatHandle:Replicate("CombatState")
                end
                entity:Replicate("CombatParticipant")
                count = count + 1
            end
        end
    end
    _P("resetPartyInitiatives: reset", count, "party member init rolls to -100")
    return count
end

local function getOriginatorPrototype(spellName, stats)
    if not stats or not stats.RootSpellID or stats.RootSpellID == "" then
        return spellName
    end
    return stats.RootSpellID
end

local function timeIt(fn, ...)
    local t0 = Ext.Utils.MonotonicTime()
    fn(...)
    return Ext.Utils.MonotonicTime() - t0
end

local function totalTime(fn, n, ...)
    local sum = 0
    for i = 1, n do
        sum = sum + timeIt(fn, ...)
    end
    return sum
end

local function averageTime(fn, n, ...)
    return totalTime(fn, n, ...) / n
end

local function noop() end

return {
    debugPrint = debugPrint,
    fileLog = fileLog,
    startDebugLog = startDebugLog,
    logTurnOrder = logTurnOrder,
    debugDump = debugDump,
    dumpAllEntityKeys = dumpAllEntityKeys,
    dumpInventory = dumpInventory,
    getEquipmentInventory = getEquipmentInventory,
    getEquippedMeleeWeapon = getEquippedMeleeWeapon,
    getEquippedRangedWeapon = getEquippedRangedWeapon,
    getMeleeWeaponRange = getMeleeWeaponRange,
    getRangedWeaponRange = getRangedWeaponRange,
    getInitiativeDie = getInitiativeDie,
    dumpEntityToFile = dumpEntityToFile,
    checkNearby = checkNearby,
    getDisplayName = getDisplayName,
    isDowned = isDowned,
    isAliveAndCanFight = isAliveAndCanFight,
    isPlayerOrAlly = isPlayerOrAlly,
    isPugnacious = isPugnacious,
    isHostileObject = isHostileObject,
    hasHostileObject = hasHostileObject,
    peerToUserId = peerToUserId,
    userToPeerId = userToPeerId,
    getDifficulty = getDifficulty,
    split = split,
    convertSpellRangeToNumber = convertSpellRangeToNumber,
    getSpellRange = getSpellRange,
    isZoneSpell = isZoneSpell,
    isProjectileSpell = isProjectileSpell,
    isVisible = isVisible,
    isHealerArchetype = isHealerArchetype,
    isMeleeArchetype = isMeleeArchetype,
    getNearby = getNearby,
    isOnSameLevel = isOnSameLevel,
    getForwardVector = getForwardVector,
    getPointInFrontOf = getPointInFrontOf,
    clearOsirisQueue = clearOsirisQueue,
    isToT = isToT,
    isBlinded = isBlinded,
    isSilenced = isSilenced,
    hasBeneficialStatus = hasBeneficialStatus,
    remove = remove,
    changeHagHairStat = changeHagHairStat,
    createDummyObject = createDummyObject,
    showNotification = showNotification,
    applyAttackMoveTargetVfx = applyAttackMoveTargetVfx,
    applyOnMeTargetVfx = applyOnMeTargetVfx,
    isPlayerTurnEnded = isPlayerTurnEnded,
    getTrackingDistance = getTrackingDistance,
    canAct = canAct,
    canMove = canMove,
    hasLoseControlStatus = hasLoseControlStatus,
    isHostileTarget = isHostileTarget,
    getEnemyFactions = getEnemyFactions,
    getNarrativeCombatLabel = getNarrativeCombatLabel,
    getCombatEntity = getCombatEntity,
    joinCombat = joinCombat,
    hasStatus = hasStatus,
    hasPassive = hasPassive,
    getAbility = getAbility,
    getTierIndex = getTierIndex,
    isConcentrating = isConcentrating,
    isValidHostileTarget = isValidHostileTarget,
    isCombatHelper = isCombatHelper,
    isInCurrentCombat = isInCurrentCombat,
    checkDivineIntervention = checkDivineIntervention,
    getSpellNameBySlot = getSpellNameBySlot,
    getCurrentRegion = getCurrentRegion,
    repairCanJoinCombatInRegion = repairCanJoinCombatInRegion,
    resetPartyInitiatives = resetPartyInitiatives,
    createUuid = createUuid,
    isCounterspell = isCounterspell,
    removeNegativeStatuses = removeNegativeStatuses,
    getEnemyTier = getEnemyTier,
    isExcludedEnemyTier = isExcludedEnemyTier,
    isActiveCombatTurn = isActiveCombatTurn,
    getOriginatorPrototype = getOriginatorPrototype,
    contains = contains,
    startsWith = startsWith,
    averageTime = averageTime,
    totalTime = totalTime,
    getPersistentModVars = getPersistentModVars,
    noop = noop,
}
