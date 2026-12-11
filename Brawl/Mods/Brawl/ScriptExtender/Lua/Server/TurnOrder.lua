local debugPrint = Utils.debugPrint
local debugDump = Utils.debugDump

local function getInitiativeRoll(uuid)
    local entity = Ext.Entity.Get(uuid)
    if entity and entity.CombatParticipant then
        return entity.CombatParticipant.InitiativeRoll
    end
end

local function calculateMeanInitiativeRoll()
    local totalInitiativeRoll = 0
    local numInitiativeRolls = 0
    for uuid, _ in pairs(State.Session.Players) do
        if Utils.isAliveAndCanFight(uuid) then
            local entity = Ext.Entity.Get(uuid)
            if entity and entity.CombatParticipant and entity.CombatParticipant.InitiativeRoll and entity.CombatParticipant.InitiativeRoll > 0 then
                totalInitiativeRoll = totalInitiativeRoll + entity.CombatParticipant.InitiativeRoll
                numInitiativeRolls = numInitiativeRolls + 1
            end
        end
    end
    if numInitiativeRolls == 0 then
        return nil
    end
    return math.floor(totalInitiativeRoll/numInitiativeRolls + 0.5)
end

-- Highest InitiativeRoll among non-player, non-helper combat participants.
-- Used to keep party initiative just-above-enemy without arbitrary inflation.
local function calculateMaxEnemyInitiativeRoll()
    local maxRoll
    for uuid, _ in pairs(M.Roster.getBrawlers()) do
        if not State.Session.Players[uuid] and not M.Utils.isCombatHelper(uuid) then
            local roll = getInitiativeRoll(uuid)
            if roll and (not maxRoll or roll > maxRoll) then
                maxRoll = roll
            end
        end
    end
    return maxRoll
end

local function calculateActionInterval(initiative)
    if not initiative then
        return math.floor(1000*State.Settings.ActionInterval + 0.5)
    end
    local r = Constants.ACTION_INTERVAL_RESCALING
    local scale = 1 + r - 4*r*initiative/(2*math.abs(initiative) + M.Utils.getInitiativeDie() + 1)
    return math.max(Constants.MINIMUM_ACTION_INTERVAL, math.floor(1000*State.Settings.ActionInterval*scale + 0.5))
end

local function setInitiativeRoll(uuid, roll)
    local entity = Ext.Entity.Get(uuid)
    if entity.CombatParticipant and entity.CombatParticipant.InitiativeRoll then
        local oldRoll = entity.CombatParticipant.InitiativeRoll
        if oldRoll == roll then
            return
        end
        if Constants.DEBUG_LOGGING then
            debugPrint(string.format("[setInitiativeRoll] %s %d -> %d", M.Utils.getDisplayName(uuid) or uuid, oldRoll, roll))
        end
        entity.CombatParticipant.InitiativeRoll = roll
        if entity.CombatParticipant.CombatHandle and entity.CombatParticipant.CombatHandle.CombatState and entity.CombatParticipant.CombatHandle.CombatState.Initiatives then
            entity.CombatParticipant.CombatHandle.CombatState.Initiatives[entity] = roll
            entity.CombatParticipant.CombatHandle:Replicate("CombatState")
        end
        entity:Replicate("CombatParticipant")
    end
end

local function setPartyInitiativeRollToMean()
    if State.Session.MeanInitiativeRoll then
        return
    end
    debugPrint("setting party init roll to mean...")
    local mean = calculateMeanInitiativeRoll()
    if mean then
        State.Session.MeanInitiativeRoll = mean
    end
end

-- -100 = engine "not yet rolled" / dead. -99 = bugged value
local function isValidInitRoll(roll)
    return roll ~= nil and roll ~= -100 and roll ~= -99
end

local function getNaturalInitiativeCache()
    local modVars = Ext.Vars.GetModVariables(ModuleUUID)
    modVars.NaturalInitiative = modVars.NaturalInitiative or {}
    return modVars.NaturalInitiative
end

local function cacheNaturalInitiativeIfMissing(uuid)
    local cache = getNaturalInitiativeCache()
    if cache[uuid] then return end
    local roll = getInitiativeRoll(uuid)
    if isValidInitRoll(roll) then
        cache[uuid] = roll
        -- GetModVariables hands back a copy, so it has to be put back to stick
        Ext.Vars.GetModVariables(ModuleUUID).NaturalInitiative = cache
    end
