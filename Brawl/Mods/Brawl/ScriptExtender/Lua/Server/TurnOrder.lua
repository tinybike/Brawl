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
            print("[Brawl] couldn't create combat helper", combatGuid)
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

local se33 = Constants.TURN_GROUPS == "CurrentGroups"
local TURN_INDEXES = se33 and "CurrentTurnOrder" or "TurnOrderIndices"
local TURN_NEXT_INDEXES = se33 and "NextRoundTurnOrder" or "TurnOrderIndices2"

local function getMemberUuid(member)
    return member.Entity and member.Entity.Uuid and member.Entity.Uuid.EntityUuid
end

-- every helper that ever joined leaves an empty group behind (hundreds by round 300), and items that got hit
-- by a spell get their own groups and turns. only characters and our helpers are worth a slot
local function isRealGroup(group)
    for _, member in ipairs(group.Members) do
        local uuid = getMemberUuid(member)
        if uuid and (M.Osi.IsCharacter(uuid) == 1 or M.Utils.isCombatHelper(uuid) or State.isToTCombatHelper(uuid)) then
            return true
        end
    end
    return false
end

local function copyGroup(group, oldIndex, initiative)
    local members = {}
    for _, member in ipairs(group.Members) do
        table.insert(members, {Entity = member.Entity, Initiative = member.Initiative})
    end
    return {
        Initiative = initiative or group.Initiative,
        IsPlayer = group.IsPlayer,
        Round = group.Round,
        Team = group.Team,
        Members = members,
        oldIndex = oldIndex,
    }
end

-- the index lists point into the groups by position. any time the groups get rewritten the indexes have to
-- move with them: left alone they point past the end, the round ends on the spot and the counter spins.
-- groups carry the 0-based oldIndex they came from, a split group can map one old index to several new ones
local function remapIndexes(indexes, groups)
    local moved = {}
    for i, group in ipairs(groups) do
        if group.oldIndex then
            moved[group.oldIndex] = moved[group.oldIndex] or {}
            table.insert(moved[group.oldIndex], i - 1)
            group.oldIndex = nil
        end
    end
    local seen, remapped = {}, {}
    for _, idx in ipairs(indexes) do
        for _, newIdx in ipairs(moved[idx] or {}) do
            if not seen[newIdx] then
                seen[newIdx] = true
                table.insert(remapped, newIdx)
            end
        end
    end
    table.sort(remapped)
    return remapped
end

local function pruneNextRound(turnOrder)
    local groups = turnOrder[Constants.TURN_NEXT_GROUPS]
    if not groups then
        return
    end
    local kept = {}
    for i = 1, #groups do
        if isRealGroup(groups[i]) then
            table.insert(kept, copyGroup(groups[i], i - 1))
        end
    end
    if #kept < #groups then
        local indexes = remapIndexes(turnOrder[TURN_NEXT_INDEXES], kept)
        turnOrder[Constants.TURN_NEXT_GROUPS] = kept
        turnOrder[TURN_NEXT_INDEXES] = indexes
    end
end

local function rewriteGroups(sortByInitiative, doNotReplicate)
    local combatEntity = Utils.getCombatEntity()
    if not (combatEntity and combatEntity.TurnOrder and combatEntity.TurnOrder[Constants.TURN_GROUPS]) then
        return
    end
    local turnOrder = combatEntity.TurnOrder
    local groups = turnOrder[Constants.TURN_GROUPS]
    Utils.logTurnOrder("reorder before", combatEntity)
    local newInitiativeRolls = sortByInitiative and getNewInitiativeRolls(groups) or {}
    local rewritten = {}
    for i = 1, #groups do
        if isRealGroup(groups[i]) then
            table.insert(rewritten, copyGroup(groups[i], i - 1, newInitiativeRolls[i]))
        end
    end
    if sortByInitiative then
        table.sort(rewritten, function (a, b)
            if a.Initiative == b.Initiative then
                return a.oldIndex < b.oldIndex
            end
            return a.Initiative > b.Initiative
        end)
    end
    if sortByInitiative or #rewritten < #groups then
        -- whoever hasn't gone yet this round still hasn't, just at their new slot
        local indexes = remapIndexes(turnOrder[TURN_INDEXES], rewritten)
        turnOrder[Constants.TURN_GROUPS] = rewritten
        turnOrder[TURN_INDEXES] = indexes
    end
    pruneNextRound(turnOrder)
    Utils.logTurnOrder("reorder after", combatEntity)
    if not doNotReplicate then
        combatEntity:Replicate("TurnOrder")
    end
