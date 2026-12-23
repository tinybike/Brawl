local debugPrint = Utils.debugPrint
local debugDump = Utils.debugDump
local noop = Utils.noop
local startChunk
local advance
local singleCharacterTurn
local useRemainingActions
local useExtraAttacks
local advanceSlots

-- A swarm "run" is one batch of enemies taking their turn together, split into chunks that go one after another.
-- While it's going it lives in State.Session.SwarmRun:
--   {actors = {uuid, ...}, chunks = {{[uuid] = brawler}, ...}, chunk = n, chunkTimer = handle,
--    delays = {[uuid] = handle}, failsafes = {[uuid] = handle}, isBeforePlayer = bool}
-- Callbacks hang on to the run they started under, so a late callback from an old run can't touch a new one.
-- With PlayersGoTogether off, State.Session.SwarmSlots = {list = slots, cursor = n} walks the round's turn order.
-- SwarmTurnActive and SwarmActors just mirror the current run for code outside this file.

local function isExcludedFromSwarmAI(uuid)
    return (M.Osi.GetActiveArchetype(uuid) == "dragon") or M.Utils.isExcludedEnemyTier(uuid)
end

local function isControlledByDefaultAI(uuid)
    return M.Swarm.isExcludedFromSwarmAI(uuid) or M.Utils.isActiveCombatTurn(uuid)
end

local function getNumExcluded(swarmActors)
    local numExcluded = 0
    for _, uuid in ipairs(swarmActors) do
        if M.Swarm.isExcludedFromSwarmAI(uuid) then
            numExcluded = numExcluded + 1
        end
    end
    return numExcluded
end

local function getChunkTimeout(swarmActors)
    return math.floor(State.Settings.SwarmTurnTimeout*1000)
end

local function cancelActionSequenceFailsafeTimer(uuid)
    local failsafe = State.Session.ActionSequenceFailsafeTimer[uuid]
    if failsafe then
        if failsafe.timer then
            Ext.Timer.Cancel(failsafe.timer)
        end
        State.Session.ActionSequenceFailsafeTimer[uuid] = nil
    end
end

local function cancelActionTimers(swarmActors)
    if not State.Settings.TurnBasedSwarmMode then
        return
    end
    debugPrint("cancelActionTimers", swarmActors)
    if swarmActors then
        for _, uuid in ipairs(swarmActors) do
            cancelActionSequenceFailsafeTimer(uuid)
            State.Session.ActionsInProgress[uuid] = {}
        end
    else
        for _, failsafe in pairs(State.Session.ActionSequenceFailsafeTimer) do
            if failsafe.timer then
                Ext.Timer.Cancel(failsafe.timer)
            end
        end
        State.Session.ActionSequenceFailsafeTimer = {}
        State.Session.ActionsInProgress = {}
    end
end

local function clearRunTimers(run, uuid)
    if run.delays[uuid] then
        Ext.Timer.Cancel(run.delays[uuid])
        run.delays[uuid] = nil
    end
    if run.failsafes[uuid] then
        Ext.Timer.Cancel(run.failsafes[uuid])
        run.failsafes[uuid] = nil
    end
end

local function stopRunTimers(run)
    if run.chunkTimer then
        Ext.Timer.Cancel(run.chunkTimer)
        run.chunkTimer = nil
    end
    for _, timer in pairs(run.delays) do
        Ext.Timer.Cancel(timer)
    end
    for _, timer in pairs(run.failsafes) do
        Ext.Timer.Cancel(timer)
    end
    run.delays = {}
    run.failsafes = {}
end

-- tear a run down without moving on to whatever comes next
local function stopRun(run)
    stopRunTimers(run)
    cancelActionTimers(run.actors)
    for _, uuid in ipairs(run.actors) do
        Movement.clearActiveMovements(uuid)
    end
    if State.Session.SwarmRun == run then
        State.Session.SwarmRun = nil
        State.Session.SwarmTurnActive = false
        State.Session.SwarmActors = nil
    end
end

local function cancelTimers(swarmActors)
    if not State.Settings.TurnBasedSwarmMode then
        return
    end
    local run = State.Session.SwarmRun
    if run then
        if swarmActors then
            stopRunTimers(run)
        else
            stopRun(run)
        end
    end
    cancelActionTimers(swarmActors)
end

local function setTimersPaused(paused)
    if not State.Settings.TurnBasedSwarmMode then
        return
    end
    local apply = paused and Ext.Timer.Pause or Ext.Timer.Resume
    local run = State.Session.SwarmRun
    if run then
        if run.chunkTimer then
            apply(run.chunkTimer)
        end
        -- the stagger and per-enemy failsafe count down too, a reaction prompt shouldn't eat them
        for _, timer in pairs(run.delays) do
            apply(timer)
        end
        for _, timer in pairs(run.failsafes) do
            apply(timer)
        end
    end
    for _, failsafe in pairs(State.Session.ActionSequenceFailsafeTimer) do
        if failsafe.timer then
            apply(failsafe.timer)
        end
    end
end

local function resumeTimers()
    setTimersPaused(false)
end

local function pauseTimers()
    setTimersPaused(true)
end

local function resetChunkState()
    if State.Session.SwarmRun then
        stopRun(State.Session.SwarmRun)
    end
end

local function setTurnComplete(uuid)
    if State.Session.QueuedCompanionAIAction[uuid] then
        State.Session.QueuedCompanionAIAction[uuid] = false
    end
    -- If Larian is currently controlling this NPC, don't touch TurnBased flags
    -- Let Larian finish naturally; onTurnEnded will handle completion
    -- Always set flags for player characters (companion AI needs turns to end)
    if M.Osi.IsPartyMember(uuid, 1) == 1 or not M.Utils.isActiveCombatTurn(uuid) then
        local entity = Ext.Entity.Get(uuid)
        if entity and entity.TurnBased then
            debugPrint("Setting turn complete", uuid)
            entity.TurnBased.RequestedEndTurn = true
            if M.Osi.IsPartyMember(uuid, 1) == 0 then
                entity.TurnBased.HadTurnInCombat = true
                entity.TurnBased.TurnActionsCompleted = true
                entity.TurnBased.ActedThisRoundInCombat = true
            end
            entity:Replicate("TurnBased")
        end
    else
        debugPrint("Larian controlling, skipping TurnBased flags", uuid)
    end
    if M.Osi.IsPartyMember(uuid, 1) == 0 then
        State.Session.SwarmTurnComplete[uuid] = true
        if State.Session.SwarmRun then
            clearRunTimers(State.Session.SwarmRun, uuid)
        end
    end
    cancelActionTimers({uuid})
end

local function unsetTurnComplete(uuid)
    local entity = Ext.Entity.Get(uuid)
    if entity and entity.TurnBased then
        debugPrint("Unsetting turn complete", uuid)
        entity.TurnBased.RequestedEndTurn = false
        entity.TurnBased.HadTurnInCombat = false
        entity.TurnBased.TurnActionsCompleted = false
        entity.TurnBased.ActedThisRoundInCombat = false
        entity:Replicate("TurnBased")
        if M.Osi.IsPartyMember(uuid, 1) == 0 then
            State.Session.SwarmTurnComplete[uuid] = false
        end
        -- Resources.restoreActionResource(entity, "Movement")
    end
