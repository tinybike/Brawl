local debugPrint = Utils.debugPrint
local debugDump = Utils.debugDump

local function getNumExtraAttacks(entityUuid)
    if M.Osi.HasPassive(entityUuid, "ExtraAttack_3") == 1 or M.Osi.HasPassive(entityUuid, "WildStrike_3") == 1 or M.Osi.HasPassive(entityUuid, "Slayer_ExtraAttack_3") == 1 then
        return 3
    elseif M.Osi.HasPassive(entityUuid, "ExtraAttack_2") == 1 or M.Osi.HasPassive(entityUuid, "WildStrike_2") == 1 or M.Osi.HasPassive(entityUuid, "Slayer_ExtraAttack_2") == 1 then
        return 2
    elseif M.Osi.HasPassive(entityUuid, "ExtraAttack") == 1 or M.Osi.HasPassive(entityUuid, "WildStrike") == 1 or M.Osi.HasPassive(entityUuid, "Slayer_ExtraAttack") == 1 then
        return 1
    end
    return 0
end

local function addBrawler(entityUuid, replaceExistingBrawler)
    if entityUuid ~= nil then
        local level = M.Osi.GetRegion(entityUuid)
        local okToAdd = false
        if replaceExistingBrawler then
            okToAdd = level and State.Session.Brawlers[level] ~= nil and M.Utils.isAliveAndCanFight(entityUuid)
        else
            okToAdd = level and State.Session.Brawlers[level] ~= nil and State.Session.Brawlers[level][entityUuid] == nil and M.Utils.isAliveAndCanFight(entityUuid)
        end
        -- lamps, crates and dropped weapons join the combat when a spell hits them
        if M.Osi.IsCharacter(entityUuid) ~= 1 then
            okToAdd = false
        end
        if State.Settings.TurnBasedSwarmMode and M.Utils.isToT() and Mods.ToT.PersistentVars.Scenario and entityUuid == Mods.ToT.PersistentVars.Scenario.CombatHelper then
            okToAdd = true
        end
        if okToAdd then
            local displayName = M.Utils.getDisplayName(entityUuid)
            local entity = Ext.Entity.Get(entityUuid)
            local existingBrawler = State.Session.Brawlers[level][entityUuid]
            -- Preserve actionInterval from any existing brawler entry within this combat.  The first addBrawler call (at first EnteredCombat) computes
            -- from the natural rolled init before our bumps fire; subsequent re-adds (level changes, party joins, etc.) would otherwise read the bumped InitiativeRoll.
            local actionInterval = existingBrawler and existingBrawler.actionInterval
                or TurnOrder.calculateActionInterval(TurnOrder.getInitiativeRoll(entityUuid))
            local brawler = {
                uuid = entityUuid,
                displayName = displayName,
                combatGuid = M.Osi.CombatGetGuidFor(entityUuid),
                combatGroupId = M.Osi.GetCombatGroupID(entityUuid),
                isPaused = M.Osi.IsInForceTurnBasedMode(entityUuid) == 1,
                archetype = State.getArchetype(entityUuid),
                numExtraAttacks = getNumExtraAttacks(entityUuid),
                actionInterval = actionInterval,
                auras = Spells.getAuras(entityUuid),
                -- still walking somewhere the player sent them
                suppressPulseEventUuid = existingBrawler and existingBrawler.suppressPulseEventUuid or State.Session.QueuedMoves[entityUuid],
            }
            if existingBrawler and existingBrawler.actionResources then
                brawler.actionResources = existingBrawler.actionResources
            else
                -- does this work for entities that get pulled out of the brawl and then re-entered?
                brawler.actionResources = {}
                for _, resourceType in ipairs(Constants.PER_TURN_ACTION_RESOURCES) do
                    brawler.actionResources[resourceType] = {amount = M.Resources.getActionResourceAmount(entity, resourceType), refillQueue = {}}
                end
                brawler.actionResources.listener = Ext.Entity.Subscribe("ActionResources", Resources.actionResourcesCallback, entity)
            end
            if State.getArchetype(entityUuid) == "barbarian" then
                brawler.rage = Spells.getRageAbility(entityUuid)
                debugPrint(displayName, "barbarian archetype, setting rage", brawler.rage)
            end
            debugPrint(displayName, "Adding Brawler", entityUuid, brawler.actionInterval)
            State.refreshHitpoints(entityUuid)
            -- only ours: story scripts take NPCs out of fights with CanJoinCombat 0 (prisoners, townsfolk)
            if M.Osi.IsPartyMember(entityUuid, 1) == 1 then
                Osi.SetCanJoinCombat(entityUuid, 1)
            end
            if State.Settings.TurnBasedSwarmMode then
                State.Session.Brawlers[level][entityUuid] = brawler
                if M.Osi.IsPartyMember(entityUuid, 1) ~= 1 then
                    State.Session.SwarmTurnComplete[entityUuid] = false
                    Osi.PROC_SelfHealing_Disable(entityUuid)
                elseif State.Session.TurnBasedSwarmModePlayerTurnEnded[entityUuid] == nil then
                    local newFlag = M.Utils.isPlayerTurnEnded(entityUuid)
                    State.Session.TurnBasedSwarmModePlayerTurnEnded[entityUuid] = newFlag
                    debugPrint("[LATEJOIN] addBrawler player", displayName,
                        "round=", TurnOrder.getCurrentCombatRound(),
                        "RequestedEndTurn=", entity.TurnBased and tostring(entity.TurnBased.RequestedEndTurn) or "no-tb",
                        "IsActiveCombatTurn=", entity.TurnBased and tostring(entity.TurnBased.IsActiveCombatTurn) or "no-tb",
                        "HadTurnInCombat=", entity.TurnBased and tostring(entity.TurnBased.HadTurnInCombat) or "no-tb",
                        "ActedThisRoundInCombat=", entity.TurnBased and tostring(entity.TurnBased.ActedThisRoundInCombat) or "no-tb",
                        "newFlag=", tostring(newFlag))
                end
            else
                if Osi.IsPlayer(entityUuid) == 0 then
                    -- thank u lunisole/ghostboats
                    Osi.PROC_SelfHealing_Disable(entityUuid)
                end
                State.Session.Brawlers[level][entityUuid] = brawler
                if M.Osi.IsInForceTurnBasedMode(M.Osi.GetHostCharacter()) == 0 then
                    -- Only pre-pause fresh entries (pre-APoCS); re-adds after APoCS would silently freeze the brawler.
                    if State.Settings.AutoPauseOnCombatStart and not State.Session.APoCSScheduled then
                        brawler.isPaused = true
                    elseif State.Session.IsInDialog then
                        -- Don't start pulse actions for new combat entrants while a dialog/cutscene is in progress, otherwise turned-during-cutscene
                        -- enemies start spellcasting mid-cutscene and interrupt it.
                    elseif State.Session.PulseActionTimers[entityUuid] == nil then
                        RT.Timers.startPulseAction(brawler, Constants.INITIAL_PULSE_ACTION_DELAY)
                    end
                else
                    if not existingBrawler then
                        Utils.clearOsirisQueue(entityUuid)
                    end
                    RT.Timers.stopPulseAction(brawler)
                    Pause.forceFTB(entityUuid)
                    if not State.Session.Players[entityUuid] then
                        brawler.isPaused = true
                        if State.Settings.TruePause then
                            Pause.startTruePause(entityUuid)
                            Pause.lock(Ext.Entity.Get(entityUuid))
                        end
                    end
                end
            end
            -- Summon reaction override: if a summon just joined the brawl and the global mode is set, apply the override now.  No-op otherwise.
            Loadouts.applySummonOverrideTo(entityUuid)
        end
    end
