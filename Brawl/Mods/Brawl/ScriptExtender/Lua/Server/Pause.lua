local debugPrint = Utils.debugPrint
local debugDump = Utils.debugDump

-- who currently has true pause listeners, which party members we set CanJoinCombat 0 on,
-- and everyone we forced into turn based mode (so leaving the pause takes all of them back out)
local truePaused = {}
local noJoinCombat = {}
local forcedFTB = {}
local pausedCombat
local prepareEndListener

local function forceFTB(uuid)
    Osi.ForceTurnBasedMode(uuid, 1)
    forcedFTB[uuid] = true
end

-- whoever went down, died, or dropped off the roster during the pause is still stuck in it otherwise
local function releaseForcedFTB()
    for uuid in pairs(forcedFTB) do
        if Osi.IsInForceTurnBasedMode(uuid) == 1 then
            Osi.ForceTurnBasedMode(uuid, 0)
        end
    end
    forcedFTB = {}
end

local function isLocked(entity)
    debugPrint(entity.TurnBased.CanActInCombat, entity.TurnBased.HadTurnInCombat, entity.TurnBased.IsActiveCombatTurn)
    return entity.TurnBased.CanActInCombat and entity.TurnBased.HadTurnInCombat and not entity.TurnBased.IsActiveCombatTurn
end

local function unlock(entity)
    if entity and entity.Uuid then
        debugPrint("unlock", entity.Uuid.EntityUuid, isLocked(entity))
        -- debugDump(entity.TurnBased)
        entity.TurnBased.IsActiveCombatTurn = true
        entity:Replicate("TurnBased")
        local uuid = entity.Uuid.EntityUuid
        State.Session.FTBLockedIn[uuid] = false
        if State.Session.MovementQueue[uuid] then
            debugPrint("unloading movement queue for", uuid)
            if State.Session.TranslateChangedEventListeners[uuid] ~= nil then
                Ext.Entity.Unsubscribe(State.Session.TranslateChangedEventListeners[uuid])
                State.Session.TranslateChangedEventListeners[uuid] = nil
            end
            local moveTo = State.Session.MovementQueue[uuid]
            debugDump(moveTo)
            local function resumeAI()
                if State.Settings.TurnBasedSwarmMode then return end
                debugPrint(M.Utils.getDisplayName(uuid), "queued movement over, starting pulse action")
                local mover = M.Roster.getBrawlerByUuid(uuid)
                if mover and not mover.isPaused and (not State.isPlayerControllingDirectly(uuid) or State.Settings.FullAuto) then
                    RT.Timers.stopPulseAction(mover)
                    RT.Timers.startPulseAction(mover, 0)
                end
            end
            local eventUuid = Movement.moveToPosition(uuid, moveTo, false, resumeAI, resumeAI)
            -- rejoining the fight and control changes restart the pulse right after unpausing, and the AI took over the move
            local brawler = M.Roster.getBrawlerByUuid(uuid)
            if brawler then
                brawler.suppressPulseEventUuid = eventUuid
            end
            State.Session.QueuedMoves[uuid] = eventUuid
            State.Session.MovementQueue[uuid] = nil
        end
    end
end

local function lock(entity)
    if entity and entity.Uuid then
        local uuid = entity.Uuid.EntityUuid
        debugPrint("locking", uuid)
        Roster.disableLockedOnTarget(uuid)
        entity.TurnBased.IsActiveCombatTurn = false
        State.Session.FTBLockedIn[uuid] = true
    end
end

local function stopTruePause(entityUuid)
    truePaused[entityUuid] = nil
    if State.Session.TranslateChangedEventListeners[entityUuid] ~= nil then
        Ext.Entity.Unsubscribe(State.Session.TranslateChangedEventListeners[entityUuid])
        State.Session.TranslateChangedEventListeners[entityUuid] = nil
    end
    if State.Session.TurnBasedListeners[entityUuid] ~= nil then
        Ext.Entity.Unsubscribe(State.Session.TurnBasedListeners[entityUuid])
        State.Session.TurnBasedListeners[entityUuid] = nil
    end
    if prepareEndListener and not next(truePaused) then
        Ext.Entity.Unsubscribe(prepareEndListener)
        prepareEndListener = nil
    end