end

local function getEnemyList(isBeforePlayer)
    local enemyList = {}
    local excludedEnemyList = {}
    local combatEntity = Utils.getCombatEntity()
    if combatEntity and combatEntity.TurnOrder and combatEntity.TurnOrder[Constants.TURN_GROUPS] then
        local playerGroupFound = false
        for i, group in ipairs(combatEntity.TurnOrder[Constants.TURN_GROUPS]) do
            if group.IsPlayer then
                debugPrint("got to player group", i)
                playerGroupFound = true
            elseif group.Members and #group.Members > 0 then
                for _, member in ipairs(group.Members) do
                    local uuid = member.Entity and member.Entity.Uuid and member.Entity.Uuid.EntityUuid
                    if uuid and M.Osi.IsCharacter(uuid) == 1 and M.Roster.getBrawlerByUuid(uuid) and Osi.IsDead(uuid) == 0 then
                        if isBeforePlayer then
                            if playerGroupFound then
                                table.insert(excludedEnemyList, uuid)
                            else
                                table.insert(enemyList, uuid)
                            end
                        else
                            if playerGroupFound then
                                table.insert(enemyList, uuid)
                            else
                                table.insert(excludedEnemyList, uuid)
                            end
                        end
                    end
                end
            end
        end
    end
    if Constants.DEBUG_LOGGING then
        debugPrint("got enemy list", isBeforePlayer)
        for i, uuid in ipairs(enemyList) do
            debugPrint(i, uuid, M.Utils.getDisplayName(uuid))
        end
        debugPrint("got excluded enemy list", isBeforePlayer)
        for i, uuid in ipairs(excludedEnemyList) do
            debugPrint(i, uuid, M.Utils.getDisplayName(uuid))
        end
    end
    return enemyList, excludedEnemyList
end

local function setAllPlayerTurnsComplete()
    debugPrint("setAllPlayerTurnsComplete")
    for uuid, _ in pairs(State.Session.Players) do
        setTurnComplete(uuid)
    end
end

local function unsetAllEnemyTurnsComplete()
    debugPrint("unsetAllEnemyTurnsComplete")
    for uuid, _ in pairs(M.Roster.getBrawlers()) do
        if M.Osi.IsPartyMember(uuid, 1) == 0 then
            unsetTurnComplete(uuid)
        end
    end
end

local function unsetEnemyTurnsComplete(uuids)
    debugPrint("unsetEnemyTurnsComplete")
    for _, uuid in ipairs(uuids) do
        unsetTurnComplete(uuid)
    end
end

-- Dead counts as done: a corpse never fires TurnEnded, so waiting on it would stall the swarm.
local function isChunkDone(chunk)
    for uuid in pairs(chunk) do
        if not State.Session.SwarmTurnComplete[uuid] and Osi.IsDead(uuid) == 0 then
            return false
        end
    end
    return true
end

