ECSPrinter = require("Server/ECSPrinter.lua")

local debugPrint = Utils.debugPrint
local debugDump = Utils.debugDump

-- Most events just get passed on to whichever mode is active, if it has a handler for them
local function dispatch(name, ...)
    local listeners = State.Settings.TurnBasedSwarmMode and Swarm.Listeners or RT.Listeners
    if listeners[name] then
        return listeners[name](...)
    end
end

local function cleanupAll()
    RT.Timers.stopAllPulseActionTimers()
    Movement.removeAllDashSpeedBoosts()
    State.endBrawls()
    State.revertAllModifiedHitpoints()
    State.recapMovementDistances()
    Spells.resetSpellData()
end

local function onGameStateChanged(e)
    if e and e.ToState == "UnloadLevel" then
        cleanupAll()
    end
end

-- one step throwing used to skip the rest for the whole level
local startSteps = {
    {"memoizeAll", function () M.memoizeAll() end},
    {"reloadRecords", function () State.reloadRecords() end},
    {"resetSpellData", function () Spells.resetSpellData() end},
    {"buildSpellTable", function () Spells.buildSpellTable() end},
    {"setMaxPartySize", function () State.setMaxPartySize() end},
    {"resetPlayers", function () State.resetPlayers() end},
    {"setIsControllingDirectly", function () State.setIsControllingDirectly() end},
    {"setMovementSpeedThresholds", function () Movement.setMovementSpeedThresholds() end},
    {"setupPartyMembersHitpoints", function () State.setupPartyMembersHitpoints() end},
    -- puts back speeds a reload mid-boost left behind. Saves from before 2.2.3 get one root template check
    {"updateSpeedBoosts", function ()
        local modVars = Ext.Vars.GetModVariables(ModuleUUID)
        for uuid, _ in pairs(State.Session.Players or {}) do
            Movement.updateSpeedBoost(uuid, not modVars.SpeedsMigrated)
        end
        modVars.SpeedsMigrated = true
    end},
    {"sweepHelpers", function () TurnOrder.sweepHelpers() end},
    {"initBrawlers", function (level) Roster.initBrawlers(level) end},
    {"capIdleNpcs", function () State.capIdleNpcs() end},
    {"dispatch onStarted", function () dispatch("onStarted") end},
    {"leaderboard", function () Leaderboard.initialize() end},
    {"removeLeftoverMarkers", function () Commands.removeLeftoverMarkers() end},
    {"resumeHalsinPortalEvent", function () Quests.resumeHalsinPortalEvent() end},
    {"compat", function () Compat.check() end},
}

local function onStarted(level)
    debugPrint("onStarted")
    for _, step in ipairs(startSteps) do
        local ok, err = pcall(step[2], level)
        if not ok then
            Ext.Utils.PrintError("Brawl: level start step " .. step[1] .. " failed: " .. tostring(err))
            debugPrint("onStarted step failed", step[1], err)
        end
    end
    debugDump(State.Session.Players)
    Ext.ServerNet.BroadcastMessage("Brawl_Started", level)
    Ext.ServerNet.BroadcastMessage("Brawl_ModEnabled", "1")
    if State.Session.ModReenabled then
        State.Session.ModReenabled = false
        Ext.Timer.WaitFor(3000, function ()
            Commands.modStatusMessage("Brawl was switched back on after the update. F11 turns it off for this session", 8000)
        end)
    end
end

local function onCombatStarted(combatGuid)
    debugPrint("CombatStarted", combatGuid)
    -- Preserve each user's pre-combat selection: by the time CombatStarted fires "after", the engine may have already swapped control to the
    -- highest-init character.  Capture the actual pre-combat controlled-char from LastControlledUuid (updated by setIsControllingDirectly), set
    -- up an expectation window, and re-assert immediately.  onGainedControl will keep correcting wrong-char picks during the window.
    if State.Session.LastControlledUuid and next(State.Session.LastControlledUuid) then
        local expectedByUser = {}
        local before = State.Session.ControlledBeforeCombat or {}
        for userId, uuid in pairs(State.Session.LastControlledUuid) do
            local wanted = before[userId] and State.Session.Players[before[userId]] and before[userId] or uuid
            expectedByUser[userId] = wanted
            RT.sendSelectCharacter(wanted, "Listeners.onCombatStarted")
        end
        State.Session.ExpectedControlled = expectedByUser
        State.Session.ExpectedControlledExpiresAt = Ext.Utils.MonotonicTime() + 3000
    end
    if State.Settings.TurnBasedSwarmMode then
        Swarm.Listeners.onCombatStarted()
    end
    -- NB: clean this up / don't reassign "constant" values
    if Utils.isToT() then
        if Mods.ToT.PersistentVars.Scenario and Mods.ToT.PersistentVars.Scenario.Round == 0 then
            State.Session.TBSMToTSkippedPrepRound = false
        else
            State.Session.TBSMToTSkippedPrepRound = true
        end
        Constants.ENTER_COMBAT_RANGE = 100
    else
        Constants.ENTER_COMBAT_RANGE = 20
    end
    Roster.addCombatParticipantsToBrawlers()
    if not State.Settings.TurnBasedSwarmMode then
        RT.Listeners.onCombatStarted(combatGuid)
    end
end

local function onResetCompleted()
    debugPrint("ResetCompleted")
    -- if Printer then Printer:Start() end
    onStarted(Osi.GetRegion(Osi.GetHostCharacter()))
end

-- New user joined (multiplayer).  Also fires whenever UserReservedFor changes on any entity, including engine-driven reassignments at FTB entry.
local function onUserReservedFor(entity, _, _)
    State.setIsControllingDirectly()
    local entityUuid = entity.Uuid.EntityUuid
    if State.Session.Players and State.Session.Players[entityUuid] then
        State.Session.Players[entityUuid].userId = entity.UserReservedFor.UserID
    end
end