end

local function removeBrawler(level, entityUuid)
    local combatGuid = nil
    local brawlersInLevel = State.Session.Brawlers[level]
    if brawlersInLevel then
        for brawlerUuid, brawler in pairs(brawlersInLevel) do
            if brawler.targetUuid == entityUuid then
                brawler.targetUuid = nil
                brawler.lockedOnTarget = nil
                Utils.clearOsirisQueue(brawlerUuid)
            end
        end
        if brawlersInLevel[entityUuid] then
            local actionResources = brawlersInLevel[entityUuid].actionResources
            if actionResources then
                for _, resourceType in ipairs(Constants.PER_TURN_ACTION_RESOURCES) do
                    if actionResources[resourceType] and actionResources[resourceType].refillQueue then
                        for _, actionResourceTimer in ipairs(actionResources[resourceType].refillQueue) do
                            Ext.Timer.Cancel(actionResourceTimer)
                        end
                    end
                end
                if actionResources.listener then
                    Ext.Entity.Unsubscribe(actionResources.listener)
                end
            end
            RT.Timers.stopPulseAction(brawlersInLevel[entityUuid])
            brawlersInLevel[entityUuid] = nil
        end
        if M.Osi.IsPartyMember(entityUuid, 1) == 1 then
            Osi.SetCanJoinCombat(entityUuid, 1)
        end
        Osi.RequestSetSwarmGroup(entityUuid, "")
        Commands.clearMarksOn(entityUuid)
        if M.Osi.IsPartyMember(entityUuid, 1) == 0 then
            State.revertHitpoints(entityUuid)
            -- NPCs only get uncapped movement while they're fighting, otherwise it stays in the save
            State.stopMovementListener(entityUuid)
            State.capMovementDistance(entityUuid)
        else
            State.Session.PlayerCurrentTarget[entityUuid] = nil
            Commands.clearMarkedTarget(entityUuid)
            State.Session.IsAttackingOrBeingAttackedByPlayer[entityUuid] = nil
        end
        if State.Session.SwarmTurnComplete[entityUuid] ~= nil then
            State.Session.SwarmTurnComplete[entityUuid] = true
        end
        if State.Session.ResurrectedPlayer[entityUuid] ~= nil then
            State.Session.ResurrectedPlayer[entityUuid] = nil
        end
    end