local function finishRun(run)
    debugPrint("swarm run finished", #run.actors)
    for _, uuid in ipairs(run.actors) do
        State.Session.SwarmTurnComplete[uuid] = false
        -- so nothing they still had queued fires during the player turn
        Utils.clearOsirisQueue(uuid)
    end
    stopRun(run)
    if State.Session.SwarmCurrentRoundMode == false then
        advanceSlots()
    elseif State.Session.SwarmCurrentRoundMode == true and run.isBeforePlayer == false then
        -- True->false transition: restore naturals at end-of-round so engine sees them for next round's Groups.
        if not State.Settings.PlayersGoTogether then
            TurnOrder.restoreNaturalInitiative()
        end
    end
end

-- The one place a run moves forward: next chunk once the current one is done, finish once out of chunks.
advance = function (run)
    if State.Session.SwarmRun ~= run then
        return
    end
    while run.chunks[run.chunk] and isChunkDone(run.chunks[run.chunk]) do
        startChunk(run, run.chunk + 1)
    end
    if not run.chunks[run.chunk] then
        finishRun(run)
    end
end

local function completeFor(run, uuid)
    if State.Session.SwarmRun ~= run then
        return
    end
    if not M.Swarm.isControlledByDefaultAI(uuid) then
        if M.Osi.IsPartyMember(uuid, 1) == 0 then
            State.Session.SwarmTurnComplete[uuid] = true
        end
        clearRunTimers(run, uuid)
        cancelActionTimers({uuid})
    end
    advance(run)
end

local function completeSwarmTurn(uuid, swarmActors)
    if State.Session.SwarmRun then
        completeFor(State.Session.SwarmRun, uuid)
    end
end

startChunk = function (run, index)
    if run.chunkTimer then
        Ext.Timer.Cancel(run.chunkTimer)
        run.chunkTimer = nil
    end
    run.chunk = index
    local chunk = run.chunks[index]
    if not chunk then
        return
    end
    debugPrint("startChunk", index)
    local idx = 0
    for uuid, brawler in pairs(chunk) do
        State.Session.SwarmTurnComplete[uuid] = false
        singleCharacterTurn(run, brawler, idx)
        idx = idx + 1
    end
    run.chunkTimer = Ext.Timer.WaitFor(getChunkTimeout(run.actors), function ()
        run.chunkTimer = nil
        if State.Session.SwarmRun ~= run or run.chunk ~= index then
            return
        end
        debugPrint("chunk timer expired", index)
        for uuid in pairs(chunk) do
            if not State.Session.SwarmTurnComplete[uuid] then
                if not M.Swarm.isControlledByDefaultAI(uuid) then
                    clearRunTimers(run, uuid)
                    cancelActionTimers({uuid})
                end
                State.Session.SwarmTurnComplete[uuid] = true
            end
        end
        advance(run)
    end)
end

local function terminateActionSequence(uuid, run, swarmActors, callback)
    if run and State.Session.SwarmRun ~= run then
        return callback(uuid, swarmActors)
    end
    if M.Osi.IsPartyMember(uuid, 1) == 1 or not M.Swarm.isControlledByDefaultAI(uuid) then
        setTurnComplete(uuid)
    end
    callback(uuid, swarmActors)
end

-- run is the swarm run the action belongs to (false/nil outside of one)
local function startActionSequenceFailsafeTimer(brawler, request, run, swarmActors, callback, count)
    count = count or 0
    local uuid = brawler.uuid
    debugPrint(brawler.displayName, "startActionSequenceFailsafeTimer", request.Spell.Prototype, count)
    -- a timeout on an ordinary action ends the turn, only one we were already retrying gets another go
    local isRetry = count > 0
    local currentCombatRound = M.TurnOrder.getCurrentCombatRound()
    cancelActionSequenceFailsafeTimer(uuid)
    State.Session.ActionSequenceFailsafeTimer[uuid] = {}
    State.Session.ActionSequenceFailsafeTimer[uuid].timer = Ext.Timer.WaitFor(Constants.ACTION_MAX_TIME, function ()
        debugPrint(brawler.displayName, "failsafe timer expired for", request.Spell.Prototype)
        State.Session.ActionSequenceFailsafeTimer[uuid] = nil
        if run and State.Session.SwarmRun ~= run then
            return callback(uuid)
        end
        if Actions.getActionInProgress(uuid, request.RequestGuid) and currentCombatRound == M.TurnOrder.getCurrentCombatRound() then
            debugPrint(brawler.displayName, "action timed out", request.Spell.Prototype, isRetry)
            Actions.removeActionInProgress(uuid, request.RequestGuid)
            AI.stopHelping(uuid)
            if not isRetry then
                return terminateActionSequence(uuid, run, swarmActors, callback)
            end
            useRemainingActions(brawler, run, swarmActors, callback, count + 1)
        end
    end)
end

local function requestedEndTurn(uuid)
    local entity = Ext.Entity.Get(uuid)
    if entity and entity.TurnBased then
        debugPrint("Requested end turn?", uuid, entity.TurnBased.RequestedEndTurn)
        return entity.TurnBased.RequestedEndTurn
    end
    return false
end

useRemainingActions = function (brawler, run, swarmActors, callback, count)
    callback = callback or noop
    if brawler and brawler.uuid then
        if run and State.isDialogHolding() and State.Session.SwarmRun == run then
            return Ext.Timer.WaitFor(500, function ()
                useRemainingActions(brawler, run, swarmActors, callback, count)
            end)
        end
        if run then
            if State.Session.SwarmRun ~= run then
                debugPrint(brawler.displayName, "swarm turn global timed out")
                return callback(brawler.uuid, swarmActors)
            elseif M.Swarm.isControlledByDefaultAI(brawler.uuid) then
                debugPrint(brawler.displayName, "controlled by default AI, skipping")
                State.Session.SwarmTurnComplete[brawler.uuid] = true
                return callback(brawler.uuid, swarmActors)
            elseif State.Session.SwarmTurnComplete[brawler.uuid] then
                debugPrint(brawler.displayName, "swarm turn already complete, skipping")
                return callback(brawler.uuid, swarmActors)
            end
        end
        count = count or 0
        local numActions = Resources.getActionPointsRemaining(brawler.uuid)
        local numBonusActions = Resources.getBonusActionPointsRemaining(brawler.uuid)
        debugPrint(brawler.displayName, "useRemainingActions", count, numActions, numBonusActions, run ~= nil)
        if (numActions == 0 and numBonusActions == 0) or count > Constants.ACTION_ATTEMPT_LIMIT then
            if count > Constants.ACTION_ATTEMPT_LIMIT then
                debugPrint(brawler.displayName, count, "counter limit reached, what happened here??")
            end
            if M.Osi.IsPartyMember(brawler.uuid, 1) == 1 or not M.Swarm.isControlledByDefaultAI(brawler.uuid) then
                setTurnComplete(brawler.uuid)
            end
            return callback(brawler.uuid, swarmActors)
        end
        if numActions == 0 then
            return AI.act(brawler, true, function (request)
                debugPrint(brawler.displayName, "bonus action SUBMITTED", request.Spell.Prototype, request.RequestGuid)
                if requestedEndTurn(brawler.uuid) then
                    return callback(brawler.uuid, swarmActors)
                end
                startActionSequenceFailsafeTimer(brawler, request, run, swarmActors, callback, count)
            end, function (spellName)
                debugPrint(brawler.displayName, "bonus action COMPLETED", spellName)
                cancelActionSequenceFailsafeTimer(brawler.uuid)
                if requestedEndTurn(brawler.uuid) then
                    return callback(brawler.uuid, swarmActors)
                end
                Ext.Timer.WaitFor(Constants.SWARM_TIME_BETWEEN_ACTIONS, function ()
                    useRemainingActions(brawler, run, swarmActors, callback, count)
                end)
            end, function (err)
                debugPrint(brawler.displayName, "bonus action FAILED", err)
                cancelActionSequenceFailsafeTimer(brawler.uuid)
                terminateActionSequence(brawler.uuid, run, swarmActors, callback)
            end)
        end
        AI.act(brawler, false, function (request)
            debugPrint(brawler.displayName, "action SUBMITTED", request.Spell.Prototype, request.RequestGuid)
            if requestedEndTurn(brawler.uuid) then
                return callback(brawler.uuid, swarmActors)
            end
            startActionSequenceFailsafeTimer(brawler, request, run, swarmActors, callback, count)
        end, function (spellName)
            debugPrint(brawler.displayName, "action COMPLETED", spellName)
            cancelActionSequenceFailsafeTimer(brawler.uuid)
            if requestedEndTurn(brawler.uuid) then
                return callback(brawler.uuid, swarmActors)
            end
            -- Check for extra attacks after a triggering spell completes
            local spell = M.Spells.getSpellByName(spellName)
            if spell and spell.triggersExtraAttack and brawler.extraAttacksRemaining and brawler.extraAttacksRemaining > 0 then
                return Ext.Timer.WaitFor(Constants.SWARM_TIME_BETWEEN_ACTIONS, function ()
                    useExtraAttacks(brawler, run, swarmActors, function ()
                        Ext.Timer.WaitFor(Constants.SWARM_TIME_BETWEEN_ACTIONS, function ()
                            useRemainingActions(brawler, run, swarmActors, callback, count)
                        end)
                    end)
                end)
            end
            Ext.Timer.WaitFor(Constants.SWARM_TIME_BETWEEN_ACTIONS, function ()
                useRemainingActions(brawler, run, swarmActors, callback, count)
            end)
        end, function (err)
            debugPrint(brawler.displayName, "action FAILED", err)
            cancelActionSequenceFailsafeTimer(brawler.uuid)
            if requestedEndTurn(brawler.uuid) then
                return callback(brawler.uuid, swarmActors)
            end
            if Resources.getBonusActionPointsRemaining(brawler.uuid) == 0 or err == "can't find target" then
                return terminateActionSequence(brawler.uuid, run, swarmActors, callback)
            end
            -- movement failures are terminal: let Larian's AI handle these during mop-up
            if err == "interpolation" or err == "path not found" or err == "out of movement" or err == "nodes" or err == "can't move" or err == "movement timed out" or err == "target too far" then
                return terminateActionSequence(brawler.uuid, run, swarmActors, callback)
            end
            -- range/LOS failures: clear target and retry with a different one
            if type(err) == "string" and (err:find("cast failed, out of range") or err:find("cast failed, no line of sight")) then
                brawler.targetUuid = nil
            end
            -- Canceled usually means invalid target (dead, etc.): clear target and retry
            if tostring(err) == "Canceled" then
                brawler.targetUuid = nil
            end
            useRemainingActions(brawler, run, swarmActors, callback, count + 1)
        end)
    end
end

useExtraAttacks = function (brawler, run, swarmActors, callback)
    if not brawler or not brawler.uuid or not brawler.extraAttacksRemaining or brawler.extraAttacksRemaining <= 0 then
        return callback()
    end
    if not M.Utils.canAct(brawler.uuid) then
        brawler.extraAttacksRemaining = 0
        return callback()
    end
    debugPrint(brawler.displayName, "useExtraAttacks", brawler.extraAttacksRemaining)
    brawler.extraAttacksRemaining = brawler.extraAttacksRemaining - 1
    State.Session.ExtraAttackInProgress = State.Session.ExtraAttackInProgress or {}
    State.Session.ExtraAttackInProgress[brawler.uuid] = true
    AI.act(brawler, false, function (request)
        debugPrint(brawler.displayName, "extra attack SUBMITTED", request.Spell.Prototype, request.RequestGuid)
        if run then
            startActionSequenceFailsafeTimer(brawler, request, run, swarmActors, function (uuid, actors)
                State.Session.ExtraAttackInProgress[brawler.uuid] = nil
                if callback then callback() end
            end)
        end
    end, function (spellName)
        debugPrint(brawler.displayName, "extra attack COMPLETED", spellName)
        cancelActionSequenceFailsafeTimer(brawler.uuid)
        State.Session.ExtraAttackInProgress[brawler.uuid] = nil
        Ext.Timer.WaitFor(Constants.SWARM_TIME_BETWEEN_ACTIONS, function ()
            useExtraAttacks(brawler, run, swarmActors, callback)
        end)
    end, function (err)
        debugPrint(brawler.displayName, "extra attack FAILED", err)
        cancelActionSequenceFailsafeTimer(brawler.uuid)
        State.Session.ExtraAttackInProgress[brawler.uuid] = nil
        brawler.extraAttacksRemaining = 0
        callback()
    end)
end

-- enemies get a per-turn failsafe from the run, companions on autopilot need one too: if the game drops one of
-- their casts without a completed or failed event they'd hold the whole party's turn forever
local companionFailsafes = {}

local function startCompanionFailsafe(uuid)
    if companionFailsafes[uuid] then
        Ext.Timer.Cancel(companionFailsafes[uuid])
    end
    companionFailsafes[uuid] = Ext.Timer.WaitFor(Constants.ENEMY_TURN_FAILSAFE_TIMEOUT, function ()
        companionFailsafes[uuid] = nil
        if State.Session.QueuedCompanionAIAction[uuid] and M.Utils.isActiveCombatTurn(uuid) then
            debugPrint("companion turn failsafe expired, ending turn", uuid)
            setTurnComplete(uuid)
        end
    end)
end

local function swarmAction(brawler, swarmActors)
    debugPrint(brawler.displayName, "swarmAction")
    local run = State.Session.SwarmRun
    if run and M.Osi.IsPartyMember(brawler.uuid, 1) == 0 then
        brawler.extraAttacksRemaining = brawler.numExtraAttacks or 0
        useRemainingActions(brawler, run, run.actors, function (uuid)
            completeFor(run, uuid)
        end)
    elseif State.Session.QueuedCompanionAIAction[brawler.uuid] then
        startCompanionFailsafe(brawler.uuid)
        useRemainingActions(brawler, false)
    end
end

singleCharacterTurn = function (run, brawler, brawlerIndex)
    local uuid = brawler.uuid
    debugPrint("singleCharacterTurn", brawler.displayName, uuid, brawlerIndex)
    local hostCharacterUuid = M.Osi.GetHostCharacter()
    if M.Utils.isToT() and M.Osi.IsEnemy(uuid, hostCharacterUuid) == 0 and not M.Utils.isPlayerOrAlly(uuid) then
        debugPrint("setting temporary hostile", brawler.displayName, uuid, hostCharacterUuid)
        Osi.SetRelationTemporaryHostile(uuid, hostCharacterUuid)
    end
    local commanded = not State.Session.Players[uuid] and Movement.approachCommander(uuid)
    -- bystanders caught in the fight (not hostile, not on our side) went with the enemy swarm and ran around
    -- eating attacks of opportunity. They just pass now. Handing them to the game's AI made every round crawl
    local bystander = not M.Utils.isToT() and not State.Session.Players[uuid] and not M.Utils.isCombatHelper(uuid)
        and not M.Utils.isPugnacious(uuid) and not M.Utils.isPlayerOrAlly(uuid)
    -- other mods' summons act with the enemies, companion AI off should stop those too
    local benched = not State.Settings.CompanionAIEnabled and RT.isCompanion(uuid)
    if commanded or bystander or benched or State.Session.Players[uuid] or M.State.isToTCombatHelper(uuid) or not M.Utils.canAct(uuid) then
        debugPrint("don't take turn", uuid, brawler.displayName)
        State.Session.SwarmTurnComplete[uuid] = true
        -- For non-acting enemies (e.g., banished) we still need to signal the engine that their turn was "processed" so it advances per-turn status durations
        if M.Osi.IsPartyMember(uuid, 1) == 0 then
            setTurnComplete(uuid)
        end
        return false
    end
    if M.Swarm.isControlledByDefaultAI(uuid) then
        debugPrint(brawler.displayName, "singleCharacterTurn, is controlled by default AI")
        State.Session.SwarmTurnComplete[uuid] = true
        return false
    end
    if State.Session.SwarmTurnComplete[uuid] then
        debugPrint(brawler.displayName, "singleCharacterTurn, swarm turn already complete")
        return false
    end
    run.delays[uuid] = Ext.Timer.WaitFor(brawlerIndex*200, function ()
        run.delays[uuid] = nil
        if State.Session.SwarmRun ~= run then
            return
        end
        debugPrint("initiating swarm action for brawler", brawler.displayName, uuid, brawlerIndex*200)
        -- per-enemy failsafe: if this enemy's turn hasn't completed in time, force-complete them
        run.failsafes[uuid] = Ext.Timer.WaitFor(Constants.ENEMY_TURN_FAILSAFE_TIMEOUT, function ()
            run.failsafes[uuid] = nil
            if State.Session.SwarmRun == run and not State.Session.SwarmTurnComplete[uuid] then
                debugPrint(brawler.displayName, "enemy turn failsafe expired, force-completing")
                completeFor(run, uuid)
            end
        end)
        swarmAction(brawler)
    end)
    return true
end

local function startEnemyTurn(swarmActors, isBeforePlayer)
    debugPrint("startEnemyTurn", #swarmActors)
    if State.Session.SwarmRun then
        stopRun(State.Session.SwarmRun)
    end
    local run = {actors = swarmActors, chunks = {}, chunk = 0, delays = {}, failsafes = {}, isBeforePlayer = isBeforePlayer}
    local chunkIndex, brawlersInChunk = 1, 0
    for _, uuid in ipairs(swarmActors) do
        run.chunks[chunkIndex] = run.chunks[chunkIndex] or {}
        run.chunks[chunkIndex][uuid] = M.Roster.getBrawlerByUuid(uuid)
        brawlersInChunk = brawlersInChunk + 1
        if brawlersInChunk >= State.Settings.SwarmChunkSize then
            chunkIndex = chunkIndex + 1
            brawlersInChunk = 0
        end
    end
    State.Session.SwarmRun = run
    State.Session.SwarmTurnActive = true
    State.Session.SwarmActors = swarmActors
    startChunk(run, 1)
    -- a chunk where nobody can act is already done, don't sit out its timer
    advance(run)
end

-- the FIRST enemy to go uses the built-in AI and takes its turn normally, this keeps the turn open
-- all other enemies go at the same time, using the Brawl AI
-- possible for the first enemy's turn to end early, and then it bleeds over into the player turn, but unusual
local function startSwarmTurn(swarmActors, nonSwarmActors, isBeforePlayer)
    if M.Utils.isToT() and Mods.ToT.PersistentVars.Scenario and Mods.ToT.PersistentVars.Scenario.Round ~= nil and not State.Session.TBSMToTSkippedPrepRound then
        debugPrint("skipping ToT prep round")
        State.Session.TBSMToTSkippedPrepRound = true
        resetChunkState()
        return
    end
    if nonSwarmActors and next(nonSwarmActors) then
        unsetEnemyTurnsComplete(nonSwarmActors)
    end
    if swarmActors and next(swarmActors) then
        debugPrint("startSwarmTurn", isBeforePlayer, #swarmActors)
        State.Session.TurnBasedSwarmModePlayerTurnEnded = {}
        startEnemyTurn(swarmActors, isBeforePlayer)
    end
end

-- PlayersGoTogether=false: walk Groups and build a slot list with two kinds: "playerTeam" (player group, possibly multi-member)
-- and "enemyRun" (one or more consecutive enemy groups merged into one swarm batch)
local function buildSwarmSlots()
    local slots = {}
    local currentEnemyRun = nil
    local combatEntity = Utils.getCombatEntity()
    if not (combatEntity and combatEntity.TurnOrder and combatEntity.TurnOrder[Constants.TURN_GROUPS]) then
        return slots
    end
    for _, group in ipairs(combatEntity.TurnOrder[Constants.TURN_GROUPS]) do
        if group.IsPlayer then
            if currentEnemyRun and #currentEnemyRun > 0 then
                table.insert(slots, {kind = "enemyRun", uuids = currentEnemyRun})
            end
            currentEnemyRun = nil
            local teamUuids = {}
            if group.Members then
                for _, member in ipairs(group.Members) do
                    if member.Entity and member.Entity.Uuid then
                        local uuid = member.Entity.Uuid.EntityUuid
                        if M.Osi.IsPartyMember(uuid, 1) == 1 then
                            table.insert(teamUuids, uuid)
                        end
                    end
                end
            end
            if #teamUuids > 0 then
                table.insert(slots, {kind = "playerTeam", uuids = teamUuids})
            end
        else
            if not currentEnemyRun then currentEnemyRun = {} end
            if group.Members then
                for _, member in ipairs(group.Members) do
                    if member.Entity and member.Entity.Uuid then
                        local uuid = member.Entity.Uuid.EntityUuid
                        if M.Osi.IsCharacter(uuid) == 1 then
                            table.insert(currentEnemyRun, uuid)
                        end
                    end
                end
            end
        end
    end
    if currentEnemyRun and #currentEnemyRun > 0 then
        table.insert(slots, {kind = "enemyRun", uuids = currentEnemyRun})
    end
    return slots
end

-- Fire swarm AI on the slot's alive members. Returns false when there's nobody left to run, so the cursor
-- can move past slots where everyone died mid-round.
local function fireSwarmSlot(slot)
    local alive = {}
    for _, uuid in ipairs(slot.uuids) do
        if Osi.IsDead(uuid) == 0 and M.Roster.getBrawlerByUuid(uuid) then
            table.insert(alive, uuid)
        end
    end
    if #alive < #slot.uuids then
        debugPrint("fireSwarmSlot enemyRun: skipped dead/missing", #slot.uuids - #alive)
    end
    if #alive == 0 then
        return false
    end
    unsetEnemyTurnsComplete(alive)
    startSwarmTurn(alive, {}, false)
    return true
end

local function isPlayerTeamFinished(slot)
    for _, uuid in ipairs(slot.uuids) do
        if not State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid] and Utils.isAliveAndCanFight(uuid) then
            return false
        end
    end
    return true
end

advanceSlots = function ()
    local slots = State.Session.SwarmSlots
    if not slots then return end
    while true do
        slots.cursor = slots.cursor + 1
        local slot = slots.list[slots.cursor]
        if not slot then
            debugPrint("Swarm slots exhausted")
            TurnOrder.restoreNaturalInitiative()
            return
        end
        debugPrint("Swarm advance to slot", slots.cursor, slot.kind, #slot.uuids)
        if slot.kind == "enemyRun" then
            -- once the run finishes it comes back in here
            if fireSwarmSlot(slot) then
                return
            end
        elseif not isPlayerTeamFinished(slot) then
            -- Engine may have fired this playerTeam's TurnStarted/TurnEnded earlier during a prior enemyRun's
            -- swarm processing (engine doesn't wait for Brawl), so only wait here if someone hasn't ended yet.
            return
        end
    end
end

local function checkAllPlayersFinishedTurns()
    local players = State.Session.Players
    if players then
        debugPrint("[LATEJOIN] checkAllPlayersFinishedTurns START round=", TurnOrder.getCurrentCombatRound())
        for uuid, player in pairs(players) do
            if Utils.hasLoseControlStatus(uuid) then
                State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid] = true
            end
            if player.isFreshSummon then
                player.isFreshSummon = false
                local entity = Ext.Entity.Get(uuid)
                if entity and entity.TurnBased and not entity.TurnBased.IsActiveCombatTurn then
                    State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid] = true
                end
            end
            local isBrawler = M.Roster.getBrawlerByUuid(uuid) ~= nil
            if Constants.DEBUG_LOGGING then
                debugPrint("[LATEJOIN] check", M.Utils.getDisplayName(uuid),
                    "flag=", tostring(State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid]),
                    "alive=", Utils.isAliveAndCanFight(uuid),
                    "loseControl=", Utils.hasLoseControlStatus(uuid),
                    "isBrawler=", isBrawler)
            end
            -- Only gate on players actually in this combat. Camp-followers and out-of-combat
            -- party members (in State.Session.Players but not brawlers) shouldn't block the
            -- swarm enemy turn from advancing. Also handles late joiners whose flag got stuck
            -- at false because the engine didn't slot them into this round's TurnOrder.
            if isBrawler and Utils.isAliveAndCanFight(uuid) and not State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid] then
                debugPrint("[LATEJOIN] checkAllPlayersFinishedTurns BLOCKED by", uuid)
                return false
            end
        end
        debugPrint("[LATEJOIN] checkAllPlayersFinishedTurns ALL DONE")
        return true
    end
    return nil
end

local function onStarted()
    State.recapMovementDistances()
end

local function onCombatStarted()
    -- NB: do this for RT mode too??
    Leaderboard.initialize()
end

local function onCombatRoundStarted(round)
    debugPrint("onCombatRoundStarted", round)
    -- Lock the mode for this round; toggle takes effect on the NEXT CombatRoundStarted.
    State.Session.SwarmCurrentRoundMode = State.Settings.PlayersGoTogether
    cancelTimers()
    State.Session.QueuedCompanionAIAction = {}
    State.Session.ActionsInProgress = {}
    State.Session.ExtraAttackInProgress = {}
    -- Restore per-turn resources: the game restores AP/BA/RAP on TurnStarted,
    -- but Brawl's swarm fires before the game gets to them
    for uuid, _ in pairs(M.Roster.getBrawlers()) do
        if M.Osi.IsPartyMember(uuid, 1) == 0 then
            local entity = Ext.Entity.Get(uuid)
            if entity then
                Resources.restoreActionResource(entity, "ActionPoint")
                Resources.restoreActionResource(entity, "BonusActionPoint")
                Resources.restoreActionResource(entity, "ReactionActionPoint")
            end
        end
    end
    unsetAllEnemyTurnsComplete()
    -- new fight: natural rolls cached in an earlier one (or a fight that never got its CombatEnded) would stop fresh ones being cached.
    -- not on CombatStarted, that also fires when loading a save mid-fight and the cache is still good then
    if round == 1 then
        TurnOrder.clearAllNaturalInitiative()
    end
    TurnOrder.setPartyInitiativeRollToMean()
    if State.Session.SwarmCurrentRoundMode then
        TurnOrder.equalizePartyInitiative()
        TurnOrder.bumpNpcInitiativeRolls()
        TurnOrder.reorderByInitiativeRoll()
    end
    -- Mark all players currently in combat as accounted for in the turn order,
    -- so mid-round joiners can be detected in onEnteredCombat.
    State.Session.SwarmTurnOrderPlayers = {}
    for uuid, _ in pairs(M.Roster.getBrawlers()) do
        if M.Osi.IsPartyMember(uuid, 1) == 1 then
            State.Session.SwarmTurnOrderPlayers[uuid] = true
        end
    end
    if State.Session.SwarmCurrentRoundMode then
        State.Session.SwarmSlots = nil
        local enemyList, excludedEnemyList = getEnemyList(true)
        startSwarmTurn(enemyList, excludedEnemyList, true)
    else
        -- items hit by spells get turn slots of their own and the swarm sat waiting on them
        TurnOrder.pruneGroups()
        State.Session.SwarmSlots = {list = buildSwarmSlots(), cursor = 0}
        advanceSlots()
    end
end

local function onCombatEnded()
    cancelTimers()
    State.Session.SwarmTurnComplete = {}
    State.Session.SwarmTurnOrderPlayers = {}
    State.Session.SwarmSlots = nil
    State.Session.SwarmCurrentRoundMode = nil
    TurnOrder.clearAllNaturalInitiative()
    Leaderboard.dumpToConsole()
    Leaderboard.postDataToClients()
    -- with the host handed to another mod's AI, the game leaves the whole party in turn-based mode after the fight
    if State.Session.GameAIPlayedThisFight then
        State.Session.GameAIPlayedThisFight = nil
        -- the game normally lets go by itself after about 5s, only clean up when it didn't
        Ext.Timer.WaitFor(6000, function ()
            for uuid, _ in pairs(State.Session.Players or {}) do
                if Osi.IsInCombat(uuid) == 1 then
                    return
                end
            end
            for uuid, _ in pairs(State.Session.Players or {}) do
                if Osi.IsInForceTurnBasedMode(uuid) == 1 then
                    Osi.ForceTurnBasedMode(uuid, 0)
                end
            end
        end)
    end
end

-- When a player character joins combat mid-round (e.g. late entrance into an
-- in-progress fight), recompute initiative/turn ordering so they get slotted
-- into the swarm turn order correctly. Players present at round start are
-- tracked in SwarmTurnOrderPlayers and skipped here to avoid redundant recalcs.
local function onStatusApplied(targetGuid, statusId)
    if AI.isGameAIStatus(statusId) and M.Osi.IsPartyMember(targetGuid, 1) == 1 then
        State.Session.GameAIPlayedThisFight = true
    end
end

local function onEnteredCombat(uuid)
    if not uuid then return end
    if M.Osi.IsPartyMember(uuid, 1) == 1 then
        if not State.Session.SwarmTurnOrderPlayers[uuid] then
            debugPrint("[LATEJOIN] Swarm.onEnteredCombat", uuid,
                "round=", TurnOrder.getCurrentCombatRound(),
                "flag=", tostring(State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid]))
            TurnOrder.setPartyInitiativeRollToMean()
            if State.Session.SwarmCurrentRoundMode then
                TurnOrder.equalizePartyInitiative()
                TurnOrder.bumpNpcInitiativeRolls()
                TurnOrder.reorderByInitiativeRoll()
            else
                TurnOrder.restoreNaturalInitiative()
            end
            State.Session.SwarmTurnOrderPlayers[uuid] = true
        end
        return
    end
    -- Non-party late-entrant in false mode: append to current/next enemyRun so Brawl AI handles them, not Larian.
    local slots = State.Session.SwarmSlots
    if State.Session.SwarmCurrentRoundMode == false and slots then
        if Osi.IsDead(uuid) ~= 0 then return end
        if not M.Roster.getBrawlerByUuid(uuid) then return end
        local cursor = slots.cursor
        local targetSlot, targetIdx = nil, nil
        for i = math.max(1, cursor), #slots.list do
            local slot = slots.list[i]
            if slot.kind == "enemyRun" then
                targetSlot, targetIdx = slot, i
                break
            end
        end
        if not targetSlot then
            -- No upcoming enemyRun; append a new one at end.
            targetSlot = {kind = "enemyRun", uuids = {}}
            table.insert(slots.list, targetSlot)
            targetIdx = #slots.list
        end
        for _, existing in ipairs(targetSlot.uuids) do
            if existing == uuid then return end
        end
        table.insert(targetSlot.uuids, uuid)
        debugPrint("[LATEJOIN] non-party appended to slot", uuid, targetIdx, #targetSlot.uuids)
        -- If that slot's run is going right now, add them to it so Brawl AI runs for them too.
        local run = State.Session.SwarmRun
        if run and targetIdx == cursor and run.chunks[run.chunk] then
            local brawler = M.Roster.getBrawlerByUuid(uuid)
            table.insert(run.actors, uuid)
            State.Session.SwarmTurnComplete[uuid] = false
            run.chunks[run.chunk][uuid] = brawler
            singleCharacterTurn(run, brawler, 0)  -- idx=0: fire immediately, no stagger
        end
    end
end

local function dropTurn(uuid)
    State.Session.SwarmTurnComplete[uuid] = true
    Utils.clearOsirisQueue(uuid)
    -- Osi.EndTurn didn't let go of it, the flags do
    local entity = Ext.Entity.Get(uuid)
    if entity and entity.TurnBased then
        entity.TurnBased.RequestedEndTurn = true
        entity.TurnBased.HadTurnInCombat = true
        entity.TurnBased.TurnActionsCompleted = true
        entity:Replicate("TurnBased")
    end
end

local function onTurnStarted(uuid)
    debugPrint("ON TURN STARTED", uuid)
    -- first of the enemies to go is played by the game itself, so benching a modded summon isn't enough there
    if uuid and not State.Settings.CompanionAIEnabled and M.Osi.IsPartyMember(uuid, 1) == 0 and RT.isCompanion(uuid) then
        -- the game resets the turn flags right after this event
        Ext.Timer.WaitFor(300, function ()
            if not State.Settings.CompanionAIEnabled and Utils.isActiveCombatTurn(uuid) then
                dropTurn(uuid)
            end
        end)
        return
    end
    if uuid and M.Osi.IsPartyMember(uuid, 1) == 1 then
        debugPrint("[LATEJOIN] onTurnStarted player", uuid,
            "round=", TurnOrder.getCurrentCombatRound(),
            "flag was=", tostring(State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid]))
        State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid] = false
        -- unsetTurnComplete(uuid)
        if State.Settings.AutotriggerSwarmModeCompanionAI then
            cancelActionTimers({uuid})
            Pause.queueSingleCompanionAIActions(uuid)
        end
    end