end

local function reorderByInitiativeRoll(doNotReplicate)
    rewriteGroups(true, doNotReplicate)
end

local function pruneGroups(doNotReplicate)
    rewriteGroups(false, doNotReplicate)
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
local function reorderPlayersByControl(reorderedGroups, group, oldIndex, isDirectlyControlled)
    for _, member in ipairs(group.Members) do
        local uuid = getMemberUuid(member)
        if uuid and State.isPlayerControllingDirectly(uuid) == isDirectlyControlled then
            local initiative = getInitiativeRoll(uuid)
            table.insert(reorderedGroups, {
                Initiative = initiative,
                IsPlayer = group.IsPlayer,
                Round = group.Round,
                Team = group.Team,
                Members = {{Entity = member.Entity, Initiative = initiative}},
                oldIndex = oldIndex,
            })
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
        local turnOrder = combatEntity.TurnOrder
        local groupSpecial = nil
        local groupsPlayers = {}
        local groupsEnemies = {}
        for i, group in ipairs(turnOrder[Constants.TURN_GROUPS]) do
            if isInGroup(group, uuid) then
                groupSpecial = copyGroup(group, i - 1)
            elseif group.IsPlayer then
                reorderPlayersByControl(groupsPlayers, group, i - 1, true)
                reorderPlayersByControl(groupsPlayers, group, i - 1, false)
            else
                table.insert(groupsEnemies, copyGroup(group, i - 1))
            end
        end
        if groupSpecial then
            Utils.logTurnOrder("setTurnActive before", combatEntity)
            local groups = {groupSpecial}
            for _, group in ipairs(groupsPlayers) do
                table.insert(groups, group)
            end
            for _, group in ipairs(groupsEnemies) do
                table.insert(groups, group)
            end
            local indexes = remapIndexes(turnOrder[TURN_INDEXES], groups)
            turnOrder[Constants.TURN_GROUPS] = groups
            turnOrder[TURN_INDEXES] = indexes
            Utils.logTurnOrder("setTurnActive after", combatEntity)
            combatEntity:Replicate("TurnOrder")
        end
    end
end