end

local function allEnterFTB()
    if State.Settings.TurnBasedSwarmMode or not State.Settings.ModEnabled then
        return
    end
    debugPrint("allEnterFTB")
    -- Out of combat: minimal FTB on party members, no pause machinery. Players
    -- can move around freely and the game's native FTB handles everything.
    if next(M.Roster.getBrawlers()) == nil then
        for uuid, _ in pairs(State.Session.Players) do
            if Osi.IsDead(uuid) == 0 and not Utils.isDowned(uuid) then
                forceFTB(uuid)
            end
        end
        return
    end
    -- Capture the currently controlled character per user BEFORE pulling anyone out of combat
    -- (leaving combat triggers GainedControl which resets the selection).  In MP each user has
    -- their own isControllingDirectly char; we want to restore each one independently.
    local selectedBeforePause = {}  -- {[userId] = uuid}
    for uuid, player in pairs(State.Session.Players) do
        if player.isControllingDirectly and player.userId then
            selectedBeforePause[player.userId] = uuid
        end
    end
    local narrativeCombatLabel
    if State.Session.CombatHelper then
        local combatGuid = M.Osi.CombatGetGuidFor(State.Session.CombatHelper)
        if combatGuid then
            narrativeCombatLabel = Utils.getNarrativeCombatLabel(combatGuid)
            Osi.PauseCombat(combatGuid)
            pausedCombat = combatGuid
        end
    end
    RT.Timers.pauseCombatRoundTimers()
    -- Stop pulse actions and pause resource refill timers for ALL brawlers
    for uuid, brawler in pairs(M.Roster.getBrawlers()) do
        RT.Timers.stopPulseAction(brawler)
        brawler.isPaused = true
        Utils.clearOsirisQueue(uuid)
        Resources.pauseActionResourcesRefillTimers(brawler)
        if State.Session.Players[uuid] and State.Session.AwaitingTarget[uuid] then
            Commands.setAwaitingTarget(uuid, false)
        end
        if M.Osi.IsPlayer(uuid) == 0 then
            forceFTB(uuid)
            if State.Settings.TruePause then
                Pause.startTruePause(uuid)
            end
        end
    end
    -- Put all party members into FTB; skip dead/downed.
    local pauseEntryExpiry = Ext.Utils.MonotonicTime() + 2000
    for uuid, player in pairs(State.Session.Players) do
        -- the walk they were on is gone now. Left in, a click during the pause queued the AI's old goal instead,
        -- and with nothing clicked they stood around after unpausing
        Movement.clearActiveMovements(uuid)
        player.help = nil
        if not player.isControllingDirectly or State.Settings.FullAuto then
            State.Session.LastClickPosition[uuid] = nil
        end
        if M.Osi.IsDead(uuid) == 0 and not M.Utils.isDowned(uuid) then
            if narrativeCombatLabel then
                Osi.PROC_GLO_NarrativeCombat_LeaveCombat(narrativeCombatLabel, uuid)
            end
            Osi.SetCanJoinCombat(uuid, 0)
            noJoinCombat[uuid] = true
            forceFTB(uuid)
            -- Proactively unlock so stale IsActiveCombatTurn=false from a prior midActionLock doesn't leave the character greyed-out on re-pause.
            local entity = Ext.Entity.Get(uuid)
            unlock(entity)
            -- Clear RequestedEndTurn: nextCombatRound sets it true on all party members at round-end (and onCombatRoundStarted clears it at the
            -- next round).  If pause lands in that window, the TurnBased listener will read it true -> flag all as FTB-ready -> engine shows End Turn
            -- popup / greys out players.
            if entity and entity.TurnBased and entity.TurnBased.RequestedEndTurn then
                entity.TurnBased.RequestedEndTurn = false
                entity:Replicate("TurnBased")
            end
            -- Clear any pending REACTION status: when pause interrupts a reaction-trigger event (e.g. ally takes a hit and offers a
            -- Shield reaction), the engine's reaction-prompt state gets stuck and greys out the character's hotbar.
            Osi.RemoveStatus(uuid, "REACTION")
            -- Flag every party member for the 2s skip window, not just those where SpellCastIsCasting.Cast is already present: some casts
            -- haven't materialized into Cast yet at pause entry (pre-prepare phase), but still fire SpellCastPrepareEndEvent during FTB and
            -- lock the character. Also covers reactions (e.g. Divine Allegiance) that the engine auto-fires post-pause.
            State.Session.PreExistingCastAtPause[uuid] = pauseEntryExpiry
            if State.Settings.TruePause then
                Pause.startTruePause(uuid)
            end
        end
    end
    -- Restore each user's pre-pause selection once FTB is ready (consumed in
    -- RT.onEnteredForceTurnBased).  Stored as {[userId] = uuid}.
    if next(selectedBeforePause) then
        State.Session.PendingSelectCharOnFTB = selectedBeforePause
        debugDump(selectedBeforePause)
    end
    -- During-pause selection tracking; allExitFTB filters unpause-cycle GainedControls via 200ms recency.
    State.Session.FTBSelectionTrack = {}
    local trackInitAt = Ext.Utils.MonotonicTime()
    for uid, u in pairs(selectedBeforePause) do
        State.Session.FTBSelectionTrack[uid] = {
            current = u,
            currentAt = trackInitAt,
            previous = nil,
        }
    end