end

local function onTurnEnded(uuid)
    if not uuid then
        return
    end
    local brawlStillActive = State.Session.ActionsInProgress[uuid] and next(State.Session.ActionsInProgress[uuid])
    cancelActionSequenceFailsafeTimer(uuid)
    if brawlStillActive then
        debugPrint("leftover ActionsInProgress", uuid, #State.Session.ActionsInProgress[uuid])
        cancelActionTimers({uuid})
        State.Session.ActionsInProgress[uuid] = {}
    end
    local run = State.Session.SwarmRun
    if M.Osi.IsPartyMember(uuid, 1) == 0 and run then
        if not brawlStillActive then
            debugPrint("onTurnEnded: Larian done", uuid)
            State.Session.SwarmTurnComplete[uuid] = true
            clearRunTimers(run, uuid)
            -- Larian might be the last one the chunk was waiting on
            advance(run)
        else
            debugPrint("onTurnEnded: Larian done but Brawl was still active, deferring to Brawl", uuid)
        end
    end
    if M.Roster.getBrawlerByUuid(uuid) and M.Osi.IsPartyMember(uuid, 1) == 1 then
        local prevFlag = State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid]
        debugPrint("[LATEJOIN] onTurnEnded player", uuid, "round=", TurnOrder.getCurrentCombatRound(), "flag was=", tostring(prevFlag))
        -- Stale-event guard: only `false` means a TurnStarted fired since the last startSwarmTurn reset.
        -- Check for this so we don't trip ALL DONE and trigger the after-player swarm early.
        if prevFlag ~= false then
            debugPrint("[LATEJOIN] STALE onTurnEnded skipped for", uuid)
            return
        end
        State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid] = true
        if State.Session.SwarmCurrentRoundMode then
            if checkAllPlayersFinishedTurns() then
                -- True->false toggle: earliest hook to restore naturals before engine eval's next round's Groups.
                if not State.Settings.PlayersGoTogether then
                    TurnOrder.restoreNaturalInitiative()
                end
                local enemyList, excludedEnemyList = getEnemyList(false)
                unsetEnemyTurnsComplete(enemyList)
                startSwarmTurn(enemyList, excludedEnemyList, false)
            end
        else
            -- False mode: advance only when every member of the current playerTeam slot has ended.
            local slots = State.Session.SwarmSlots
            local slot = slots and slots.list[slots.cursor]
            if slot and slot.kind == "playerTeam" and isPlayerTeamFinished(slot) then
                advanceSlots()
            end
        end
    end