-- Rebuild TurnOrder[Constants.TURN_GROUPS] from the party (controlled first), one single-member group each, so the controlled
-- character occupies the first slot. Enemy groups are dropped. If that changed what the topbar shows, a refresher combat
-- helper is spawned after the Replicate so it re-sorts.
-- skipTurn: party members whose turn this round shouldn't start (downed ones between death saves).
-- holdAll: put every party member who can act back in the index list, for when the round counter ran away
local function setPlayerTurnsActive(skipTurn, holdAll)
    local combatEntity = Utils.getCombatEntity()
    if not (combatEntity and combatEntity.TurnOrder and combatEntity.TurnOrder[Constants.TURN_GROUPS]) then
        return
    end
    local turnOrder = combatEntity.TurnOrder
    local combatGuid = combatEntity.CombatState.MyGuid
    local round, team
    local oldIndexOf = {}
    local oldLayout = {}
    for i, group in ipairs(turnOrder[Constants.TURN_GROUPS]) do
        if group.IsPlayer and not round then
            round = group.Round
            team = group.Team
        end
        local names = {}
        for _, member in ipairs(group.Members) do
            local uuid = getMemberUuid(member)
            if uuid and State.Session.Players[uuid] then
                oldIndexOf[uuid] = oldIndexOf[uuid] or i - 1
                table.insert(names, uuid)
            end
        end
        if #names > 0 then
            table.insert(oldLayout, table.concat(names, ","))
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
    -- keep the rest where the game had them, so an unchanged party doesn't look changed below
    table.sort(otherUuids, function (a, b)
        return (oldIndexOf[a] or math.huge) < (oldIndexOf[b] or math.huge)
    end)
    local groupsPlayers = {}
    local groupUuids = {}
    local function addGroup(uuid)
        local entity = Ext.Entity.Get(uuid)
        -- party members in camp or another fight don't belong in this turn order
        if entity and (oldIndexOf[uuid] or M.Osi.CombatGetGuidFor(uuid) == combatGuid) then
            local initiative = getInitiativeRoll(uuid)
            table.insert(groupsPlayers, {
                Initiative = initiative,
                IsPlayer = true,
                Round = round,
                Team = team,
                Members = {{Entity = entity, Initiative = initiative}},
                oldIndex = oldIndexOf[uuid],
            })
            table.insert(groupUuids, uuid)
        end
    end
    for _, uuid in ipairs(controlledList) do
        addGroup(uuid)
    end
    for _, uuid in ipairs(otherUuids) do
        addGroup(uuid)
    end
    if #groupsPlayers == 0 then
        return
    end
    local indexes = remapIndexes(turnOrder[TURN_INDEXES], groupsPlayers)
    -- the round lasts as long as somebody in the index list is still taking their turn. if that's only someone
    -- asleep or downed, the game ends their turn the frame it starts and the next round begins right away
    local listed = {}
    for _, idx in ipairs(indexes) do
        listed[idx] = true
    end
    if holdAll then
        for i, uuid in ipairs(groupUuids) do
            if Utils.canAct(uuid) then
                listed[i - 1] = true
            end
        end
    end
    local holder
    for i, uuid in ipairs(groupUuids) do
        if listed[i - 1] and not (skipTurn and skipTurn[uuid]) and Utils.canAct(uuid) then
            holder = true
            break
        end
    end
    if not holder then
        for i, uuid in ipairs(groupUuids) do
            if Utils.canAct(uuid) and not (skipTurn and skipTurn[uuid]) then
                listed[i - 1] = true
                holder = true
                break
            end
        end
    end
    indexes = {}
    for i, uuid in ipairs(groupUuids) do
        -- with nobody else standing, skipping would just spin the rounds, let them roll as usual
        if listed[i - 1] and not (holder and skipTurn and skipTurn[uuid]) then
            table.insert(indexes, i - 1)
        end
    end
    -- Whole-table assignment: replaces Groups with EXACTLY the player single-member groups, no enemies, no duplicate ghost entries.
    -- (Per-index writes leave behind duplicate-player ghosts in the slots originally held by enemies - see prior memory.)
    Utils.logTurnOrder("setPlayerTurnsActive before", combatEntity)
    turnOrder[Constants.TURN_GROUPS] = groupsPlayers
    turnOrder[TURN_INDEXES] = indexes
    Utils.logTurnOrder("setPlayerTurnsActive after", combatEntity)
    -- the refresher only exists to make the topbar re-sort. one per round added a dead group per round, so
    -- only spawn it when the party's slots actually changed
    if table.concat(oldLayout, "|") == table.concat(groupUuids, "|") then
        combatEntity:Replicate("TurnOrder")
        return
    end
    local uuid = combatGuid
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

local endStuckCombat

-- Helpers are real CreateAt characters, so any that existed when the game saved come back on load and
-- nothing tracks them anymore. Delete the untracked ones. If we have no combat helper and one of them is
-- still fighting (saved mid-combat), adopt it instead of making the fight spawn another.
-- dropAll (turning the mod off): delete every one of ours, tracked or not, the party stays in combat with them otherwise
local function sweepHelpers(dropAll)
    local templateId = Constants.COMBAT_HELPER.templateId
    local keep = {}
    local totHelper = State.getToTCombatHelper()
    if totHelper then
        keep[string.sub(totHelper, -36)] = true
    end
    if dropAll then
        -- the scan below deletes them, they all carry the tag
        for _, handle in pairs(State.Session.TurnOrderListener) do
            Ext.Entity.Unsubscribe(handle)
        end
        State.Session.TurnOrderListener = {}
        State.Session.RefresherCombatHelper = {}
        State.Session.CombatHelper = nil
    else
        if State.Session.CombatHelper then
            keep[State.Session.CombatHelper] = true
        end
        for _, refreshers in pairs(State.Session.RefresherCombatHelper) do
            for _, refresherUuid in ipairs(refreshers) do
                keep[refresherUuid] = true
            end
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
                if not dropAll and not State.Session.CombatHelper and entity.IsInCombat and stillFighting(uuid) then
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
    -- runs on level start and when the mod gets turned on, the two other places a stuck fight shows up
    if not dropAll then
        endStuckCombat()
    end