local function onLevelGameplayStarted(level, _)
    debugPrint("LevelGameplayStarted", level)
    onStarted(level)
end

local function onCombatRoundStarted(combatGuid, round)
    debugPrint("CombatRoundStarted", combatGuid, round)
    Roster.addCombatParticipantsToBrawlers()
    -- enemies that leave by script (fled, despawned) never fire Died, so look every round too
    Roster.checkForEndOfBrawl(M.Osi.GetRegion(M.Osi.GetHostCharacter()))
    State.Session.ReactionInterruptCount = {}
    State.Session.ReactionInterruptLoopDetected = {}
    debugPrint(string.format("CombatRoundStarted round=%d", round or -1))
    if State.Settings.TurnBasedSwarmMode then
        -- a side fight with none of the party in it (spawns fighting bystanders) has its own rounds, and each one
        -- refilled every enemy's actions and started another swarm turn, so enemies attacked again and again
        if Osi.CombatGetInvolvedPlayer(combatGuid, 1) == nil then
            return
        end
        Swarm.Listeners.onCombatRoundStarted(round)
    else
        RT.Listeners.onCombatRoundStarted(combatGuid, round)
    end
end

-- NB: move all of the endBrawl stuff to here
local function onCombatEnded(combatGuid)
    debugPrint("CombatEnded", combatGuid)
    State.Session.StoryActionIDs = {}
    State.Session.MeanInitiativeRoll = nil
    TurnOrder.clearAllNaturalInitiative()
    Encounters.Tracking.pruneDead()
    Movement.removeAllDashSpeedBoosts()
    Commands.clearMarksOutOfCombat()
    dispatch("onCombatEnded", combatGuid)
end

local function onEnteredCombat(entityGuid, combatGuid)
    debugPrint("EnteredCombat", entityGuid, combatGuid)
    local uuid = M.Osi.GetUUID(entityGuid)
    if uuid then
        -- Handle resurrection first so the entity's InitiativeRoll is set to the
        -- mean before addBrawler caches actionInterval from it.
        if State.Session.Players and State.Session.Players[uuid] then
            if State.Session.ResurrectedPlayer[uuid] then
                State.Session.ResurrectedPlayer[uuid] = nil
                TurnOrder.setInitiativeRoll(uuid, State.Session.MeanInitiativeRoll)
            end
        end
        -- Replace existing brawler entries so actionInterval is refreshed from the
        -- now-rolled InitiativeRoll (entries added pre-combat got the default).
        Roster.addBrawler(uuid, true)
        dispatch("onEnteredCombat", uuid)
    end
end

local function onLeftCombat(entityGuid, combatGuid)
    local uuid = M.Osi.GetUUID(entityGuid)
    if uuid and M.Roster.getBrawlerByUuid(uuid) then
        if M.Pause.isPartyInFTB() then
            -- Defer non-player removals until FTB exits; party members get spurious LeftCombat during see-saw, skip them.
            if M.Osi.IsPartyMember(uuid, 1) ~= 1 then
                State.Session.PendingLeftCombat = State.Session.PendingLeftCombat or {}
                State.Session.PendingLeftCombat[uuid] = true
            end
        else
            local level = M.Osi.GetRegion(M.Osi.GetHostCharacter())
            Roster.removeBrawler(level, uuid)
            Roster.checkForEndOfBrawl(level)
        end
    end
end

local function onTurnStarted(entityGuid)
    debugPrint("TurnStarted", entityGuid)
    local turnUuid = M.Osi.GetUUID(entityGuid)
    debugPrint(string.format("TurnStarted target=%s isPlayer=%s",
        M.Utils.getDisplayName(turnUuid) or tostring(entityGuid),
        tostring(turnUuid and State.Session.Players[turnUuid] ~= nil)))
    dispatch("onTurnStarted", turnUuid)
end

local function onTurnEnded(entityGuid)
    debugPrint("TurnEnded", entityGuid)
    dispatch("onTurnEnded", M.Osi.GetUUID(entityGuid))
end

local function onDied(entityGuid)
    debugPrint("Died", entityGuid)
    local entityUuid = M.Osi.GetUUID(entityGuid)
    -- Drop the cached natural init so a rezzed unit's fresh roll is captured by the next equalize/bumpNpc.
    if entityUuid then
        TurnOrder.clearNaturalInitiativeFor(entityUuid)
        Commands.clearMarksOn(entityUuid)
    end
    dispatch("onDied", entityUuid)
end

local function onResurrected(entityGuid)
    debugPrint("Resurrected", entityGuid)
    dispatch("onResurrected", M.Osi.GetUUID(entityGuid))
end