end

-- The enemy turn only ever started from a player's TurnEnded. When the last of the party dropped, nobody's turn
-- was going to end again and the fight froze with an enemy waiting on its turn (seen with a solo downed host).
local function startEnemiesIfPlayersDone()
    if not State.Session.SwarmCurrentRoundMode or State.Session.SwarmRun or not checkAllPlayersFinishedTurns() then
        return
    end
    local enemyList, excludedEnemyList = getEnemyList(false)
    for _, uuid in ipairs(enemyList) do
        local entity = Ext.Entity.Get(uuid)
        -- they already went this round
        if entity and entity.TurnBased and entity.TurnBased.HadTurnInCombat then
            return
        end
    end
    debugPrint("party is all down or done, starting the enemy turn")
    if not State.Settings.PlayersGoTogether then
        TurnOrder.restoreNaturalInitiative()
    end
    unsetEnemyTurnsComplete(enemyList)
    startSwarmTurn(enemyList, excludedEnemyList, false)
end

-- An enemy the game hands its turn to after our run already finished can just stand there holding it, and the
-- round never ends (seen when the party was down to one character: a bonus attack on the downed host that never
-- got past starting). If it hasn't moved in a good while, drop what it's doing and end that turn so the fight goes on.
local stuckSince = {}
local function swarmWatchdog()
    Ext.Timer.WaitFor(2000, swarmWatchdog)
    -- nobody moves while paused or in a dialog, that's not stuck. M.Roster only exists once a level has started.
    -- with the mod off the memo cache isn't cleared any more, every answer in here would be stale
    if not M.Roster or not State.Settings.ModEnabled or not State.Settings.TurnBasedSwarmMode or State.Session.SwarmRun
            or State.isDialogHolding() or Pause.isPartyInFTB() then
        stuckSince = {}
        return
    end
    local now = Ext.Utils.MonotonicTime()
    local stuck = {}
    for uuid, _ in pairs(M.Roster.getBrawlers()) do
        local entity = Ext.Entity.Get(uuid)
        local tb = entity and entity.TurnBased
        local busy = State.Session.ActionsInProgress[uuid] and next(State.Session.ActionsInProgress[uuid])
        local pos = entity and entity.Transform and entity.Transform.Transform.Translate
        local seen = stuckSince[uuid]
        if seen and pos then
            local dx, dz = pos[1] - seen.x, pos[3] - seen.z
            if dx * dx + dz * dz > 0.25 then seen = nil end
        end
        if tb and tb.IsActiveCombatTurn and not busy and pos
                and M.Osi.IsPartyMember(uuid, 1) == 0 and M.Utils.isAliveAndCanFight(uuid) and not isExcludedFromSwarmAI(uuid) then
            stuckSince[uuid] = seen or {time = now, x = pos[1], z = pos[3]}
            if now - stuckSince[uuid].time > 20000 then
                stuck[#stuck + 1] = uuid
            end
        else
            stuckSince[uuid] = nil
        end
    end
    for _, uuid in ipairs(stuck) do
        debugPrint("watchdog: ending a turn nobody is playing", uuid)
        stuckSince[uuid] = nil
        dropTurn(uuid)
    end
end
Ext.Timer.WaitFor(2000, swarmWatchdog)

local function onDownedChanged(uuid, isDowned)
    if isDowned == 1 and State.Session.Players and State.Session.Players[uuid] then
        Ext.Timer.WaitFor(1000, startEnemiesIfPlayersDone)
    end
end

local function onDied(uuid)
    if uuid and State.Session.Players and State.Session.Players[uuid] then
        Ext.Timer.WaitFor(1000, startEnemiesIfPlayersDone)
    end
    if uuid then
        if State.Session.SwarmTurnComplete[uuid] ~= nil then
            State.Session.SwarmTurnComplete[uuid] = true
        end
        cancelActionSequenceFailsafeTimer(uuid)
        local run = State.Session.SwarmRun
        if run then
            clearRunTimers(run, uuid)
        end
        Roster.handleDeath(M.Osi.GetRegion(uuid), uuid)
        -- if the chunk was only waiting on them, move on now instead of sitting out the chunk timer
        if run then
            advance(run)
        end
    end
end

local function onResurrected(uuid)
    if uuid and State.Session.Players and State.Session.Players[uuid] then
        State.Session.ResurrectedPlayer[uuid] = true
        State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid] = true
    end