end

local function addCombatParticipantsToBrawlers()
    local combatEntity = Utils.getCombatEntity()
    if combatEntity and combatEntity.CombatState and combatEntity.CombatState.Participants then
        for _, participant in ipairs(combatEntity.CombatState.Participants) do
            local uuid = participant.Uuid.EntityUuid
            if M.Osi.IsCharacter(uuid) == 1 then
                debugPrint(M.Utils.getDisplayName(uuid), "adding to brawlers")
                Osi.RequestSetSwarmGroup(uuid, "")
                addBrawler(uuid)
            end
        end
    end
end

local function endBrawl(level, force)
    -- Skip during pause -- IsInCombat flicker during NPC-on-NPC see-saw can otherwise tear down state mid-FTB
    if not force and M.Pause and M.Pause.isPartyInFTB() then
        debugPrint("endBrawl skipped (party in FTB)", level)
        return
    end
    debugPrint("endBrawl", level)
    local brawlersInLevel = State.Session.Brawlers[level]
    if brawlersInLevel then
        local uuids = {}
        for brawlerUuid, _ in pairs(brawlersInLevel) do
            table.insert(uuids, brawlerUuid)
        end
        local combatGuids = {}
        for _, brawlerUuid in ipairs(uuids) do
            local combatGuid = M.Osi.CombatGetGuidFor(brawlerUuid)
            removeBrawler(level, brawlerUuid)
            if combatGuid then
                combatGuids[combatGuid] = true
            end
        end
        -- Ending a combat out from under the story skips its own ending (Ketheric, Lair), and enemies that
        -- hadn't joined the brawler list yet went back to neutral. Only end ones with nobody hostile left.
        local host = M.Osi.GetHostCharacter()
        for combatGuid in pairs(combatGuids) do
            local hostileLeft = Utils.hasHostileObject(combatGuid)
            for _, row in ipairs(Osi.DB_Is_InCombat:Get(nil, combatGuid) or {}) do
                local other = string.sub(row[1], -36)
                if Osi.IsCharacter(other) == 1 and Osi.IsDead(other) == 0 and Osi.IsEnemy(host, other) == 1 and not M.Utils.isCombatHelper(other) then
                    hostileLeft = true
                    break
                end
            end
            if not hostileLeft and not Utils.getNarrativeCombatLabel(combatGuid) then
                Osi.EndCombat(combatGuid)
            end
        end
        debugDump(brawlersInLevel)
    end
    if State.Session.CombatHelper then
        Utils.remove(State.Session.CombatHelper)
        State.Session.CombatHelper = nil
    end
    for combatGuid, refreshers in pairs(State.Session.RefresherCombatHelper) do
        for _, refresherUuid in ipairs(refreshers) do
            Utils.remove(refresherUuid)
        end
    end
    State.Session.RefresherCombatHelper = {}
    State.Session.ActiveCombatGroups = {}
    State.Session.Brawlers[level] = {}
    State.Session.StoryActionIDs = {}
    State.Session.SwarmTurnComplete = {}
    State.Session.ActionsInProgress = {}
    State.Session.MeanInitiativeRoll = nil
    TurnOrder.clearAllNaturalInitiative()
    Encounters.Tracking.pruneDead()
    State.Session.ExtraAttacksRemaining = {}
    State.Session.FTBLockedIn = {}
    State.Session.MovementQueue = {}
    State.Session.PreExistingCastAtPause = {}
    State.Session.IsAttackingOrBeingAttackedByPlayer = {}
    -- Cancel any pending heal-request timers before zeroing (the values are timer handles)
    for _, timerHandle in pairs(State.Session.HealRequestedTimer) do
        Ext.Timer.Cancel(timerHandle)
    end
    State.Session.HealRequestedTimer = {}
    State.Session.HealRequested = {}
    if State.Settings.TurnBasedSwarmMode then
        Swarm.cancelTimers()
    end
end

local function getBrawlerByUuid(uuid)
    local level = M.Osi.GetRegion(uuid)
    if level and State.Session.Brawlers[level] then
        return State.Session.Brawlers[level][uuid]
    end
    return nil
end

local function getBrawlerByName(name)
    local hostCharacter = M.Osi.GetHostCharacter()
    if hostCharacter then
        local level = M.Osi.GetRegion(hostCharacter)
        if level and State.Session.Brawlers then
            local brawlersInLevel = State.Session.Brawlers[level]
            if brawlersInLevel then
                for uuid, brawler in pairs(brawlersInLevel) do
                    if brawler.displayName == name then
                        return brawler
                    end
                end
            end
        end
    end