end

local function restoreNaturalInitiative()
    for uuid, roll in pairs(getNaturalInitiativeCache()) do
        if isValidInitRoll(roll) and Utils.isAliveAndCanFight(uuid) then
            setInitiativeRoll(uuid, roll)
        end
    end
end

local function clearNaturalInitiativeFor(uuid)
    local cache = getNaturalInitiativeCache()
    if cache[uuid] ~= nil then
        cache[uuid] = nil
        Ext.Vars.GetModVariables(ModuleUUID).NaturalInitiative = cache
    end
end

local function clearAllNaturalInitiative()
    local modVars = Ext.Vars.GetModVariables(ModuleUUID)
    modVars.NaturalInitiative = nil
end

-- Captures pre-mutate values into the natural-init cache before forcing the mean
local function equalizePartyInitiative()
    if not State.Session.MeanInitiativeRoll then
        return
    end
    for uuid, _ in pairs(State.Session.Players) do
        if Utils.isAliveAndCanFight(uuid) then
            cacheNaturalInitiativeIfMissing(uuid)
            setInitiativeRoll(uuid, State.Session.MeanInitiativeRoll)
        end
    end
end

local function bumpNpcInitiativeRoll(uuid)
    local initiativeRoll = getInitiativeRoll(uuid)
    if initiativeRoll then
        cacheNaturalInitiativeIfMissing(uuid)
        local bumpedInitiativeRoll = math.random() > 0.5 and initiativeRoll + 1 or initiativeRoll - 1
        debugPrint(M.Utils.getDisplayName(uuid), "might split group, bumping roll", initiativeRoll, "->", bumpedInitiativeRoll)
        setInitiativeRoll(uuid, bumpedInitiativeRoll)
    end
end

local function bumpNpcInitiativeRolls()
    if State.Session.MeanInitiativeRoll then
        for uuid, _ in pairs(M.Roster.getBrawlers()) do
            if not State.Session.Players[uuid] and not M.Utils.isCombatHelper(uuid) and getInitiativeRoll(uuid) == State.Session.MeanInitiativeRoll then
                bumpNpcInitiativeRoll(uuid)
            end
        end
    end
end

local function setPlayersSwarmGroup(swarmGroupLabel)
    debugPrint("setPlayersSwarmGroup", swarmGroupLabel)
    if State.Session.Players then
        for uuid, _ in pairs(State.Session.Players) do
            Osi.RequestSetSwarmGroup(uuid, swarmGroupLabel or "PLAYER_SWARM_GROUP")
        end
    end
end

local function showAllInitiativeRolls()
    for uuid, _ in pairs(M.Roster.getBrawlers()) do
        print(M.Utils.getDisplayName(uuid), getInitiativeRoll(uuid))
    end
end

local function getCurrentCombatRound()
    local combatEntity = Utils.getCombatEntity()
    if combatEntity and combatEntity.TurnOrder and combatEntity.TurnOrder[Constants.TURN_ROUND] then
        return combatEntity.TurnOrder[Constants.TURN_ROUND]
    end
end

local function formatGroupStr(i, group)
    local groupStr = tostring(i) .. " init=" .. tostring(group.Initiative) .. " IsPlayer=" .. tostring(group.IsPlayer) .. " Round=" .. tostring(group.Round) .. " Team=" .. tostring(group.Team)
    if group.Members and #group.Members > 0 then
        for j, member in ipairs(group.Members) do
            if member.Entity and member.Entity.Uuid and member.Entity.Uuid.EntityUuid then
                groupStr = groupStr .. (j == 1 and " " or " +") .. " " .. M.Utils.getDisplayName(member.Entity.Uuid.EntityUuid)
            else
                groupStr = groupStr .. " [nil-entity]"
            end
        end
    else
        groupStr = groupStr .. " [empty]"
    end
    if not group.IsPlayer then
        -- thank u hippo
        groupStr = string.format("\x1b[38;2;%d;%d;%dm%s\x1b[0m", 110, 150, 90, groupStr)
    end
    return groupStr
end

local function showTurnOrderGroups()
    local combatEntity = Utils.getCombatEntity()
    if combatEntity and combatEntity.TurnOrder and combatEntity.TurnOrder[Constants.TURN_GROUPS] then
        print("currentCombatRound =", getCurrentCombatRound())
        for i, group in ipairs(combatEntity.TurnOrder[Constants.TURN_GROUPS]) do
            print(formatGroupStr(i, group))
        end
    end