end

local function onCharacterJoinedParty(uuid)
    if uuid then
        State.recapMovementDistances()
        State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid] = Utils.isPlayerTurnEnded(uuid)
    end
end

local function onTeleportedToCamp(uuid)
    if uuid then
        local level = M.Osi.GetRegion(uuid)
        local brawler = M.Roster.getBrawlerByUuid(uuid)
        if level and brawler then
            Roster.removeBrawler(level, uuid)
            Roster.checkForEndOfBrawl(level)
        end
    end
end

local function onFlagSet(flag)
    if flag == "HAV_LiftingTheCurse_State_HalsinInShadowfell_480305fb-7b0b-4267-aab6-0090ddc12322" then
        Quests.halsinPortalEvent()
    end
end

-- a reaction prompt that vanishes without an answer used to hold the swarm forever
local REACTION_PROMPT_TIMEOUT = 30000
local reactionTimeout

local function clearReactionTimeout()
    if reactionTimeout then
        Ext.Timer.Cancel(reactionTimeout)
        reactionTimeout = nil
    end
end

local function onReactionInterruptActionNeeded(uuid)
    Movement.pauseTimers()
    if uuid and M.Osi.IsPartyMember(uuid, 1) == 1 then
        pauseTimers()
        clearReactionTimeout()
        reactionTimeout = Ext.Timer.WaitFor(REACTION_PROMPT_TIMEOUT, function ()
            reactionTimeout = nil
            if State.isDialogHolding() then
                return
            end
            debugPrint("reaction prompt never got answered, resuming the swarm")
            Movement.resumeTimers()
            resumeTimers()
        end)
    end