end

-- anyone who went down, died or left the party during the pause still needs this back
local function restoreCanJoinCombat()
    for uuid in pairs(noJoinCombat) do
        Osi.SetCanJoinCombat(uuid, 1)
    end
    noJoinCombat = {}
end

local function allExitFTB()
    if State.Settings.TurnBasedSwarmMode or not State.Settings.ModEnabled then
        return
    end
    debugPrint("allExitFTB")
    State.Session.PreExistingCastAtPause = {}
    -- drop every true pause listener before touching TurnBased below, otherwise those writes fire the
    -- listeners and can land right back in here. Also catches brawlers that died or left during the pause
    local paused = {}
    for uuid in pairs(truePaused) do
        table.insert(paused, uuid)
    end
    for _, uuid in ipairs(paused) do
        stopTruePause(uuid)
    end
    -- APoCSScheduled cleared by RT.onCombatEnded only -- manual unpause shouldn't re-arm on mid-fight combat-GUID flicker.
    -- Out of combat: minimal FTB exit on party members, mirroring allEnterFTB.
    if next(M.Roster.getBrawlers()) == nil then
        for uuid, _ in pairs(State.Session.Players) do
            if Osi.IsDead(uuid) == 0 and not Utils.isDowned(uuid) then
                Osi.ForceTurnBasedMode(uuid, 0)
            end
        end
        releaseForcedFTB()
        restoreCanJoinCombat()
        return
    end
    -- Capture per-user selection BEFORE exiting FTB; if last during-pause GainedControl is within
    -- LATE_SELECTION_WINDOW_MS, treat it as an unpause-induced engine cycle and use previous instead.
    local selectedDuringPause = {}
    local LATE_SELECTION_WINDOW_MS = 200
    local nowMs = Ext.Utils.MonotonicTime()
    if State.Session.FTBSelectionTrack and next(State.Session.FTBSelectionTrack) then
        for userId, track in pairs(State.Session.FTBSelectionTrack) do
            local age = nowMs - (track.currentAt or 0)
            if age < LATE_SELECTION_WINDOW_MS and track.previous then
                selectedDuringPause[userId] = track.previous
                debugPrint("[allExitFTB] late selection, using previous", userId, age, track.previous, track.current)
            elseif track.current then
                selectedDuringPause[userId] = track.current
            end
        end
    else
        for uuid, player in pairs(State.Session.Players) do
            if player.isControllingDirectly and player.userId then
                selectedDuringPause[player.userId] = uuid
            end
        end
    end
    State.Session.FTBSelectionTrack = nil
    -- Track which characters have queued movements before we start unpausing
    local hasQueuedMovement = {}
    for uuid, _ in pairs(State.Session.MovementQueue) do
        hasQueuedMovement[uuid] = true
    end
    local combatGuid, narrativeCombatLabel
    -- Unpause NPC brawlers
    for uuid, brawler in pairs(M.Roster.getBrawlers()) do
        if not combatGuid then
            combatGuid = brawler.combatGuid
            narrativeCombatLabel = Utils.getNarrativeCombatLabel(combatGuid)
        end
        if M.Osi.IsPlayer(uuid) == 0 then
            brawler.isPaused = false
            Resources.resumeActionResourcesRefillTimers(brawler)
            unlock(Ext.Entity.Get(uuid))
            Osi.ForceTurnBasedMode(uuid, 0)
            RT.joinCombat(uuid)
            if narrativeCombatLabel then
                Osi.PROC_GLO_NarrativeCombat_JoinCombat(narrativeCombatLabel, uuid)
            end
            local entity = Ext.Entity.Get(uuid)
            if entity and entity.TurnBased then
                entity.TurnBased.HadTurnInCombat = true
                entity.TurnBased.RequestedEndTurn = true
                entity.TurnBased.TurnActionsCompleted = true
                entity:Replicate("TurnBased")
            end
            RT.Timers.startPulseAction(brawler, 0)
        end
    end
    -- Unpause all party members (skip dead/downed - they never entered FTB via allEnterFTB)
    for uuid, _ in pairs(State.Session.Players) do
        if M.Osi.IsDead(uuid) == 0 and not M.Utils.isDowned(uuid) then
            unlock(Ext.Entity.Get(uuid))
            Osi.ForceTurnBasedMode(uuid, 0)
            Osi.SetCanJoinCombat(uuid, 1)
            noJoinCombat[uuid] = nil
            if narrativeCombatLabel then
                Osi.PROC_GLO_NarrativeCombat_JoinCombat(narrativeCombatLabel, uuid)
            end
            local entity = Ext.Entity.Get(uuid)
            if entity and entity.TurnBased then
                entity.TurnBased.IsActiveCombatTurn = true
                entity.TurnBased.HadTurnInCombat = false
                entity.TurnBased.RequestedEndTurn = false
                entity.TurnBased.TurnActionsCompleted = false
                entity:Replicate("TurnBased")
            end
            local brawler = Roster.getBrawlerByUuid(uuid)
            if brawler then
                brawler.isPaused = false
                Resources.resumeActionResourcesRefillTimers(brawler)
                if not State.isPlayerControllingDirectly(uuid) or State.Settings.FullAuto then
                    if not hasQueuedMovement[uuid] then
                        RT.Timers.startPulseAction(brawler, 0)
                    else
                        debugPrint(M.Utils.getDisplayName(uuid), "delaying pulse action for queued movement")
                    end
                end
            end
        end
    end
    releaseForcedFTB()
    restoreCanJoinCombat()
    -- Resume underlying combat. Helper may have lost its combat (e.g. during APoCS-induced combat churn);
    -- skip in that case rather than crashing on Osi.ResumeCombat(nil).
    pausedCombat = nil
    if State.Session.CombatHelper then
        local helperCombat = M.Osi.CombatGetGuidFor(State.Session.CombatHelper)
        if helperCombat then
            Osi.ResumeCombat(helperCombat)
        end
    end
    TurnOrder.setPlayersSwarmGroup()
    if next(selectedDuringPause) then
        State.Session.PendingSelectCharOnLeftFTB = selectedDuringPause
    end
    if not combatGuid and State.Session.CombatHelper then
        combatGuid = M.Osi.CombatGetGuidFor(State.Session.CombatHelper)
    end
    if combatGuid then
        RT.Timers.resumeCombatRoundTimer(combatGuid)
    end
    Movement.resumeTimers()
    -- Process any deferred left-combat removals from during FTB
    if State.Session.PendingLeftCombat and next(State.Session.PendingLeftCombat) then
        local level = M.Osi.GetRegion(M.Osi.GetHostCharacter())
        for uuid, _ in pairs(State.Session.PendingLeftCombat) do
            if M.Roster.getBrawlerByUuid(uuid) then
                Roster.removeBrawler(level, uuid)
            end
        end
        State.Session.PendingLeftCombat = {}
        Roster.checkForEndOfBrawl(level)
    end