end

local function showTurnOrderGroups2()
    local combatEntity = Utils.getCombatEntity()
    if combatEntity and combatEntity.TurnOrder and combatEntity.TurnOrder[Constants.TURN_NEXT_GROUPS] then
        print("currentCombatRound =", getCurrentCombatRound())
        for i, group in ipairs(combatEntity.TurnOrder[Constants.TURN_NEXT_GROUPS]) do
            print(formatGroupStr(i, group))
        end
    end
end

-- thank u hippo
local function spawnCombatHelper(combatGuid, isRefreshOnly)
    if not State.Session.CombatHelper or isRefreshOnly then
        debugPrint("Spawn combat helper", combatGuid, isRefreshOnly)
        local playerUuid = Osi.CombatGetInvolvedPlayer(combatGuid, 1) or M.Osi.GetHostCharacter()
        local x, y, z = Osi.GetPosition(playerUuid)
        local combatHelper = Osi.CreateAt(Constants.COMBAT_HELPER.templateId, x, y, z, 0, 1, "")
        if not combatHelper then
            error("couldn't create combat helper")
            return
        end
        Osi.SetTag(combatHelper, "9787450d-f34d-43bd-be88-d2bac00bb8ee") -- AI_UNPREFERRED_TARGET
        Osi.SetFaction(combatHelper, Constants.COMBAT_HELPER.faction)
        if not isRefreshOnly then
            State.Session.CombatHelper = combatHelper
        end
        Ext.Loca.UpdateTranslatedString(Constants.COMBAT_HELPER.handle, "Combat Helper")
        Osi.SetHostileAndEnterCombat(Constants.COMBAT_HELPER.faction, Osi.GetFaction(playerUuid), combatHelper, playerUuid)
        local narrativeCombatLabel = Utils.getNarrativeCombatLabel(combatGuid)
        if narrativeCombatLabel then
            Osi.PROC_GLO_NarrativeCombat_JoinCombat(narrativeCombatLabel, combatHelper)
        end
        return combatHelper
    end
end

local function getNewInitiativeRolls(groups)
    local newInitiativeRolls = {}
    for i, info in ipairs(groups) do
        if info.Members and info.Members[1] and info.Members[1].Entity then
            -- Sparse indexing: skipped groups stay nil at their original index so
            -- callers can detect-and-skip without losing alignment with `groups`.
            newInitiativeRolls[i] = getInitiativeRoll(info.Members[1].Entity.Uuid.EntityUuid)
        end
    end
    return newInitiativeRolls
end

local function reorderByInitiativeRoll(doNotReplicate)
    local combatEntity = Utils.getCombatEntity()
    if combatEntity and combatEntity.TurnOrder and combatEntity.TurnOrder[Constants.TURN_GROUPS] then
        local turnOrder = combatEntity.TurnOrder
        local groups = turnOrder[Constants.TURN_GROUPS]
        Utils.logTurnOrder("reorder before", combatEntity)
        local newInitiativeRolls = getNewInitiativeRolls(groups)
        local reorderedGroups = {}
        -- keep every group, even the empty ones the game leaves behind when it merges tied groups.
        -- the turn indices point into this list by position, dropping one sends them past the end (crash)
        for i = 1, #groups do
            local group = groups[i]
            local members = {}
            for _, member in ipairs(group.Members) do
                table.insert(members, {Entity = member.Entity, Initiative = member.Initiative})
            end
            table.insert(reorderedGroups, {
                Initiative = newInitiativeRolls[i] or group.Initiative,
                IsPlayer = group.IsPlayer,
                Round = group.Round,
                Team = group.Team,
                Members = members,
                oldIndex = i - 1,
            })
        end
        table.sort(reorderedGroups, function (a, b)
            if a.Initiative == b.Initiative then
                return a.oldIndex < b.oldIndex
            end
            return a.Initiative > b.Initiative
        end)
        local newIndex = {}
        for i, group in ipairs(reorderedGroups) do
            newIndex[group.oldIndex] = i - 1
            group.oldIndex = nil
        end
        -- whoever hasn't gone yet this round still hasn't, just at their new slot
        local indexField = Constants.TURN_GROUPS == "CurrentGroups" and "CurrentTurnOrder" or "TurnOrderIndices"
        local remaining = {}
        for _, idx in ipairs(turnOrder[indexField]) do
            if newIndex[idx] then
                table.insert(remaining, newIndex[idx])
            end
        end
        table.sort(remaining)
        turnOrder[Constants.TURN_GROUPS] = reorderedGroups
        turnOrder[indexField] = remaining
        Utils.logTurnOrder("reorder after", combatEntity)
        if not doNotReplicate then
            combatEntity:Replicate("TurnOrder")
        end
        -- showAllInitiativeRolls()
        -- showTurnOrderGroups()
    end