end

local function onServerInterruptUsed(entity, label, component)
    if component and component.Interrupts then
        for _, interrupt in pairs(component.Interrupts) do
            for interruptEvent, interruptInfo in pairs(interrupt) do
                if interruptEvent.Target and interruptEvent.Target.Uuid and interruptEvent.Target.Uuid.EntityUuid then
                    local targetUuid = interruptEvent.Target.Uuid.EntityUuid
                    debugPrint("interrupted:", targetUuid)
                    -- the table stays behind empty once its actions finish, so check there's really one going
                    local inProgress = State.Session.ActionsInProgress[targetUuid]
                    if inProgress and next(inProgress) then
                        local brawler = M.Roster.getBrawlerByUuid(targetUuid)
                        if brawler then
                            swarmAction(brawler, State.Session.SwarmActors)
                        end
                    end
                end
            end
        end
    end
end

local function onReactionInterruptUsed(uuid, isAutoTriggered)
    -- ActionNeeded pauses without knowing whether the reaction is auto-triggered, so always resume here.
    -- Skipping auto-triggered ones left the swarm timers paused for good (same fix RealTime got).
    Movement.resumeTimers()
    if uuid and M.Osi.IsPartyMember(uuid, 1) == 1 then
        clearReactionTimeout()
        resumeTimers()
    end