end

local function getBrawlersSortedByDistance(entityUuid)
    local brawlersSortedByDistance = {}
    local level = M.Osi.GetRegion(entityUuid)
    local brawlersInLevel = State.Session.Brawlers[level]
    if brawlersInLevel then
        for brawlerUuid, brawler in pairs(brawlersInLevel) do
            if M.Utils.isOnSameLevel(brawlerUuid, entityUuid) and M.Utils.isAliveAndCanFight(brawlerUuid) then
                table.insert(brawlersSortedByDistance, {brawlerUuid, M.Osi.GetDistanceTo(entityUuid, brawlerUuid)})
            end
        end
        table.sort(brawlersSortedByDistance, function (a, b) return a[2] < b[2] end)
    end
    return brawlersSortedByDistance
end

local function addPlayersInEnterCombatRangeToBrawlers(brawlerUuid)
    local players = State.Session.Players
    for playerUuid, _ in pairs(players) do
        local distanceTo = M.Osi.GetDistanceTo(brawlerUuid, playerUuid)
        if distanceTo ~= nil and distanceTo < Constants.ENTER_COMBAT_RANGE then
            addBrawler(playerUuid)
        end
    end
end

local function disableLockedOnTarget(uuid)
    local level = M.Osi.GetRegion(uuid)
    if level and M.Utils.isAliveAndCanFight(uuid) then
        local brawlersInLevel = State.Session.Brawlers[level]
        if brawlersInLevel[uuid] then
            brawlersInLevel[uuid].lockedOnTarget = false
        end
    end
end

local function checkForEndOfBrawl(level)
    if not level or not State.Session.Brawlers[level] or not next(State.Session.Brawlers[level]) then
        return
    end
    local numEnemiesRemaining = M.State.getNumEnemiesRemaining(level)
    debugPrint("Number of enemies remaining:", numEnemiesRemaining)
    if numEnemiesRemaining == 0 then
        for playerUuid in pairs(State.Session.Players or {}) do
            local combatGuid = Osi.CombatGetGuidFor(playerUuid)
            if combatGuid and Utils.hasHostileObject(combatGuid) then
                return
            end
        end
        endBrawl(level)
    end
end

-- Shared death cleanup: lay the body flat, remove from brawler table, check if combat ended.
-- Runs in both RT and Swarm modes. Called from each mode's onDied handler.
local function handleDeath(level, entityUuid)
    if level and entityUuid and State.Session.Brawlers[level] and State.Session.Brawlers[level][entityUuid] then
        Ext.Timer.WaitFor(Constants.LIE_ON_GROUND_TIMEOUT, function ()
            debugPrint("LieOnGround", entityUuid)
            Utils.clearOsirisQueue(entityUuid)
            Osi.LieOnGround(entityUuid)
        end)
        removeBrawler(level, entityUuid)
        -- the rest of the group may not have joined the brawler list yet when the first one drops
        Ext.Timer.WaitFor(1000, function ()
            checkForEndOfBrawl(level)
        end)
    end
end

local function initBrawlers(level)
    State.Session.Brawlers[level] = {}
    local players = State.Session.Players
    for playerUuid, _ in pairs(players) do
        if Osi.IsInCombat(playerUuid) == 1 then
            Listeners.onCombatStarted(M.Osi.CombatGetGuidFor(playerUuid))
            break
        end
    end
end

local function getBrawlers()
    if not State.Session.Brawlers then
        return {}
    end
    local region = M.Utils.getCurrentRegion()
    if not State.Session.Brawlers[region] then
        return {}
    end
    return State.Session.Brawlers[region]
end

local function setExcludedFromAI(uuid, isExcluded)
    State.Session.ExcludedFromAI[uuid] = isExcluded
end

local function isExcludedFromAI(uuid)
    return State.Session.ExcludedFromAI[uuid]
end

return {
    getBrawlerByUuid = getBrawlerByUuid,
    getBrawlerByName = getBrawlerByName,
    addBrawler = addBrawler,
    removeBrawler = removeBrawler,
    addCombatParticipantsToBrawlers = addCombatParticipantsToBrawlers,
    endBrawl = endBrawl,
    getBrawlersSortedByDistance = getBrawlersSortedByDistance,
    addPlayersInEnterCombatRangeToBrawlers = addPlayersInEnterCombatRangeToBrawlers,
    disableLockedOnTarget = disableLockedOnTarget,
    checkForEndOfBrawl = checkForEndOfBrawl,
    handleDeath = handleDeath,
    initBrawlers = initBrawlers,
    getBrawlers = getBrawlers,
    setExcludedFromAI = setExcludedFromAI,
    isExcludedFromAI = isExcludedFromAI,
}