end

local function cancelQueuedMovement(uuid)
    if State.Session.MovementQueue[uuid] ~= nil and Osi.IsInForceTurnBasedMode(uuid) == 1 then
        local entity = Ext.Entity.Get(uuid)
        if entity and entity.TurnBased then
            State.Session.FTBLockedIn[uuid] = entity.TurnBased.RequestedEndTurn
        end
        State.Session.MovementQueue[uuid] = nil
        Movement.resumeTimers()
        Swarm.resumeTimers()
    end
end

local function midActionLock(entity)
    if entity and entity.Uuid and entity.Uuid.EntityUuid then
        debugPrint("midActionLock", M.Utils.getDisplayName(entity.Uuid.EntityUuid))
        if entity.SpellCastIsCasting and entity.SpellCastIsCasting.Cast then
            local spellCastState = entity.SpellCastIsCasting.Cast.SpellCastState
            debugPrint("got spellcast state")
            if spellCastState and spellCastState.Targets then
                local target = spellCastState.Targets[1]
                if target and (target.Position or target.Target) then
                    lock(entity)
                    State.Session.MovementQueue[entity.Uuid.EntityUuid] = nil
                    Movement.pauseTimers()
                    Swarm.pauseTimers()
                end
            end
        end
    end
end

-- same answer as FTBParticipant.field_18, without SE's deprecation warning for the unnamed field
local function isInFTB(entity)
    return entity.Uuid ~= nil and M.Osi.IsInForceTurnBasedMode(entity.Uuid.EntityUuid) == 1