-- NB: entity.ClientControl does NOT get reliably updated immediately when this fires
local function onGainedControl(targetGuid)
    debugPrint("GainedControl", targetGuid)
    local targetUuid = M.Osi.GetUUID(targetGuid)
    local windowActive = State.Session.ExpectedControlled
        and State.Session.ExpectedControlledExpiresAt
        and Ext.Utils.MonotonicTime() < State.Session.ExpectedControlledExpiresAt
    debugPrint(string.format("GainedControl target=%s window=%s",
        M.Utils.getDisplayName(targetUuid) or tostring(targetUuid), tostring(windowActive and "active" or "expired/none")))
    if targetUuid ~= nil then
        -- Expected-controlled reassertion window: set on FTB entry and on combat start.  If the engine picked a different char for a user during
        -- the window, redirect their client to the intended one.  Mode-agnostic; runs in both RT and Swarm.  RT-specific initiative bump only
        -- happens in RT mode (Swarm doesn't use TurnOrder.Groups initiatives the same way).
        if windowActive then
            local gainedUserId = Osi.GetReservedUserID(targetUuid)
            local expectedForUser = gainedUserId and State.Session.ExpectedControlled[gainedUserId]
            if expectedForUser then
                if targetUuid ~= expectedForUser then
                    debugPrint(string.format("GainedControl mismatch: expected=%s got=%s userId=%s - correcting",
                        M.Utils.getDisplayName(expectedForUser), M.Utils.getDisplayName(targetUuid), tostring(gainedUserId)))
                    if not State.Settings.TurnBasedSwarmMode then
                        TurnOrder.bumpInitiativeRollsFor(expectedForUser)
                    end
                    RT.sendSelectCharacter(expectedForUser, "Listeners.onGainedControl-windowMismatch")
                else
                    debugPrint(string.format("GainedControl match: %s - clearing expectation for userId=%s", M.Utils.getDisplayName(targetUuid), tostring(gainedUserId)))
                    State.Session.ExpectedControlled[gainedUserId] = nil
                    if not next(State.Session.ExpectedControlled) then
                        State.Session.ExpectedControlled = nil
                        State.Session.ExpectedControlledExpiresAt = nil
                    end
                end
            end
        end
        if targetUuid == Osi.GetHostCharacter() then
            local modVars = Ext.Vars.GetModVariables(ModuleUUID)
            local partyArchetypes = modVars.PartyArchetypes
            if partyArchetypes == nil then
                partyArchetypes = {}
                modVars.PartyArchetypes = partyArchetypes
            end
            local archetype = ""
            if partyArchetypes[targetUuid] ~= nil then
                archetype = partyArchetypes[targetUuid]
            end
            local isValidArchetype = false
            for _, validArchetype in ipairs(Constants.PLAYER_ARCHETYPES) do
                if archetype == validArchetype then
                    isValidArchetype = true
                    break
                end
            end
            -- MCM.Set writes the settings file, so skip it when nothing changed
            local value = isValidArchetype and archetype or ""
            if MCM and MCM.Get("active_character_archetype") ~= value then
                MCM.Set("active_character_archetype", value)
            end
        end
        if State.Session.Players[targetUuid] then
            local targetUserId = Osi.GetReservedUserID(targetUuid)
            if targetUserId then
                State.Session.Players[targetUuid].isControllingDirectly = true
                for playerUuid, player in pairs(State.Session.Players) do
                    if player.userId == targetUserId and playerUuid ~= targetUuid then
                        player.isControllingDirectly = false
                    end
                end
                State.Session.LastGainedControlAt = State.Session.LastGainedControlAt or {}
                State.Session.LastGainedControlAt[targetUserId] = Ext.Utils.MonotonicTime()
                -- Feed the during-pause selection tracker (consumed by allExitFTB recency heuristic).
                if State.Session.FTBSelectionTrack and M.Pause.isPartyInFTB() then
                    local prior = State.Session.FTBSelectionTrack[targetUserId]
                    if not prior or prior.current ~= targetUuid then
                        State.Session.FTBSelectionTrack[targetUserId] = {
                            current = targetUuid,
                            currentAt = Ext.Utils.MonotonicTime(),
                            previous = prior and prior.current or nil,
                        }
                    end
                end
            end
            if not State.Settings.TurnBasedSwarmMode then
                RT.Listeners.onGainedControl(targetUuid)
            end
            if targetUserId then
                Ext.ServerNet.PostMessageToUser(targetUserId, "Brawl_GainedControl", targetUuid)
            end
        end
    end
end

-- Diagnostic: ClientControl create/destroy logging -- the engine can move CC silently without firing GainedControl
local function dumpClientControlSnapshot(label)
    local entities = Ext.Entity.GetAllEntitiesWithComponent("ClientControl") or {}
    local entries = {}
    for _, entity in ipairs(entities) do
        local euuid = entity.Uuid and entity.Uuid.EntityUuid or "?"
        local userId = entity.UserReservedFor and entity.UserReservedFor.UserID or "?"
        table.insert(entries, string.format("%s(user=%s)", M.Utils.getDisplayName(euuid) or euuid, tostring(userId)))
    end
    debugPrint(string.format("[ClientControl] %s | currently held by %d: %s",
        label, #entities, table.concat(entries, ", ")))
end

local function onClientControlCreated(entity)
    if not Constants.DEBUG_LOGGING then return end
    local t = Ext.Utils.MonotonicTime()
    local euuid = entity and entity.Uuid and entity.Uuid.EntityUuid or "?"
    local userId = entity and entity.UserReservedFor and entity.UserReservedFor.UserID or "?"
    debugPrint(string.format("[ClientControl] [%dms] CREATE entity=%s user=%s",
        t, M.Utils.getDisplayName(euuid) or euuid, tostring(userId)))
    dumpClientControlSnapshot("post-create")
end

local function onClientControlDestroyed(entity)
    if not Constants.DEBUG_LOGGING then return end
    local t = Ext.Utils.MonotonicTime()
    local euuid = entity and entity.Uuid and entity.Uuid.EntityUuid or "?"
    debugPrint(string.format("[ClientControl] [%dms] DESTROY entity=%s",
        t, M.Utils.getDisplayName(euuid) or euuid))
    dumpClientControlSnapshot("post-destroy")
end

local function onEnteredForceTurnBased(entityGuid)
    dispatch("onEnteredForceTurnBased", M.Osi.GetUUID(entityGuid))
end

local function onLeftForceTurnBased(entityGuid)
    dispatch("onLeftForceTurnBased", M.Osi.GetUUID(entityGuid))
end

local function onCharacterJoinedParty(character)
    debugPrint("CharacterJoinedParty", character)
    local uuid = M.Osi.GetUUID(character)
    if uuid then
        if State.Session.Players and not State.Session.Players[uuid] then
            State.setupPlayer(uuid)
            State.setupPartyMembersHitpoints()
            if State.Settings.TurnBasedSwarmMode then
                Swarm.Listeners.onCharacterJoinedParty(uuid)
            else
                State.uncapMovementDistance(uuid)
                -- Pause.checkTruePauseParty()
            end
        end
        if M.Osi.IsSummon(uuid) == 1 then
            State.Session.Players[uuid].isFreshSummon = true
            local ownerUuid = Osi.CharacterGetOwner(uuid)
            if ownerUuid and not Utils.hasLoseControlStatus(uuid) then
                local ownerInitiativeRoll = TurnOrder.getInitiativeRoll(ownerUuid)
                if ownerInitiativeRoll then
                    TurnOrder.setInitiativeRoll(uuid, ownerInitiativeRoll)
                end
            end
        end
        if State.areAnyPlayersBrawling() then
            Roster.addBrawler(uuid)
        end
    end
end

local function onCharacterLeftParty(character)
    debugPrint("CharacterLeftParty", character)
    local uuid = M.Osi.GetUUID(character)
    if uuid then
        if State.Session.Players and State.Session.Players[uuid] then
            State.Session.Players[uuid] = nil
        end
        State.revertHitpoints(uuid)
        -- NB: can remove this??
        -- local level = M.Osi.GetRegion(uuid)
        -- if State.Session.Brawlers and State.Session.Brawlers[level] and State.Session.Brawlers[level][uuid] then
        --     State.Session.Brawlers[level][uuid] = nil
        -- end
    end
end

local function onRollResult(eventName, roller, rollSubject, resultType, isActiveRoll, criticality)
    debugPrint("RollResult", eventName, roller, rollSubject, resultType, isActiveRoll, criticality)
end

local function onDownedChanged(character, isDowned)
    local uuid = M.Osi.GetUUID(character)
    debugPrint("DownedChanged", character, isDowned, uuid)
    local player = State.Session.Players[uuid]
    if player then
        -- the game won't put a downed character in turn based mode, so pausing just them did nothing. Pause everyone
        -- with nobody left standing the pause had no one to put in turn based mode, so the game sat paused
        -- for good instead of reaching game over
        local someoneUp = false
        for other in pairs(State.Session.Players or {}) do
            if other ~= uuid and M.Osi.IsDead(other) == 0 and not M.Utils.isDowned(other) then
                someoneUp = true
                break
            end
        end
        if isDowned == 1 and someoneUp and State.Settings.AutoPauseOnDowned and player.isControllingDirectly and not Pause.isPartyInFTB() then
            local brawler = M.Roster.getBrawlerByUuid(uuid)
            if brawler and not brawler.isPaused then
                Pause.allEnterFTB()
            end
        end
        if isDowned == 0 then
            player.help, player.failedHelpers, player.skipHelpUntil = nil, nil, nil
        end
    end
    dispatch("onDownedChanged", uuid, isDowned)
end

-- thank u laughingleader
---@param component EsvStatusApplyEventOneFrameComponent
local function onServerStatusApplyEvent(_, _, component)
    -- the status entity can already be gone by the time a deferred create gets here
    local serverStatus = component.Status and component.Status.ServerStatus
    if State.Settings.LeaderboardEnabled and serverStatus then
        if component.StatusId == "HEAL" or serverStatus.Type == "HEAL" then
            if component.Target and component.Target.ServerCharacter then
                local statusHandle = serverStatus.StatusHandle
                for _, status in pairs(component.Target.ServerCharacter.StatusManager.Statuses) do
                    if status.StatusHandle == statusHandle and status.HealAmount and not M.Leaderboard.isExcludedHeal(status) then
                        -- spell heals like Lay On Hands carry no cause, the cast we saw for this story action has the caster
                        local healerUuid = status.CauseGUID
                        if (healerUuid == nil or healerUuid == Constants.NULL_UUID) and State.Session.StoryActionIDs[status.StoryActionID] then
                            healerUuid = State.Session.StoryActionIDs[status.StoryActionID].casterUuid
                        end
                        local targetUuid = component.Target.Uuid.EntityUuid
                        local targetMaxHp = component.Target.Health.MaxHp
                        local healAmount = (component.Target.Health.Hp == targetMaxHp) and status.HealAmount or math.min(status.HealAmount, targetMaxHp)
                        debugPrint("healed for", M.Utils.getDisplayName(healerUuid), M.Utils.getDisplayName(targetUuid), status.HealAmount, component.Target.Health.Hp, healAmount)
                        Leaderboard.updateHealing(healerUuid, targetUuid, healAmount)
                        if status.StoryActionID and State.Session.StoryActionIDs[status.StoryActionID] then
                            local spellName = State.Session.StoryActionIDs[status.StoryActionID].spellName
                            if spellName == "Target_TAD_TransfuseHealth" then
                                Leaderboard.updateDamage(healerUuid, healerUuid, healAmount)
                            end
                        end
                        break
                    end
                end
            end
        elseif component.StatusId == "QUIVERING_PALM_HP" then
            if component.Target and component.Target.ServerCharacter then
                local statusHandle = serverStatus.StatusHandle
                for _, status in pairs(component.Target.ServerCharacter.StatusManager.Statuses) do
                    if status.StatusHandle == statusHandle then
                        local casterUuid = status.CauseGUID
                        local targetUuid = component.Target.Uuid.EntityUuid
                        local targetInitialHp = component.Target.Health.Hp
                        if casterUuid and targetUuid and targetInitialHp then
                            Leaderboard.updateDamage(casterUuid, targetUuid, targetInitialHp)
                            Ext.Timer.WaitFor(1000, function ()
                                if M.Osi.IsDead(targetUuid) == 1 then
                                    Leaderboard.updateKills(casterUuid)
                                end
                            end)
                        end
                        break
                    end
                end
            end
        end
    end
end

local function onAttackedBy(defenderGuid, attackerGuid, attacker2, damageType, damageAmount, damageCause, storyActionID)
    debugPrint("AttackedBy", defenderGuid, attackerGuid, attacker2, damageType, damageAmount, damageCause, storyActionID)
    local attackerUuid = M.Osi.GetUUID(attackerGuid)
    local defenderUuid = M.Osi.GetUUID(defenderGuid)
    if attackerUuid ~= nil and defenderUuid ~= nil and M.Osi.IsCharacter(attackerUuid) == 1 and M.Osi.IsCharacter(defenderUuid) == 1 then
        if M.Utils.isToT() then
            Roster.addBrawler(attackerUuid)
            Roster.addBrawler(defenderUuid)
        end
        if M.Osi.IsPlayer(attackerUuid) == 1 then
            State.Session.PlayerCurrentTarget[attackerUuid] = defenderUuid
            if M.Osi.IsPlayer(defenderUuid) == 0 and damageAmount > 0 then
                State.Session.IsAttackingOrBeingAttackedByPlayer[defenderUuid] = attackerUuid
            end
        end
        if M.Osi.IsPlayer(defenderUuid) == 1 then
            if M.Osi.IsPlayer(attackerUuid) == 0 and damageAmount > 0 then
                State.Session.IsAttackingOrBeingAttackedByPlayer[attackerUuid] = defenderUuid
            end
        end
        Leaderboard.updateDamage(attackerUuid, defenderUuid, damageAmount)
    end
    if attackerUuid ~= nil then
        Actions.handleExtraAttacks(attackerUuid, defenderUuid, storyActionID, damageType, damageAmount)
    end
end

local function onKilledBy(defenderGuid, attackOwner, attackerGuid, storyActionID)
    debugPrint("KilledBy", defenderGuid, attackOwner, attackerGuid, storyActionID)
    -- NB: attackOwner for summons?
    local attackerUuid = M.Osi.GetUUID(attackerGuid)
    local defenderUuid = M.Osi.GetUUID(defenderGuid)
    Leaderboard.updateKills(attackerUuid)
    if State.Session.StoryActionIDs[storyActionID] then
        local spellName = State.Session.StoryActionIDs[storyActionID].spellName
        if spellName == "Target_PowerWordKill" or spellName == "Target_ATT_PowerWordKill" then
            Leaderboard.updateDamage(attackerUuid, defenderUuid, 100)
        end
    end
    State.Session.ExtraAttacksRemaining[attackerUuid] = nil
    State.Session.ExtraAttacksRemaining[defenderUuid] = nil
end

local function onSpellSyncTargeting(cast, _, _)
    dispatch("onSpellSyncTargeting", cast.SpellCastState)
end

local function onDestroySpellSyncTargeting(cast, _, _)
    dispatch("onDestroySpellSyncTargeting", cast.SpellCastState)
end

local function onSpellCastStateCreated(cast, _, _)
    if cast and cast.SpellCastState then
        dispatch("onSpellCastStateCreated", cast.SpellCastState)
    end
end

local function onSpellCastStateDestroyed(cast, _, _)
    if cast and cast.SpellCastState then
        dispatch("onSpellCastStateDestroyed", cast.SpellCastState)
    end
end

-- Capture the requestUuid of a registered action for this storyActionID, if there is one. Use `or` so that follow-up events sharing the same
-- storyActionID (e.g. the Target_Counterspell_Success metaspell that fires after a successful counter) don't clobber the original cast's
-- requestUuid -- the counterspell handler in onCastedSpell needs the original to look up and fail the right action precisely.
local function captureStoryActionRequestUuid(storyActionID, casterUuid, spellName)
    if State.Session.StoryActionIDs[storyActionID].requestUuid then
        return
    end
    local action = Actions.getActionInProgressByName(casterUuid, spellName)
    if action then
        State.Session.StoryActionIDs[storyActionID].requestUuid = action.requestUuid
    end
end

local function onUsingSpellOnTarget(casterGuid, targetGuid, spellName, spellType, spellElement, storyActionID)
    local casterUuid = M.Osi.GetUUID(casterGuid)
    local targetUuid = M.Osi.GetUUID(targetGuid)
    if casterUuid and targetUuid and spellName then
        -- debugPrint(M.Utils.getDisplayName(casterUuid), "UsingSpellOnTarget", M.Utils.getDisplayName(targetUuid), spellName, spellType, spellElement, storyActionID)
        if not State.Session.StoryActionIDs[storyActionID] then
            State.Session.StoryActionIDs[storyActionID] = {}
        end
        State.Session.StoryActionIDs[storyActionID].casterUuid = casterUuid
        State.Session.StoryActionIDs[storyActionID].spellName = spellName
        State.Session.StoryActionIDs[storyActionID].targetUuid = targetUuid
        captureStoryActionRequestUuid(storyActionID, casterUuid, spellName)
        -- NB: what other instakill effects are there? Word of Bhaal, chasms...?
        -- if spellName == "Target_PowerWordKill" or spellName == "Target_ATT_PowerWordKill" then
        --     Leaderboard.updateDamage(casterUuid, targetUuid, Osi.GetHitpoints(targetUuid))
        -- end
    end
end

local function onUsingSpellOnZoneWithTarget(casterGuid, targetGuid, spellName, spellType, spellElement, storyActionID)
    local casterUuid = M.Osi.GetUUID(casterGuid)
    local targetUuid = M.Osi.GetUUID(targetGuid)
    if casterUuid and targetUuid and spellName then
        -- debugPrint("UsingSpellOnZoneWithTarget", casterGuid, targetGuid, spell, spellType, spellElement, storyActionID)
        if not State.Session.StoryActionIDs[storyActionID] then
            State.Session.StoryActionIDs[storyActionID] = {}
        end
        State.Session.StoryActionIDs[storyActionID].casterUuid = casterUuid
        State.Session.StoryActionIDs[storyActionID].spellName = spellName
        State.Session.StoryActionIDs[storyActionID].targetUuid = targetUuid
        captureStoryActionRequestUuid(storyActionID, casterUuid, spellName)
        -- NB: what other instakill effects are there? Word of Bhaal, chasms...?
        -- if spellName == "Target_PowerWordKill" or spellName == "Target_ATT_PowerWordKill" then
        --     Leaderboard.updateDamage(casterUuid, targetUuid, Osi.GetHitpoints(targetUuid))
        -- end
    end
end

local function onUsingSpell(casterGuid, spellName, spellType, spellElement, storyActionID)
    -- debugPrint(M.Utils.getDisplayName(M.Osi.GetUUID(casterGuid)), "UsingSpell", casterGuid, spellName, spellType, spellElement, storyActionID)
    local casterUuid = M.Osi.GetUUID(casterGuid)
    if casterUuid and spellName then
        -- debugPrint("UsingSpell", casterGuid, targetGuid, spell, spellType, spellElement, storyActionID)
        if not State.Session.StoryActionIDs[storyActionID] then
            State.Session.StoryActionIDs[storyActionID] = {}
        end
        State.Session.StoryActionIDs[storyActionID].casterUuid = casterUuid
        State.Session.StoryActionIDs[storyActionID].spellName = spellName
        captureStoryActionRequestUuid(storyActionID, casterUuid, spellName)
    end
end

local function onCastedSpell(casterGuid, spellName, spellType, spellElement, storyActionID)
    local casterUuid = M.Osi.GetUUID(casterGuid)
    local actionInProgress = Actions.getActionInProgressByName(casterUuid, spellName)
    if actionInProgress then
        debugPrint(M.Utils.getDisplayName(casterUuid), "CastedSpell", casterGuid, spellName, spellType, spellElement, storyActionID)
        -- debugPrint("actionInProgress")
        -- debugDump(actionInProgress)
        local requestUuid = actionInProgress.requestUuid
        -- debugPrint("Spell cast succeeded! (CastedSpell)")
        Swarm.resumeTimers() -- for interrupts, does this need to be here?
        debugPrint("onCompleted onCastedSpell")
        local onCompleted = actionInProgress.onCompleted
        Actions.removeActionInProgress(casterUuid, requestUuid)
        if not State.Settings.HogwildMode and M.Osi.IsPlayer(casterUuid) == 0 then
            Resources.deductCastedSpell(casterUuid, spellName, requestUuid)
        end
        onCompleted(spellName)
    end
    if M.Utils.isCounterspell(spellName) then
        local originalCastInfo = State.Session.StoryActionIDs[storyActionID]
        if originalCastInfo and originalCastInfo.casterUuid and originalCastInfo.requestUuid then
            debugPrint("got counterspelled!", spellName, originalCastInfo.spellName, M.Utils.getDisplayName(originalCastInfo.targetUuid), M.Utils.getDisplayName(originalCastInfo.casterUuid))
            local originalAction = Actions.getActionInProgress(originalCastInfo.casterUuid, originalCastInfo.requestUuid)
            if originalAction then
                local onFailed = originalAction.onFailed
                Actions.removeActionInProgress(originalCastInfo.casterUuid, originalCastInfo.requestUuid)
                State.Session.StoryActionIDs[storyActionID] = {}
                onFailed("counterspelled")
            end
        end
    end
    Utils.checkDivineIntervention(spellName, casterUuid)
end

-- thank u Norb and Mazzle
local function onSpellCastFinishedEvent(cast, _, _)
    if cast and cast.SpellCastState and cast.SpellCastState.Caster and cast.ServerSpellCastState and cast.ServerSpellCastState.StoryActionId then
        -- _D(cast.SpellCastState)
        -- _D(cast.ServerSpellCastState)
        -- _D(cast:GetAllComponents())
        local casterUuid = cast.SpellCastState.Caster.Uuid.EntityUuid
        local requestUuid = cast.SpellCastState.SpellCastGuid
        local storyActionId = cast.ServerSpellCastState.StoryActionId
        local actionInProgress = Actions.getActionInProgress(casterUuid, requestUuid)
        if actionInProgress then
            debugPrint("SpellCastFinishedEvent", M.Utils.getDisplayName(casterUuid), cast.SpellCastOutcome.Result)
            local outcome = cast.SpellCastOutcome.Result
            local spellName = actionInProgress.spellName
            local onCompleted = actionInProgress.onCompleted
            local onFailed = actionInProgress.onFailed
            Actions.removeActionInProgress(casterUuid, requestUuid)
            if outcome == "None" then
                debugPrint("Spell cast succeeded")
                Swarm.resumeTimers() -- for interrupts, does this need to be here?
                debugPrint("onCompleted")
                if not State.Settings.HogwildMode and M.Osi.IsPlayer(casterUuid) == 0 then
                    Resources.deductCastedSpell(casterUuid, spellName, requestUuid)
                end
                onCompleted(spellName)
            else
                debugPrint("onFailed")
                onFailed(outcome)
            end
        end
    end
end

local function onCastSpellFailed(casterGuid, spellName, spellType, spellElement, storyActionID)
    debugPrint(M.Utils.getDisplayName(M.Osi.GetUUID(casterGuid)), "CastSpellFailed", casterGuid, spellName, spellType, spellElement, storyActionID)
end

-- One flag let any dialog ending (a combat bark, the inner one of two) restart the fight under a cutscene
-- that was still going, so it's a set of open dialogs now. Ambient barks don't stop anything.
local openDialogs = {}

local function onDialogStarted(dialog, instanceId)
    if tostring(dialog):find("_AD_", 1, true) then
        return
    end
    local first = next(openDialogs) == nil
    openDialogs[instanceId or dialog] = true
    State.Session.IsInDialog = true
    State.Session.DialogSince = Ext.Utils.MonotonicTime()
    if first then
        dispatch("onDialogStarted")
    end
end

local function onDialogEnded(dialog, instanceId)
    local key = instanceId or dialog
    if not openDialogs[key] then
        return
    end
    openDialogs[key] = nil
    if next(openDialogs) == nil then
        State.Session.IsInDialog = false
        dispatch("onDialogEnded")
    end
end

-- NB: get rid of this??
local function onStatusApplied(targetGuid, statusId, causeeGuid, storyActionId)
    dispatch("onStatusApplied", targetGuid, statusId)
end

local function onStatusRemoved(targetGuid, statusId, causeeGuid, storyActionId)
    dispatch("onStatusRemoved", targetGuid, statusId)
end

local function onDifficultyChanged(difficulty)
    debugPrint("DifficultyChanged", difficulty)
    Movement.setMovementSpeedThresholds()
end

local function onTeleportedToCamp(character)
    debugPrint("TeleportedToCamp", character)
    dispatch("onTeleportedToCamp", M.Osi.GetUUID(character))
end

local function onLevelUnloading(level)
    debugPrint("LevelUnloading", level)
    State.Session.Brawlers[level] = nil
end

local function onFlagSet(flag, speaker, dialogInstance)
    dispatch("onFlagSet", flag)
end

local function onLeveledUp(character)
    debugPrint("LeveledUp", character)
    if character ~= nil and M.Osi.IsPartyMember(character, 1) == 1 then
        Spells.buildSpellTable()
    end
end

local function onEntityEvent(characterGuid, eventUuid)
    -- only ours, story NPCs fire these several times a second and flood the log
    if State.Session.ActiveMovements[eventUuid] then
        debugPrint("EntityEvent", characterGuid, eventUuid)
        Movement.finishMovement(M.Osi.GetUUID(characterGuid), eventUuid, State.Session.ActiveMovements[eventUuid])
    end
end

local function onReactionInterruptActionNeeded(characterGuid)
    debugPrint("ReactionInterruptActionNeeded", characterGuid)
    dispatch("onReactionInterruptActionNeeded", M.Osi.GetUUID(characterGuid))
end

local function onServerInterruptUsed(entity, label, component)
    dispatch("onServerInterruptUsed", entity, label, component)
end

-- Engine-side reaction-interrupt loop circuit-breaker.  When an actor is mid-cast (we submitted a spell, the engine never fired the completion event)
-- and a reaction triggers (e.g. attack-of-opportunity) the engine wants to fire the reaction but can't fully commit, so it spins on ReactionInterruptUsed,
-- which can crash the game.  Force-fail the source's pending action(s) and end their turn so the engine can move forward.
local function forceFailReactionInterruptLoop(uuid)
    print("[REACTION_LOOP] threshold exceeded, force-failing", M.Utils.getDisplayName(uuid), uuid)
    State.Session.ReactionInterruptLoopDetected[uuid] = true
    local actions = State.Session.ActionsInProgress[uuid]
    if actions and next(actions) then
        for _, action in ipairs(actions) do
            if action.onFailed then
                action.onFailed("reaction interrupt loop")
            end
        end
        State.Session.ActionsInProgress[uuid] = {}
    end
    if State.Session.ActionSequenceFailsafeTimer and State.Session.ActionSequenceFailsafeTimer[uuid] and State.Session.ActionSequenceFailsafeTimer[uuid].timer then
        Ext.Timer.Cancel(State.Session.ActionSequenceFailsafeTimer[uuid].timer)
        State.Session.ActionSequenceFailsafeTimer[uuid] = nil
    end
    if State.Settings.TurnBasedSwarmMode then
        Swarm.setTurnComplete(uuid)
    end
end

local function onReactionInterruptUsed(characterGuid, reactionInterruptPrototypeId, isAutoTriggered)
    debugPrint("ReactionInterruptUsed", characterGuid, reactionInterruptPrototypeId, isAutoTriggered)
    local uuid = M.Osi.GetUUID(characterGuid)
    if uuid and not State.Session.ReactionInterruptLoopDetected[uuid] then
        State.Session.ReactionInterruptCount[uuid] = (State.Session.ReactionInterruptCount[uuid] or 0) + 1
        if State.Session.ReactionInterruptCount[uuid] > Constants.REACTION_INTERRUPT_LOOP_THRESHOLD then
            forceFailReactionInterruptLoop(uuid)
            return
        end
    end
    dispatch("onReactionInterruptUsed", uuid, isAutoTriggered)
end

local function onServerInterruptDecision()
    dispatch("onServerInterruptDecision")
end

local function stopListeners()
    cleanupAll()
    Quests.stopHalsinPortalEvent()
    for _, listener in pairs(State.Session.Listeners) do
        listener.stop(listener.handle)
    end
    State.Session.Listeners = {}
    -- nothing clears the memo caches without Tick, don't leave stale answers behind
    M.clear()
    Ext.ServerNet.BroadcastMessage("Brawl_ModEnabled", "0")
end

local osirisEvents = {
    {"LevelGameplayStarted", 2, onLevelGameplayStarted},
    {"CombatStarted", 1, onCombatStarted},
    {"CombatEnded", 1, onCombatEnded},
    {"CombatRoundStarted", 2, onCombatRoundStarted},
    {"EnteredCombat", 2, onEnteredCombat},
    {"LeftCombat", 2, onLeftCombat},
    {"TurnStarted", 1, onTurnStarted},
    {"TurnEnded", 1, onTurnEnded},
    {"Died", 1, onDied},
    {"Resurrected", 1, onResurrected},
    {"GainedControl", 1, onGainedControl},
    {"LeftForceTurnBased", 1, onLeftForceTurnBased},
    {"EnteredForceTurnBased", 1, onEnteredForceTurnBased},
    {"CharacterJoinedParty", 1, onCharacterJoinedParty},
    {"CharacterLeftParty", 1, onCharacterLeftParty},
    {"LeveledUp", 1, onLeveledUp},
    {"RollResult", 6, onRollResult},
    {"DownedChanged", 2, onDownedChanged},
    {"KilledBy", 4, onKilledBy},
    {"AttackedBy", 7, onAttackedBy},
    {"UsingSpellOnTarget", 6, onUsingSpellOnTarget},
    {"UsingSpellOnZoneWithTarget", 6, onUsingSpellOnZoneWithTarget},
    {"UsingSpell", 5, onUsingSpell},
    {"CastedSpell", 5, onCastedSpell},
    -- {"CastSpellFailed", 5, onCastSpellFailed},
    {"DialogStarted", 2, onDialogStarted, "before"},
    {"DialogEnded", 2, onDialogEnded},
    {"StatusApplied", 4, onStatusApplied},
    {"StatusRemoved", 4, onStatusRemoved},
    {"DifficultyChanged", 1, onDifficultyChanged},
    {"TeleportedToCamp", 1, onTeleportedToCamp},
    {"LevelUnloading", 1, onLevelUnloading},
    {"FlagSet", 3, onFlagSet},
    {"EntityEvent", 2, onEntityEvent},
    {"ReactionInterruptActionNeeded", 1, onReactionInterruptActionNeeded},
    {"ReactionInterruptUsed", 3, onReactionInterruptUsed},
}

-- {listener name, Ext.Entity function, component, handler}
local entityEvents = {
    {"ServerStatusApplyEvent", "OnCreateDeferred", "ServerStatusApplyEvent", onServerStatusApplyEvent},
    {"ServerInterruptUsed", "OnCreateDeferred", "ServerInterruptUsed", onServerInterruptUsed},
    {"UserReservedFor", "Subscribe", "UserReservedFor", onUserReservedFor},
    {"SpellSyncTargeting", "OnCreateDeferred", "SpellSyncTargeting", onSpellSyncTargeting},
    {"DestroySpellSyncTargeting", "OnDestroy", "SpellSyncTargeting", onDestroySpellSyncTargeting},
    {"SpellCastStateCreated", "OnCreateDeferred", "SpellCastState", onSpellCastStateCreated},
    {"SpellCastStateDestroyed", "OnDestroy", "SpellCastState", onSpellCastStateDestroyed},
    {"SpellCastFinishedEvent", "OnCreateDeferred", "SpellCastFinishedEvent", onSpellCastFinishedEvent},
    {"ClientControlCreated", "OnCreateDeferred", "ClientControl", onClientControlCreated},
    {"ClientControlDestroyed", "OnDestroy", "ClientControl", onClientControlDestroyed},
    {"ServerInterruptDecision", "OnSystemUpdate", "ServerInterruptDecision", onServerInterruptDecision},
}

local function startListeners()
    debugPrint("Starting listeners...")
    M.clear()
    local listeners = State.Session.Listeners
    listeners.Tick = {
        handle = Ext.Events.Tick:Subscribe(M.clear),
        stop = function (handle) Ext.Events.Tick:Unsubscribe(handle) end,
    }
    listeners.ResetCompleted = {
        handle = Ext.Events.ResetCompleted:Subscribe(onResetCompleted),
        stop = function (handle) Ext.Events.ResetCompleted:Unsubscribe(handle) end,
    }
    for _, event in ipairs(osirisEvents) do
        local name, arity, handler, timing = event[1], event[2], event[3], event[4]
        listeners[name] = {
            handle = Ext.Osiris.RegisterListener(name, arity, timing or "after", handler),
            stop = Ext.Osiris.UnregisterListener,
        }
    end
    for _, event in ipairs(entityEvents) do
        local name, register, component, handler = event[1], event[2], event[3], event[4]
        listeners[name] = {
            handle = Ext.Entity[register](component, handler),
            stop = Ext.Entity.Unsubscribe,
        }
    end
end

local function onMCMSettingSaved(payload)
    if payload and payload.modUUID == ModuleUUID and payload.settingId and Commands.MCMSettingSaved[payload.settingId] then
        Commands.MCMSettingSaved[payload.settingId](payload.value)
    end
end

-- with the mod off only these still do anything: turning it back on, settings and the menu
local allowedWhileOff = {
    ModToggle = true,
    ModeToggle = true,
    LeaderboardToggle = true,
    LeaderboardSetEnabled = true,
    RequestLoadouts = true,
    SaveLoadout = true,
    LoadLoadout = true,
    OverwriteLoadout = true,
    DeleteLoadout = true,
    RenameLoadout = true,
    SetSummonReactionMode = true,
    SetSharedCampChestAccess = true,
    SetCharacterArchetype = true,
}

local function onNetMessage(data)
    local name = data.Channel:match("^Brawl_(.+)")
    if name and Commands.NetMessage[name] and (State.Settings.ModEnabled or allowedWhileOff[name]) then
        Commands.NetMessage[name](data)
    end
end

local function onLevelStartedWhileOff()
    if not State.Settings.ModEnabled then
        State.resetPlayers()
        Ext.ServerNet.BroadcastMessage("Brawl_ModEnabled", "0")
        Ext.Timer.WaitFor(3000, function ()
            if not State.Settings.ModEnabled then
                Commands.modStatusMessage("Brawl is off. Turn it on in Mod Configuration Menu or with its toggle key (F11)", 8000)
            end
        end)
    end
end

local function startSession()
    if not State or not State.Settings then
        return Ext.Timer.WaitFor(250, startSession)
    end
    if State.Settings.ModEnabled then
        startListeners()
    else
        Ext.Osiris.RegisterListener("LevelGameplayStarted", 2, "after", onLevelStartedWhileOff)
    end
end

local function onSessionLoaded()
    -- listeners and timers can fire while the save is still loading, before onStarted
    M.memoizeAll()
    if Constants.DEBUG_LOGGING then
        Utils.startDebugLog()
    end
    Ext.Events.GameStateChanged:Subscribe(onGameStateChanged)
    if MCM then
        Ext.ModEvents.BG3MCM["MCM_Setting_Saved"]:Subscribe(onMCMSettingSaved)
        if State.Session.ModReenabled then
            MCM.Set("mod_enabled", true)
        end
    end
    Ext.Events.NetMessage:Subscribe(onNetMessage)
    startSession()
end

return {
    onCombatStarted = onCombatStarted,
    onStarted = onStarted,
    stopListeners = stopListeners,
    startListeners = startListeners,
    onSessionLoaded = onSessionLoaded,
}