end

-- Bump party initiative just above the highest enemy roll.  Every char marked isControllingDirectly (any user's selection) gets target+1, all other
-- party chars get target.  The flat assignment is critical: when control moves, the previously-controlled char must actually drop from target+1 back
-- to target, otherwise old + new sit tied at target+1 with no clear "first" for the engine.  Multiple users tied at target+1 is fine in MP since
-- each user's GainedControl is a separate per-user event and users can't select each other's characters anyway.
local function bumpInitiativeRolls(intendedSet)
    local maxEnemy = calculateMaxEnemyInitiativeRoll()
    if not maxEnemy then
        debugPrint("[bumpInitiativeRolls] skipped (no enemy init found)")
        return
    end
    -- Skip if maxEnemy is a known sentinel (-100, -99, -20); bumping would propagate garbage to the party.
    if not isValidInitRoll(maxEnemy) then
        debugPrint("[bumpInitiativeRolls] skipped, maxEnemy is sentinel", maxEnemy)
        return
    end
    local target = maxEnemy + 1
    if Constants.DEBUG_LOGGING then
        local controllingNames = {}
        for uuid, player in pairs(State.Session.Players) do
            if player.isControllingDirectly then
                table.insert(controllingNames, M.Utils.getDisplayName(uuid) or uuid)
            end
        end
        debugPrint(string.format("[bumpInitiativeRolls] maxEnemy=%d target=%d (controlling=%s, intendedSet=%s)",
            maxEnemy, target,
            #controllingNames > 0 and table.concat(controllingNames, ",") or "<none>",
            intendedSet and "explicit" or "nil"))
    end
    for uuid, player in pairs(State.Session.Players) do
        local controlled = player.isControllingDirectly or (intendedSet and intendedSet[uuid])
        if controlled then
            setInitiativeRoll(uuid, target + 1)
        else
            setInitiativeRoll(uuid, target)
        end
    end
end

local function bumpDirectlyControlledInitiativeRolls()
    debugPrint("bumpDirectlyControlledInitiativeRolls")
    bumpInitiativeRolls(nil)
end

-- Use this when we know the intended controlled char (e.g. pre-emptively at FTB entry) but the engine hasn't yet fired GainedControl to flip
-- our state flags.  Accepts either a single uuid string or a set table of {[uuid]=true} (preferred for MP where multiple users have intended chars).
local function bumpInitiativeRollsFor(intended)
    if type(intended) == "string" then
        bumpInitiativeRolls({[intended] = true})
    else
        bumpInitiativeRolls(intended)
    end
end

-- if a player is assigned 2+ characters, re-order them in the topbar so that the currently controlled one is first,
-- so the re-selection on round start doesn't jerk the screen around
-- (then reorder every time GainedControl happens)
-- split into single-member groups
local function reorderPlayersByControl(reorderedGroups, group, isDirectlyControlled)
    for _, member in ipairs(group.Members) do
        if member.Entity and member.Entity and member.Entity.Uuid then
            local uuid = member.Entity.Uuid.EntityUuid
            if uuid and State.isPlayerControllingDirectly(uuid) == isDirectlyControlled then
                local initiative = getInitiativeRoll(uuid)
                table.insert(reorderedGroups, {
                    Initiative = initiative,
                    IsPlayer = group.IsPlayer,
                    Round = group.Round,
                    Team = group.Team,
                    Members = {{Entity = member.Entity, Initiative = initiative}},
                })
            end
        end
    end
end

local function stopListeners(combatGuid)
    if State.Session.TurnOrderListener[combatGuid] then
        Ext.Entity.Unsubscribe(State.Session.TurnOrderListener[combatGuid])
        State.Session.TurnOrderListener[combatGuid] = nil
    end
    if State.Session.BoostChangedEventListener[combatGuid] then
        Ext.Entity.Unsubscribe(State.Session.BoostChangedEventListener[combatGuid])
        State.Session.BoostChangedEventListener[combatGuid] = nil
    end
    if State.Session.RefresherCombatHelper[combatGuid] then
        for _, refresherUuid in ipairs(State.Session.RefresherCombatHelper[combatGuid]) do
            Utils.remove(refresherUuid)
        end
        State.Session.RefresherCombatHelper[combatGuid] = nil
    end
end

local function isInGroup(group, uuid)
    if group.Members then
        for _, member in ipairs(group.Members) do
            if member.Entity and member.Entity.Uuid and member.Entity.Uuid.EntityUuid == uuid then
                return true
            end
        end
    end
end

local function setTurnActive(uuid)
    local combatEntity = Utils.getCombatEntity()
    if combatEntity and combatEntity.TurnOrder and combatEntity.TurnOrder[Constants.TURN_GROUPS] then
        local groupSpecial = nil
        local groupsPlayers = {}
        local groupsEnemies = {}
        for _, group in ipairs(combatEntity.TurnOrder[Constants.TURN_GROUPS]) do
            if isInGroup(group, uuid) then
                groupSpecial = group
            else
                if group.IsPlayer then
                    reorderPlayersByControl(groupsPlayers, group, true)
                    reorderPlayersByControl(groupsPlayers, group, false)
                else
                    table.insert(groupsEnemies, group)
                end
            end
        end
        if groupSpecial then
            Utils.logTurnOrder("setTurnActive before", combatEntity)
            combatEntity.TurnOrder[Constants.TURN_GROUPS][1] = groupSpecial
            local numPlayerGroups = #groupsPlayers
            for i = 1, numPlayerGroups do
                combatEntity.TurnOrder[Constants.TURN_GROUPS][1 + i] = groupsPlayers[i]
            end
            for i = 1, #groupsEnemies do
                combatEntity.TurnOrder[Constants.TURN_GROUPS][1 + i + numPlayerGroups] = groupsEnemies[i]
            end
            Utils.logTurnOrder("setTurnActive after", combatEntity)
            combatEntity:Replicate("TurnOrder")
        end
    end
end

-- Rebuild TurnOrder[Constants.TURN_GROUPS] from Session.Players (controlled first), splitting the consolidated party group into single-member groups so the controlled
-- character occupies the first slot. Existing enemy groups are preserved verbatim after the player block.  After the Replicate, a refresher combat
-- helper is spawned so the topbar re-sorts.
local function setPlayerTurnsActive()
    local combatEntity = Utils.getCombatEntity()
    if not (combatEntity and combatEntity.TurnOrder and combatEntity.TurnOrder[Constants.TURN_GROUPS]) then
        return
    end
    local round, team
    for _, group in ipairs(combatEntity.TurnOrder[Constants.TURN_GROUPS]) do
        if group.IsPlayer then
            round = group.Round
            team = group.Team
            break
        end
    end
    -- Collect all directly-controlled chars (in MP each user has their own).
    local controlledSet = {}
    local controlledList = {}
    for uuid, player in pairs(State.Session.Players) do
        if player.isControllingDirectly then
            controlledSet[uuid] = true
            table.insert(controlledList, uuid)
        end
    end
    -- Fallback: at round turnover the engine transiently deselects the controlled character (ClientControl component removed), so no player
    -- has isControllingDirectly=true when we run.  Use the cached last-known controlled uuids (per-user) so the player ordering still puts
    -- the right chars first.
    if #controlledList == 0 and State.Session.LastControlledUuid then
        for _, cachedUuid in pairs(State.Session.LastControlledUuid) do
            if State.Session.Players[cachedUuid] and not controlledSet[cachedUuid] then
                controlledSet[cachedUuid] = true
                table.insert(controlledList, cachedUuid)
            end
        end
    end
    local otherUuids = {}
    for uuid, _ in pairs(State.Session.Players) do
        if not controlledSet[uuid] then
            table.insert(otherUuids, uuid)
        end
    end
    local groupsPlayers = {}
    local function addGroup(uuid)
        local entity = Ext.Entity.Get(uuid)
        if entity then
            local initiative = getInitiativeRoll(uuid)
            table.insert(groupsPlayers, {
                Initiative = initiative,
                IsPlayer = true,
                Round = round,
                Team = team,
                Members = {{Entity = entity, Initiative = initiative}},
            })
        end
    end
    for _, uuid in ipairs(controlledList) do
        addGroup(uuid)
    end
    for _, uuid in ipairs(otherUuids) do
        addGroup(uuid)
    end
    -- Whole-table assignment: replaces Groups with EXACTLY the player single-member groups, no enemies, no duplicate ghost entries.
    -- (Per-index writes leave behind duplicate-player ghosts in the slots originally held by enemies - see prior memory.)
    Utils.logTurnOrder("setPlayerTurnsActive before", combatEntity)
    combatEntity.TurnOrder[Constants.TURN_GROUPS] = groupsPlayers
    Utils.logTurnOrder("setPlayerTurnsActive after", combatEntity)
    local uuid = combatEntity.CombatState.MyGuid
    if State.Session.TurnOrderListener[uuid] then
        Ext.Entity.Unsubscribe(State.Session.TurnOrderListener[uuid])
        State.Session.TurnOrderListener[uuid] = nil
    end
    State.Session.TurnOrderListener[uuid] = Ext.Entity.Subscribe("TurnOrder", function (entity, _, _)
        if entity and entity.CombatState and entity.CombatState.MyGuid then
            Ext.Entity.Unsubscribe(State.Session.TurnOrderListener[uuid])
            State.Session.TurnOrderListener[uuid] = nil
            local refresher = spawnCombatHelper(uuid, true)
            if refresher then
                local refreshers = State.Session.RefresherCombatHelper[uuid] or {}
                State.Session.RefresherCombatHelper[uuid] = refreshers
                local old = {table.unpack(refreshers)}
                table.insert(refreshers, refresher)
                -- the old ones already did their job, and every one left around ends up in the save.
                -- give the engine a moment to re-sort with the new one first
                Ext.Timer.WaitFor(1000, function ()
                    local list = State.Session.RefresherCombatHelper[uuid]
                    if not list then return end
                    for _, oldUuid in ipairs(old) do
                        for i = #list, 1, -1 do
                            if list[i] == oldUuid then
                                Utils.remove(oldUuid)
                                table.remove(list, i)
                            end
                        end
                    end
                end)
            end
        end
    end, combatEntity)
    combatEntity:Replicate("TurnOrder")
end

-- Helpers are real CreateAt characters, so any that existed when the game saved come back on load and
-- nothing tracks them anymore. Delete the untracked ones. If we have no combat helper and one of them is
-- still fighting (saved mid-combat), adopt it instead of making the fight spawn another.
local function sweepHelpers()
    local templateId = Constants.COMBAT_HELPER.templateId
    local keep = {}
    if State.Session.CombatHelper then
        keep[State.Session.CombatHelper] = true
    end
    local totHelper = State.getToTCombatHelper()
    if totHelper then
        keep[string.sub(totHelper, -36)] = true
    end
    for _, refreshers in pairs(State.Session.RefresherCombatHelper) do
        for _, refresherUuid in ipairs(refreshers) do
            keep[refresherUuid] = true
        end
    end
    -- The helper template is an item (the Netherbrain orb), so they never showed up in a character scan and
    -- a fight saved mid-brawl stayed in combat forever. Ours carry the unpreferred-target tag; the real orbs
    -- in the Netherbrain fight are left alone.
    local function stillFighting(uuid)
        local combatGuid = Osi.CombatGetGuidFor(uuid)
        local host = Osi.GetHostCharacter()
        for _, row in ipairs(combatGuid and Osi.DB_Is_InCombat:Get(nil, combatGuid) or {}) do
            local other = string.sub(row[1], -36)
            if other ~= uuid and Osi.IsCharacter(other) == 1 and Osi.IsDead(other) == 0 and Osi.IsEnemy(host, other) == 1 then
                return true
            end
        end
        return false
    end
    local removed = 0
    for _, component in ipairs({"ServerItem", "ServerCharacter"}) do
        for _, entity in ipairs(Ext.Entity.GetAllEntitiesWithComponent(component) or {}) do
            local ot = entity.OriginalTemplate and entity.OriginalTemplate.OriginalTemplate
            local uuid = ot == templateId and entity.Uuid and entity.Uuid.EntityUuid
            local level = uuid and entity.Level and entity.Level.LevelName or ""
            if uuid and not keep[uuid] and level:sub(1, 4) ~= "END_" and Osi.IsTagged(uuid, Constants.AI_UNPREFERRED_TARGET) == 1 then
                if not State.Session.CombatHelper and entity.IsInCombat and stillFighting(uuid) then
                    State.Session.CombatHelper = uuid
                else
                    Utils.remove(uuid)
                    removed = removed + 1
                end
            end
        end
    end
    if removed > 0 then
        debugPrint("sweepHelpers removed", removed)
    end
end

local function dumpTurnOrderState(label)
    print("[ROUND_DEBUG] ===== " .. tostring(label) .. " =====")
    print("[ROUND_DEBUG] currentCombatRound =", getCurrentCombatRound())
    local combatEntity = Utils.getCombatEntity()
    if not combatEntity or not combatEntity.TurnOrder then
        print("[ROUND_DEBUG] no combat entity / no TurnOrder")
        return
    end
    if combatEntity.TurnOrder[Constants.TURN_GROUPS] then
        print("[ROUND_DEBUG] -- Groups --")
        for i, group in ipairs(combatEntity.TurnOrder[Constants.TURN_GROUPS]) do
            print("[ROUND_DEBUG] " .. formatGroupStr(i, group))
        end
    end
    if combatEntity.TurnOrder[Constants.TURN_NEXT_GROUPS] then
        print("[ROUND_DEBUG] -- Groups2 --")
        for i, group in ipairs(combatEntity.TurnOrder[Constants.TURN_NEXT_GROUPS]) do
            print("[ROUND_DEBUG] " .. formatGroupStr(i, group))
        end
    end
    -- Per-brawler TurnBased state. Helps identify which fields differ between entities that get TurnStarted vs those that don't.
    print("[ROUND_DEBUG] -- TurnBased per brawler --")
    for uuid, _ in pairs(M.Roster.getBrawlers()) do
        local entity = Ext.Entity.Get(uuid)
        local tb = entity and entity.TurnBased
        if tb then
            print("[ROUND_DEBUG]",
                M.Utils.getDisplayName(uuid), uuid,
                "isPlayer=" .. tostring(M.Osi.IsPartyMember(uuid, 1) == 1),
                "IsActive=" .. tostring(tb.IsActiveCombatTurn),
                "HadTurn=" .. tostring(tb.HadTurnInCombat),
                "Acted=" .. tostring(tb.ActedThisRoundInCombat),
                "ActionsCompleted=" .. tostring(tb.TurnActionsCompleted),
                "RequestedEnd=" .. tostring(tb.RequestedEndTurn),
                "CanAct=" .. tostring(tb.CanActInCombat),
                "Team=" .. tostring(tb.CombatTeam))
        else
            print("[ROUND_DEBUG]", M.Utils.getDisplayName(uuid), uuid, "NO TurnBased")
        end
    end
end

return {
    getInitiativeRoll = getInitiativeRoll,
    calculateActionInterval = calculateActionInterval,
    setInitiativeRoll = setInitiativeRoll,
    setPartyInitiativeRollToMean = setPartyInitiativeRollToMean,
    restoreNaturalInitiative = restoreNaturalInitiative,
    clearNaturalInitiativeFor = clearNaturalInitiativeFor,
    clearAllNaturalInitiative = clearAllNaturalInitiative,
    equalizePartyInitiative = equalizePartyInitiative,
    bumpNpcInitiativeRolls = bumpNpcInitiativeRolls,
    setPlayersSwarmGroup = setPlayersSwarmGroup,
    showAllInitiativeRolls = showAllInitiativeRolls,
    showTurnOrderGroups = showTurnOrderGroups,
    showTurnOrderGroups2 = showTurnOrderGroups2,
    getCurrentCombatRound = getCurrentCombatRound,
    spawnCombatHelper = spawnCombatHelper,
    reorderByInitiativeRoll = reorderByInitiativeRoll,
    bumpDirectlyControlledInitiativeRolls = bumpDirectlyControlledInitiativeRolls,
    bumpInitiativeRolls = bumpInitiativeRolls,
    bumpInitiativeRollsFor = bumpInitiativeRollsFor,
    stopListeners = stopListeners,
    setTurnActive = setTurnActive,
    setPlayerTurnsActive = setPlayerTurnsActive,
    sweepHelpers = sweepHelpers,
    dumpTurnOrderState = dumpTurnOrderState,
}