end

local function isFTBAllLockedIn()
    for uuid, _ in pairs(State.Session.Players) do
        if not State.Session.FTBLockedIn[uuid] and M.Osi.IsDead(uuid) == 0 and not M.Utils.isDowned(uuid) then
            return false
        end
    end
    return true
end

local function isActionFinalized(entity)
    return entity.SpellCastIsCasting and entity.SpellCastIsCasting.Cast and entity.SpellCastIsCasting.Cast.SpellCastState
end

local function startTurnBasedListener(entityUuid)
    if State.Session.TurnBasedListeners[entityUuid] ~= nil then
        Ext.Entity.Unsubscribe(State.Session.TurnBasedListeners[entityUuid])
        State.Session.TurnBasedListeners[entityUuid] = nil
    end
    State.Session.TurnBasedListeners[entityUuid] = Ext.Entity.Subscribe("TurnBased", function (caster, _, _)
        -- NB: requested end turn isn't the only thing that can change here...
        if truePaused[entityUuid] and caster and caster.TurnBased then
            State.Session.FTBLockedIn[entityUuid] = caster.TurnBased.RequestedEndTurn
            if isFTBAllLockedIn() then
                allExitFTB()
            end
        end
    end, Ext.Entity.Get(entityUuid))
end

local function startTranslateChangedEventListener(entityUuid)
    if State.Session.TranslateChangedEventListeners[entityUuid] ~= nil then
        Ext.Entity.Unsubscribe(State.Session.TranslateChangedEventListeners[entityUuid])
        State.Session.TranslateChangedEventListeners[entityUuid] = nil
    end
    -- NB: need to account for already-in-motion NPCs also
    State.Session.TranslateChangedEventListeners[entityUuid] = Ext.Entity.OnCreateDeferred("TranslateChangedEvent", function (movingEntity, _, _)
        if movingEntity.Uuid and movingEntity.Uuid.EntityUuid and isInFTB(movingEntity) then
            local uuid = movingEntity.Uuid.EntityUuid
            debugPrint(M.Utils.getDisplayName(uuid), "movement while paused")
            local activeMovement = Movement.getActiveMovement(uuid)
            debugPrint(M.Utils.getDisplayName(uuid), "ActiveMovement")
            debugDump(activeMovement)
            debugPrint(M.Utils.getDisplayName(uuid), "LastClickPosition")
            debugDump(State.Session.LastClickPosition[uuid])
            local goalPosition
            if activeMovement and activeMovement.goalPosition then
                goalPosition = activeMovement.goalPosition
            elseif State.Session.LastClickPosition[uuid] and State.Session.LastClickPosition[uuid].position then
                goalPosition = State.Session.LastClickPosition[uuid].position
            end
            if goalPosition then
                lock(movingEntity)
                Movement.findPathToPosition(uuid, goalPosition, function (err, validPosition)
                    if err then
                        return Utils.showNotification(uuid, err)
                    end
                    debugPrint("found path (valid)", validPosition[1], validPosition[2], validPosition[3])
                    State.Session.MovementQueue[uuid] = {validPosition[1], validPosition[2], validPosition[3]}
                end)
            end
        end
    end, Ext.Entity.Get(entityUuid))