end

local STUCK_COMBAT_RANGE = 60

local function isOurHelper(uuid)
    if M.Utils.isCombatHelper(uuid) then
        return true
    end
    local template = Osi.GetTemplate(uuid)
    return template ~= nil and string.sub(template, -36) == Constants.COMBAT_HELPER.templateId
        and Osi.IsTagged(uuid, Constants.AI_UNPREFERRED_TARGET) == 1
end

local function isNearParty(uuid)
    for playerUuid in pairs(State.Session.Players or {}) do
        local distance = Osi.GetDistanceTo(playerUuid, uuid)
        if distance and distance < STUCK_COMBAT_RANGE then
            return true
        end
    end
    return false
end

-- A brawl nobody can finish: none of the hostiles left in it are alive, awake and anywhere near the party.
-- Story NPCs pulled in from across the map or knocked out for good kept these going forever, and the fight
-- only ever ended off the last enemy's Died. Only touches fights one of our helpers is in.
-- Plain Osi here, this also runs with the mod off when the memo cache doesn't get cleared
local function isStuckCombat(combatGuid)
    if not combatGuid or Utils.getNarrativeCombatLabel(combatGuid) then
        return false
    end
    local host = Osi.GetHostCharacter()
    local ours = false
    for _, row in ipairs(Osi.DB_Is_InCombat:Get(nil, combatGuid) or {}) do
        local uuid = string.sub(row[1], -36)
        if isOurHelper(uuid) then
            ours = true
        elseif Osi.IsCharacter(uuid) == 1 and Osi.IsDead(uuid) == 0 and Osi.IsEnemy(host, uuid) == 1
                and (Osi.GetHitpoints(uuid) or 0) > 0 and Osi.CanFight(uuid) == 1 and Osi.IsOnStage(uuid) == 1
                and Osi.HasActiveStatus(uuid, "FORCE_KNOCKED_OUT_PERMANENTLY") == 0 and isNearParty(uuid) then
            return false
        end
    end
    return ours
end

-- the host isn't always in it, F11 right after a fight left two companions alone in combat with the helpers
local function findStuckCombat()
    for uuid in pairs(State.Session.Players or {}) do
        local combatGuid = Osi.CombatGetGuidFor(uuid)
        if isStuckCombat(combatGuid) then
            return combatGuid
        end
    end
end

endStuckCombat = function (combatGuid)
    combatGuid = combatGuid or findStuckCombat()
    if not combatGuid then
        return false
    end
    print("[Brawl] no enemies left that can be reached, ending the fight", combatGuid)
    local level = Osi.GetRegion(Osi.GetHostCharacter())
    if level then
        Roster.endBrawl(level, true)
    end
    sweepHelpers(true)
    Osi.EndCombat(combatGuid)
    return true
end

-- slow check while fighting, a stuck fight has to look stuck twice in a row so one still joining isn't cut short
local stuckCombatSeen
local function stuckCombatWatch()
    Ext.Timer.WaitFor(10000, stuckCombatWatch)
    if not M.Roster or not State.Settings.ModEnabled or State.isDialogHolding() or Pause.isPartyInFTB() then
        stuckCombatSeen = nil
        return
    end
    local combatGuid = findStuckCombat()
    if combatGuid and combatGuid == stuckCombatSeen then
        stuckCombatSeen = nil
        endStuckCombat(combatGuid)
    else
        stuckCombatSeen = combatGuid
    end
end
Ext.Timer.WaitFor(10000, stuckCombatWatch)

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
    pruneGroups = pruneGroups,
    bumpDirectlyControlledInitiativeRolls = bumpDirectlyControlledInitiativeRolls,
    bumpInitiativeRolls = bumpInitiativeRolls,
    bumpInitiativeRollsFor = bumpInitiativeRollsFor,
    stopListeners = stopListeners,
    setTurnActive = setTurnActive,
    setPlayerTurnsActive = setPlayerTurnsActive,
    sweepHelpers = sweepHelpers,
    endStuckCombat = endStuckCombat,
    dumpTurnOrderState = dumpTurnOrderState,
}