end

-- thank u focus
local function onServerInterruptDecision()
    if Ext.System.ServerInterruptDecision and Ext.System.ServerInterruptDecision.Decisions then
        for _, _ in pairs(Ext.System.ServerInterruptDecision.Decisions) do
            clearReactionTimeout()
            Movement.resumeTimers()
            return resumeTimers()
        end
    end
end

-- everyone in the swarm run is done, set it all and wrap the run up
local function setAllEnemyTurnsComplete()
    debugPrint("setAllEnemyTurnsComplete")
    local run = State.Session.SwarmRun
    if run then
        for uuid, _ in pairs(M.Roster.getBrawlers()) do
            if M.Osi.IsPartyMember(uuid, 1) == 0 then
                setTurnComplete(uuid)
            end
        end
        finishRun(run)
    end
end

return {
    getEnemyList = getEnemyList,
    cancelTimers = cancelTimers,
    resumeTimers = resumeTimers,
    pauseTimers = pauseTimers,
    resetChunkState = resetChunkState,
    setTurnComplete = setTurnComplete,
    unsetTurnComplete = unsetTurnComplete,
    setAllPlayerTurnsComplete = setAllPlayerTurnsComplete,
    setAllEnemyTurnsComplete = setAllEnemyTurnsComplete,
    unsetAllEnemyTurnsComplete = unsetAllEnemyTurnsComplete,
    isExcludedFromSwarmAI = isExcludedFromSwarmAI,
    isControlledByDefaultAI = isControlledByDefaultAI,
    completeSwarmTurn = completeSwarmTurn,
    startSwarmTurn = startSwarmTurn,
    startActionSequenceFailsafeTimer = startActionSequenceFailsafeTimer,
    cancelActionSequenceFailsafeTimer = cancelActionSequenceFailsafeTimer,
    checkAllPlayersFinishedTurns = checkAllPlayersFinishedTurns,
    startEnemyTurn = startEnemyTurn,
    useRemainingActions = useRemainingActions,
    swarmAction = swarmAction,
    Listeners = {
        onStarted = onStarted,
        onCombatStarted = onCombatStarted,
        onCombatRoundStarted = onCombatRoundStarted,
        onCombatEnded = onCombatEnded,
        onStatusApplied = onStatusApplied,
        onEnteredCombat = onEnteredCombat,
        onTurnStarted = onTurnStarted,
        onTurnEnded = onTurnEnded,
        onDied = onDied,
        onDownedChanged = onDownedChanged,
        onResurrected = onResurrected,
        onCharacterJoinedParty = onCharacterJoinedParty,
        onTeleportedToCamp = onTeleportedToCamp,
        onFlagSet = onFlagSet,
        onReactionInterruptActionNeeded = onReactionInterruptActionNeeded,
        onServerInterruptUsed = onServerInterruptUsed,
        onReactionInterruptUsed = onReactionInterruptUsed,
        onServerInterruptDecision = onServerInterruptDecision,
    },
}