end

-- One listener for everyone: the event lives on the cast entity, not the caster, so it can't be filtered per entity
local function onSpellCastPrepareEnd(cast, _, _)
    if not (cast.SpellCastState and cast.SpellCastState.Caster and cast.SpellCastState.Caster.Uuid) then
        return
    end
    local caster = cast.SpellCastState.Caster
    local entityUuid = caster.Uuid.EntityUuid
    if not truePaused[entityUuid] then
        return
    end
    debugPrint("SpellCastPrepareEndEvent", entityUuid)
    if isInFTB(caster) and isActionFinalized(caster) and not isLocked(caster) then
        local spellName = cast.SpellCastState.SpellId and cast.SpellCastState.SpellId.OriginatorPrototype
        local spell = spellName and M.Spells.getSpellByName(spellName)
        -- Fallback reaction detection: some reaction spells (e.g.
        -- Target_DivineAllegiance) have empty UseCosts so our
        -- isReaction flag is false for them. The engine applies
        -- the REACTION status to the caster while the reaction is
        -- resolving; treat that as a reaction cast and skip lock.
        local hasReactionStatus = false
        if caster.ServerCharacter and caster.ServerCharacter.StatusManager
                and caster.ServerCharacter.StatusManager.Statuses then
            for _, status in ipairs(caster.ServerCharacter.StatusManager.Statuses) do
                if status.StatusId == "REACTION" then
                    hasReactionStatus = true
                    break
                end
            end
        end
        debugPrint("[ReactionCheck]", entityUuid, spellName, spell and spell.isReaction, spell and spell.isBonusAction, hasReactionStatus)
        -- Reactions (e.g. Divine Allegiance, Shield) can be engine-fired automatically; locking can strand the character greyed-out mid-reaction.
        if (spell and spell.isReaction) or hasReactionStatus then
            return
        end
        if State.Settings.NoFreezeOnBonusActionsDuringPause and spell and spell.isBonusAction and M.Osi.IsPartyMember(entityUuid, 1) == 1 then
            return
        end
        -- If this is the tail-end of a cast that was already in flight when pause hit (flagged in allEnterFTB), let it
        -- complete without locking. 2s expiry handles the case where the event never fires for this cast.
        local expiry = State.Session.PreExistingCastAtPause[entityUuid]
        if expiry and Ext.Utils.MonotonicTime() < expiry then
            State.Session.PreExistingCastAtPause[entityUuid] = nil
            return
        end
        midActionLock(caster)
    end
end

-- NB: sometimes ClientControl isn't a valid marker and we end up with 2 characters both marked as directly controlled, so things like cancel queue movement break
local function startTruePause(entityUuid)
    -- eoc::ActionResourcesComponent: Replicated
    -- eoc::spell_cast::TargetsChangedEventOneFrameComponent: Created
    -- eoc::spell_cast::PreviewEndEventOneFrameComponent: Created
    -- eoc::TurnBasedComponent: Replicated (all characters)
    -- movement only triggers ActionResources
    --      only pay attention to this if it doesn't occur after a spellcastmovement
    -- move-then-act triggers SpellCastMovement, (TurnBased?), ActionResources
    --      if SpellCastMovement triggered, then ignore the next action resources trigger
    -- act (incl. jump) triggers SpellCastMovement, (TurnBased?)
    if M.Utils.isAliveAndCanFight(entityUuid) then
        debugPrint("startTruePause", entityUuid, M.Utils.getDisplayName(entityUuid))
        Utils.clearOsirisQueue(entityUuid)
        truePaused[entityUuid] = true
        startTurnBasedListener(entityUuid)
        startTranslateChangedEventListener(entityUuid)
        if not prepareEndListener then
            prepareEndListener = Ext.Entity.OnCreateDeferred("SpellCastPrepareEndEvent", onSpellCastPrepareEnd)
        end
    end
end

local function queueSingleCompanionAIActions(uuid)
    if State.Settings.CompanionAIEnabled and State.Session.Players and State.Session.Players[uuid] then
        debugPrint(M.Utils.getDisplayName(uuid), "queueSingleCompanionAIActions")
        local player = State.Session.Players[uuid]
        local brawler = M.Roster.getBrawlerByUuid(uuid)
        if brawler and M.Utils.isAliveAndCanFight(uuid) and (not player.isControllingDirectly or State.Settings.FullAuto) and M.Utils.canAct(uuid) then
            local entity = Ext.Entity.Get(uuid)
            if State.Settings.TurnBasedSwarmMode then
                if entity and entity.TurnBased and entity.TurnBased.IsActiveCombatTurn and not entity.TurnBased.RequestedEndTurn then
                    State.Session.QueuedCompanionAIAction[uuid] = true
                    debugPrint(player.displayName, "queue action (swarm)")
                    Swarm.swarmAction(brawler)
                end
            else
                debugPrint(player.displayName, "queue action (ftb)", isInFTB(entity), not isLocked(entity))
                if isInFTB(entity) and not isLocked(entity) then
                    AI.act(brawler, false, _D, _D, _D)
                end
            end
        end
    end
end

local function queueCompanionAIActions()
    if State.Settings.CompanionAIEnabled and State.Session.Players then
        debugPrint("queueCompanionAIActions")
        for uuid, _ in pairs(State.Session.Players) do
            queueSingleCompanionAIActions(uuid)
        end
    end
end

local function isPartyInFTB()
    if State.Session.Players then
        for uuid, _ in pairs(State.Session.Players) do
            if M.Osi.IsInForceTurnBasedMode(uuid) == 1 then
                return true
            end
        end
    end
    return false
end

local function checkTruePauseParty()
    debugPrint("checkTruePauseParty")
    local players = State.Session.Players
    if players then
        if State.Settings.TruePause then
            for uuid, _ in pairs(players) do
                if Osi.IsInForceTurnBasedMode(uuid) == 1 then
                    startTruePause(uuid)
                else
                    stopTruePause(uuid)
                end
            end
        else
            for uuid, _ in pairs(players) do
                stopTruePause(uuid)
                unlock(Ext.Entity.Get(uuid))
            end
        end
    end
end

-- the mod is being turned off: nothing would take anyone back out of the pause after this
local function releaseAll()
    local paused = {}
    for uuid in pairs(truePaused) do
        table.insert(paused, uuid)
    end
    for _, uuid in ipairs(paused) do
        stopTruePause(uuid)
    end
    releaseForcedFTB()
    restoreCanJoinCombat()
    State.Session.PreExistingCastAtPause = {}
    State.Session.FTBSelectionTrack = nil
    if pausedCombat then
        Osi.ResumeCombat(pausedCombat)
        pausedCombat = nil
    end
end

return {
    isInFTB = isInFTB,
    forceFTB = forceFTB,
    releaseAll = releaseAll,
    isLocked = isLocked,
    allEnterFTB = allEnterFTB,
    allExitFTB = allExitFTB,
    cancelQueuedMovement = cancelQueuedMovement,
    startTruePause = startTruePause,
    queueSingleCompanionAIActions = queueSingleCompanionAIActions,
    queueCompanionAIActions = queueCompanionAIActions,
    isPartyInFTB = isPartyInFTB,
    checkTruePauseParty = checkTruePauseParty,
    midActionLock = midActionLock,
    lock = lock,
    unlock = unlock,
}
