local debugPrint = Utils.debugPrint
local debugDump = Utils.debugDump
local noop = Utils.noop
local startChunk
local singleCharacterTurn
local useRemainingActions
local useExtraAttacks
local advancePerPlayerSlotCursor
local isCurrentPlayerTeamSlotFinished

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

local function cancelActionTimers(swarmActors)
    debugPrint("cancelActionTimers", swarmActors)
    if swarmActors then debugDump(swarmActors) end
    if State.Settings.TurnBasedSwarmMode and State.Session.ActionSequenceFailsafeTimer and next(State.Session.ActionSequenceFailsafeTimer) then
        if swarmActors then
            for _, uuid in ipairs(swarmActors) do
                local failsafe = State.Session.ActionSequenceFailsafeTimer[uuid]
                if failsafe and failsafe.timer then
                    Ext.Timer.Cancel(failsafe.timer)
                    failsafe.timer = nil
                end
                State.Session.ActionsInProgress[uuid] = {}
            end
        else
            for uuid, failsafe in pairs(State.Session.ActionSequenceFailsafeTimer) do
                if failsafe.timer then
                    Ext.Timer.Cancel(failsafe.timer)
                    failsafe.timer = nil
                end
            end
            State.Session.ActionsInProgress = {}
        end
    end
end

local function cancelTimers(swarmActors)
    debugPrint("cancelTimers", swarmActors)
    if swarmActors then debugDump(swarmActors) end
    if State.Settings.TurnBasedSwarmMode then
        if State.Session.CurrentChunkTimer ~= nil then
            Ext.Timer.Cancel(State.Session.CurrentChunkTimer)
            State.Session.CurrentChunkTimer = nil
        end
        cancelActionTimers(swarmActors)
        if State.Session.EnemyTurnFailsafeTimer then
            for uuid, timer in pairs(State.Session.EnemyTurnFailsafeTimer) do
                Ext.Timer.Cancel(timer)
            end
            State.Session.EnemyTurnFailsafeTimer = {}
        end
        if State.Session.SwarmBrawlerIndexDelay then
            for uuid, timer in pairs(State.Session.SwarmBrawlerIndexDelay) do
                Ext.Timer.Cancel(timer)
            end
            State.Session.SwarmBrawlerIndexDelay = {}
        end
    end
end

local function resumeTimers()
    if State.Settings.TurnBasedSwarmMode then
        if State.Session.CurrentChunkTimer ~= nil then
            Ext.Timer.Resume(State.Session.CurrentChunkTimer)
        end
        if State.Session.ActionSequenceFailsafeTimer and next(State.Session.ActionSequenceFailsafeTimer) then
            for _, failsafe in pairs(State.Session.ActionSequenceFailsafeTimer) do
                if failsafe.timer then
                    Ext.Timer.Resume(failsafe.timer)
                end
            end
        end
    end
end

local function pauseTimers()
    if State.Settings.TurnBasedSwarmMode then
        if State.Session.CurrentChunkTimer ~= nil then
            Ext.Timer.Pause(State.Session.CurrentChunkTimer)
        end
        if State.Session.ActionSequenceFailsafeTimer and next(State.Session.ActionSequenceFailsafeTimer) then
            for _, failsafe in pairs(State.Session.ActionSequenceFailsafeTimer) do
                if failsafe.timer then
                    Ext.Timer.Pause(failsafe.timer)
                end
            end
        end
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
            debugPrint(M.Utils.getDisplayName(uuid), "Setting turn complete", uuid)
            entity.TurnBased.RequestedEndTurn = true
            if M.Osi.IsPartyMember(uuid, 1) == 0 then
                entity.TurnBased.HadTurnInCombat = true
                entity.TurnBased.TurnActionsCompleted = true
                entity.TurnBased.ActedThisRoundInCombat = true
            end
            entity:Replicate("TurnBased")
        end
    else
        debugPrint(M.Utils.getDisplayName(uuid), "Larian controlling, skipping TurnBased flags", uuid)
    end
    if M.Osi.IsPartyMember(uuid, 1) == 0 then
        State.Session.SwarmTurnComplete[uuid] = true
        if State.Session.SwarmBrawlerIndexDelay[uuid] ~= nil then
            Ext.Timer.Cancel(State.Session.SwarmBrawlerIndexDelay[uuid])
            State.Session.SwarmBrawlerIndexDelay[uuid] = nil
        end
    end
    cancelActionTimers({uuid})
end

local function unsetTurnComplete(uuid)
    local entity = Ext.Entity.Get(uuid)
    if entity and entity.TurnBased then
        debugPrint(M.Utils.getDisplayName(uuid), "Unsetting turn complete", uuid)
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
    debugPrint("got enemy list", isBeforePlayer)
    for i, uuid in ipairs(enemyList) do
        debugPrint(i, uuid, M.Utils.getDisplayName(uuid))
    end
    debugPrint("got excluded enemy list", isBeforePlayer)
    for i, uuid in ipairs(excludedEnemyList) do
        debugPrint(i, uuid, M.Utils.getDisplayName(uuid))
    end
    -- debugDump(enemyList)
    return enemyList, excludedEnemyList
end

local function resetChunkState()
    State.Session.ChunkInProgress = nil
    State.Session.CurrentChunkIndex = nil
    if State.Session.CurrentChunkTimer then
        Ext.Timer.Cancel(State.Session.CurrentChunkTimer)
        State.Session.CurrentChunkTimer = nil
    end
end

local function setAllPlayerTurnsComplete()
    debugPrint("setAllPlayerTurnsComplete")
    for uuid, _ in pairs(State.Session.Players) do
        setTurnComplete(uuid)
    end
end

local function setAllEnemyTurnsComplete()
    debugPrint("setAllEnemyTurnsComplete")
    if State.Session.SwarmTurnActive then
        for uuid, _ in pairs(M.Roster.getBrawlers()) do
            if M.Osi.IsPartyMember(uuid, 1) == 0 then
                setTurnComplete(uuid)
            end
        end
    end
    resetChunkState()
end

local function unsetAllEnemyTurnsComplete()
    debugPrint("unsetAllEnemyTurnsComplete")
    for uuid, _ in pairs(M.Roster.getBrawlers()) do
        if M.Osi.IsPartyMember(uuid, 1) == 0 then
            unsetTurnComplete(uuid)
        end
    end
    resetChunkState()
end

local function setEnemyTurnsComplete(uuids)
    debugPrint("setEnemyTurnsComplete")
    for _, uuid in ipairs(uuids) do
        setTurnComplete(uuid)
    end
    resetChunkState()
end

local function unsetEnemyTurnsComplete(uuids)
    debugPrint("unsetEnemyTurnsComplete")
    for _, uuid in ipairs(uuids) do
        unsetTurnComplete(uuid)
    end
    resetChunkState()
end


-- Skip dead entries: a corpse never fires TurnEnded, so its SwarmTurnComplete=false would stall the swarm.
local function checkSwarmTurnComplete(swarmActors)
    if swarmActors then
        for _, uuid in ipairs(swarmActors) do
            if not State.Session.SwarmTurnComplete[uuid] and Osi.IsDead(uuid) == 0 then
                debugPrint(M.Utils.getDisplayName(uuid), "swarm turn not complete", uuid)
                return false
            end
        end
    end
    return true
end

local function resetSwarmTurnComplete(swarmActors)
    debugPrint("resetSwarmTurnComplete", swarmActors)
    if swarmActors then
        for _, uuid in ipairs(swarmActors) do
            debugPrint(M.Utils.getDisplayName(uuid), "resetSwarmTurnComplete", uuid)
            -- local entity = Ext.Entity.Get(uuid)
            -- if entity and entity.TurnBased and not entity.TurnBased.HadTurnInCombat then
            --     setTurnComplete(uuid)
            -- end
            State.Session.SwarmTurnComplete[uuid] = false
        end
    end
    -- NB: all timers? or just action?
    cancelTimers(swarmActors)
    -- Clear any pending movements and actions so they don't fire during the player turn
    if swarmActors then
        for _, uuid in ipairs(swarmActors) do
            Utils.clearOsirisQueue(uuid)
        end
    end
    -- Cancel active movement timers
    for eventUuid, activeMovement in pairs(State.Session.ActiveMovements) do
        if activeMovement.timer and activeMovement.timer.handle then
            Ext.Timer.Cancel(activeMovement.timer.handle)
        end
    end
    State.Session.ActiveMovements = {}
    State.Session.ActionsInProgress = {}
    State.Session.SwarmTurnActive = false
    State.Session.SwarmActors = nil
    if State.Session.SwarmCurrentRoundMode == false and advancePerPlayerSlotCursor then
        advancePerPlayerSlotCursor()
    elseif State.Session.SwarmCurrentRoundMode == true and State.Session.SwarmTurnIsBeforePlayer == false then
        -- True->false transition: restore naturals at end-of-round so engine sees them for next round's Groups.
        if not State.Settings.PlayersGoTogether then
            TurnOrder.restoreNaturalInitiative()
        end
    end
end

local function isChunkDone(chunkIndex)
    local chunk = State.Session.BrawlerChunks and State.Session.BrawlerChunks[chunkIndex]
    if not chunk then
        debugPrint("error, chunk not found", chunkIndex)
        debugDump(State.Session.BrawlerChunks)
        return true
    end
    for uuid in pairs(chunk) do
        if not State.Session.SwarmTurnComplete[uuid] then
            return false
        end
    end
    return true
end

local function completeSwarmTurn(uuid, swarmActors)
    if State.Session.SwarmTurnActive then
        if not M.Swarm.isControlledByDefaultAI(uuid) then
            if M.Osi.IsPartyMember(uuid, 1) == 0 then
                State.Session.SwarmTurnComplete[uuid] = true
                if State.Session.SwarmBrawlerIndexDelay[uuid] ~= nil then
                    Ext.Timer.Cancel(State.Session.SwarmBrawlerIndexDelay[uuid])
                    State.Session.SwarmBrawlerIndexDelay[uuid] = nil
                end
            end
            cancelActionTimers({uuid})
            if State.Session.EnemyTurnFailsafeTimer and State.Session.EnemyTurnFailsafeTimer[uuid] then
                Ext.Timer.Cancel(State.Session.EnemyTurnFailsafeTimer[uuid])
                State.Session.EnemyTurnFailsafeTimer[uuid] = nil
            end
        end
        local chunkIndex = State.Session.CurrentChunkIndex or 1
        debugPrint(M.Utils.getDisplayName(uuid), "completeSwarmTurn", chunkIndex, State.Session.ChunkInProgress, State.Session.CurrentChunkIndex)
        local chunkDone = isChunkDone(chunkIndex)
        debugPrint("chunkDone?", chunkDone)
        if chunkIndex and chunkDone then
            if State.Session.ChunkInProgress == chunkIndex then
                State.Session.ChunkInProgress = nil
                if State.Session.CurrentChunkTimer then
                    Ext.Timer.Cancel(State.Session.CurrentChunkTimer)
                    State.Session.CurrentChunkTimer = nil
                end
                debugPrint("completeSwarmTurn advance to next chunk", chunkIndex + 1, #swarmActors)
                startChunk(chunkIndex + 1, swarmActors)
            end
        end
        debugPrint(M.Utils.getDisplayName(uuid), "completeSwarmTurn", uuid)
        if checkSwarmTurnComplete(swarmActors) then
            resetSwarmTurnComplete(swarmActors)
        end
    end
end

local function forceCompleteChunk(chunkIndex, swarmActors)
    for uuid in pairs(State.Session.BrawlerChunks[chunkIndex]) do
        if not State.Session.SwarmTurnComplete[uuid] then
            completeSwarmTurn(uuid, swarmActors)
        end
    end
end

startChunk = function (chunkIndex, swarmActors)
    if State.Session.ChunkInProgress ~= chunkIndex then
        State.Session.ChunkInProgress = chunkIndex
        local chunk = State.Session.BrawlerChunks[chunkIndex]
        if not chunk then
            State.Session.ChunkInProgress = nil
            return
        end
        debugPrint("startChunk", chunkIndex, State.Session.ChunkInProgress)
        State.Session.CurrentChunkIndex = chunkIndex
        if State.Session.CurrentChunkTimer then
            Ext.Timer.Cancel(State.Session.CurrentChunkTimer)
            State.Session.CurrentChunkTimer = nil
        end
        local idx = 0
        for uuid, brawler in pairs(chunk) do
            State.Session.SwarmTurnComplete[uuid] = false
            if State.Session.SwarmTurnActive then
                singleCharacterTurn(brawler, idx, swarmActors)
                idx = idx + 1
            end
        end
        State.Session.CurrentChunkTimer = Ext.Timer.WaitFor(getChunkTimeout(swarmActors), function ()
            debugPrint("chunk timer expired", State.Session.ChunkInProgress, chunkIndex)
            if State.Session.ChunkInProgress == chunkIndex then
                State.Session.ChunkInProgress = nil
                forceCompleteChunk(chunkIndex, swarmActors)
                startChunk(chunkIndex + 1, swarmActors)
            end
        end)
    end
end

local function terminateActionSequence(uuid, swarmTurnActiveInitial, swarmActors, callback)
    if swarmTurnActiveInitial and not State.Session.SwarmTurnActive then
        return callback(uuid, swarmActors)
    end
    if M.Osi.IsPartyMember(uuid, 1) == 1 or not M.Swarm.isControlledByDefaultAI(uuid) then
        setTurnComplete(uuid)
    end
    callback(uuid, swarmActors)
end

local function cancelActionSequenceFailsafeTimer(uuid)
    if State.Session.ActionSequenceFailsafeTimer and State.Session.ActionSequenceFailsafeTimer[uuid] and State.Session.ActionSequenceFailsafeTimer[uuid].timer then
        Ext.Timer.Cancel(State.Session.ActionSequenceFailsafeTimer[uuid].timer)
        State.Session.ActionSequenceFailsafeTimer[uuid].timer = nil
    end
end

local function startActionSequenceFailsafeTimer(brawler, request, swarmTurnActiveInitial, swarmActors, callback, count)
    count = count or 0
    local uuid = brawler.uuid
    debugPrint(brawler.displayName, "startActionSequenceFailsafeTimer", request.Spell.Prototype, swarmTurnActiveInitial, count)
    local isRetry = false
    local currentCombatRound = M.TurnOrder.getCurrentCombatRound()
    if State.Session.ActionSequenceFailsafeTimer[uuid] then
        cancelActionSequenceFailsafeTimer(uuid)
        isRetry = true
    end
    State.Session.ActionSequenceFailsafeTimer[uuid] = {}
    State.Session.ActionSequenceFailsafeTimer[uuid].timer = Ext.Timer.WaitFor(Constants.ACTION_MAX_TIME, function ()
        debugPrint(brawler.displayName, "failsafe timer expired for", swarmTurnActiveInitial, request.Spell.Prototype)
        State.Session.ActionSequenceFailsafeTimer[uuid] = nil
        if swarmTurnActiveInitial and not State.Session.SwarmTurnActive then
            return callback(uuid)
        end
        if Actions.getActionInProgress(uuid, request.RequestGuid) and currentCombatRound == M.TurnOrder.getCurrentCombatRound() then
            debugPrint(brawler.displayName, "action timed out", request.Spell.Prototype, isRetry)
            Actions.removeActionInProgress(uuid, request.RequestGuid)
            if not isRetry then
                return terminateActionSequence(uuid, swarmTurnActiveInitial, swarmActors, callback)
            end
            useRemainingActions(brawler, swarmTurnActiveInitial, swarmActors, callback, count + 1)
        end
    end)
end

local function requestedEndTurn(uuid)
    local entity = Ext.Entity.Get(uuid)
    if entity and entity.TurnBased then
        debugPrint("Requested end turn?", M.Utils.getDisplayName(uuid), entity.TurnBased.RequestedEndTurn)
        return entity.TurnBased.RequestedEndTurn
    end
    return false
end

useRemainingActions = function (brawler, swarmTurnActiveInitial, swarmActors, callback, count)
    callback = callback or noop
    if brawler and brawler.uuid then
        if swarmTurnActiveInitial then
            if not State.Session.SwarmTurnActive then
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
        debugPrint(brawler.displayName, "useRemainingActions", count, numActions, numBonusActions, swarmTurnActiveInitial, swarmActors)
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
                startActionSequenceFailsafeTimer(brawler, request, swarmTurnActiveInitial, swarmActors, callback, count)
            end, function (spellName)
                debugPrint(brawler.displayName, "bonus action COMPLETED", spellName)
                cancelActionSequenceFailsafeTimer(brawler.uuid)
                if requestedEndTurn(brawler.uuid) then
                    return callback(brawler.uuid, swarmActors)
                end
                Ext.Timer.WaitFor(Constants.TIME_BETWEEN_ACTIONS, function ()
                    useRemainingActions(brawler, swarmTurnActiveInitial, swarmActors, callback, count)
                end)
            end, function (err)
                debugPrint(brawler.displayName, "bonus action FAILED", err)
                cancelActionSequenceFailsafeTimer(brawler.uuid)
                terminateActionSequence(brawler.uuid, swarmTurnActiveInitial, swarmActors, callback)
            end)
        end
        -- if State.Session.ActionsInProgress[brawler.uuid] and next(State.Session.ActionsInProgress[brawler.uuid]) then
        --     debugPrint(brawler.displayName)
        --     _D(State.Session.ActionsInProgress[brawler.uuid])
        --     error("we have a current AIP, what is this????")
        -- end
        AI.act(brawler, false, function (request)
            debugPrint(brawler.displayName, "action SUBMITTED", request.Spell.Prototype, request.RequestGuid)
            if requestedEndTurn(brawler.uuid) then
                return callback(brawler.uuid, swarmActors)
            end
            startActionSequenceFailsafeTimer(brawler, request, swarmTurnActiveInitial, swarmActors, callback, count)
        end, function (spellName)
            debugPrint(brawler.displayName, "action COMPLETED", spellName)
            cancelActionSequenceFailsafeTimer(brawler.uuid)
            if requestedEndTurn(brawler.uuid) then
                return callback(brawler.uuid, swarmActors)
            end
            -- Check for extra attacks after a triggering spell completes
            local spell = M.Spells.getSpellByName(spellName)
            if spell and spell.triggersExtraAttack and brawler.extraAttacksRemaining and brawler.extraAttacksRemaining > 0 then
                return Ext.Timer.WaitFor(Constants.TIME_BETWEEN_ACTIONS, function ()
                    useExtraAttacks(brawler, swarmTurnActiveInitial, swarmActors, function ()
                        Ext.Timer.WaitFor(Constants.TIME_BETWEEN_ACTIONS, function ()
                            useRemainingActions(brawler, swarmTurnActiveInitial, swarmActors, callback, count)
                        end)
                    end)
                end)
            end
            Ext.Timer.WaitFor(Constants.TIME_BETWEEN_ACTIONS, function ()
                useRemainingActions(brawler, swarmTurnActiveInitial, swarmActors, callback, count)
            end)
        end, function (err)
            debugPrint(brawler.displayName, "action FAILED", err)
            cancelActionSequenceFailsafeTimer(brawler.uuid)
            if requestedEndTurn(brawler.uuid) then
                return callback(brawler.uuid, swarmActors)
            end
            if Resources.getBonusActionPointsRemaining(brawler.uuid) == 0 or err == "can't find target" then
                return terminateActionSequence(brawler.uuid, swarmTurnActiveInitial, swarmActors, callback)
            end
            -- movement failures are terminal: let Larian's AI handle these during mop-up
            if err == "interpolation" or err == "path not found" or err == "out of movement" or err == "nodes" or err == "can't move" or err == "movement timed out" then
                return terminateActionSequence(brawler.uuid, swarmTurnActiveInitial, swarmActors, callback)
            end
            -- range/LOS failures: clear target and retry with a different one
            if type(err) == "string" and (err:find("cast failed, out of range") or err:find("cast failed, no line of sight")) then
                brawler.targetUuid = nil
            end
            -- Canceled usually means invalid target (dead, etc.): clear target and retry
            if tostring(err) == "Canceled" then
                brawler.targetUuid = nil
            end
            useRemainingActions(brawler, swarmTurnActiveInitial, swarmActors, callback, count + 1)
        end)
    end
end

useExtraAttacks = function (brawler, swarmTurnActiveInitial, swarmActors, callback)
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
        if swarmTurnActiveInitial then
            startActionSequenceFailsafeTimer(brawler, request, swarmTurnActiveInitial, swarmActors, function (uuid, actors)
                State.Session.ExtraAttackInProgress[brawler.uuid] = nil
                if callback then callback() end
            end)
        end
    end, function (spellName)
        debugPrint(brawler.displayName, "extra attack COMPLETED", spellName)
        cancelActionSequenceFailsafeTimer(brawler.uuid)
        State.Session.ExtraAttackInProgress[brawler.uuid] = nil
        Ext.Timer.WaitFor(Constants.TIME_BETWEEN_ACTIONS, function ()
            useExtraAttacks(brawler, swarmTurnActiveInitial, swarmActors, callback)
        end)
    end, function (err)
        debugPrint(brawler.displayName, "extra attack FAILED", err)
        cancelActionSequenceFailsafeTimer(brawler.uuid)
        State.Session.ExtraAttackInProgress[brawler.uuid] = nil
        brawler.extraAttacksRemaining = 0
        callback()
    end)
end

local function swarmAction(brawler, swarmActors)
    debugPrint(brawler.displayName, "swarmAction")
    if State.Session.SwarmTurnActive and M.Osi.IsPartyMember(brawler.uuid, 1) == 0 then
        brawler.extraAttacksRemaining = brawler.numExtraAttacks or 0
        useRemainingActions(brawler, true, swarmActors, completeSwarmTurn)
    elseif State.Session.QueuedCompanionAIAction[brawler.uuid] then
        useRemainingActions(brawler, false)
    end
end

singleCharacterTurn = function (brawler, brawlerIndex, swarmActors)
    debugPrint("singleCharacterTurn", brawler.displayName, brawler.uuid, M.Utils.canAct(brawler.uuid), brawlerIndex)
    debugPrint("remaining movement", Movement.getMovementDistanceAmount(Ext.Entity.Get(brawler.uuid)))
    local hostCharacterUuid = M.Osi.GetHostCharacter()
    if M.Utils.isToT() and M.Osi.IsEnemy(brawler.uuid, hostCharacterUuid) == 0 and not M.Utils.isPlayerOrAlly(brawler.uuid) then
        debugPrint("setting temporary hostile", brawler.displayName, brawler.uuid, hostCharacterUuid)
        Osi.SetRelationTemporaryHostile(brawler.uuid, hostCharacterUuid)
    end
    if State.Session.Players[brawler.uuid] or M.State.isToTCombatHelper(brawler.uuid) or not M.Utils.canAct(brawler.uuid) then
        debugPrint("don't take turn", brawler.uuid, brawler.displayName)
        State.Session.SwarmTurnComplete[brawler.uuid] = true
        -- For non-acting enemies (e.g., banished) we still need to signal the engine that their turn was "processed" so it advances per-turn status durations
        if M.Osi.IsPartyMember(brawler.uuid, 1) == 0 then
            setTurnComplete(brawler.uuid)
        end
        return false
    end
    if M.Swarm.isControlledByDefaultAI(brawler.uuid) then
        debugPrint(brawler.displayName, "singleCharacterTurn, is controlled by default AI")
        State.Session.SwarmTurnComplete[brawler.uuid] = true
        return false
    end
    if State.Session.SwarmTurnComplete[brawler.uuid] then
        debugPrint(brawler.displayName, "singleCharacterTurn, swarm turn already complete")
        return false
    end
    State.Session.SwarmBrawlerIndexDelay[brawler.uuid] = Ext.Timer.WaitFor(brawlerIndex*200, function ()
        State.Session.SwarmBrawlerIndexDelay[brawler.uuid] = nil
        if not State.Session.SwarmTurnActive then
            return Swarm.Listeners.onTurnEnded(brawler.uuid)
        end
        debugPrint("initiating swarm action for brawler", brawler.displayName, brawler.uuid, brawlerIndex*200)
        -- per-enemy failsafe: if this enemy's turn hasn't completed in time, force-complete them
        State.Session.EnemyTurnFailsafeTimer = State.Session.EnemyTurnFailsafeTimer or {}
        State.Session.EnemyTurnFailsafeTimer[brawler.uuid] = Ext.Timer.WaitFor(Constants.ENEMY_TURN_FAILSAFE_TIMEOUT, function ()
            State.Session.EnemyTurnFailsafeTimer[brawler.uuid] = nil
            if State.Session.SwarmTurnActive and not State.Session.SwarmTurnComplete[brawler.uuid] then
                debugPrint(brawler.displayName, "enemy turn failsafe expired, force-completing")
                completeSwarmTurn(brawler.uuid, swarmActors)
            end
        end)
        swarmAction(brawler, swarmActors)
    end)
    return true
end

local function startEnemyTurn(swarmActors)
    debugPrint("startEnemyTurn")
    State.Session.BrawlerChunks = {}
    local chunkIndex, brawlersInChunk = 1, 0
    for _, uuid in ipairs(swarmActors) do
        debugPrint("chunk", chunkIndex, M.Utils.getDisplayName(uuid))
        State.Session.BrawlerChunks[chunkIndex] = State.Session.BrawlerChunks[chunkIndex] or {}
        State.Session.BrawlerChunks[chunkIndex][uuid] = M.Roster.getBrawlerByUuid(uuid)
        brawlersInChunk = brawlersInChunk + 1
        if brawlersInChunk >= State.Settings.SwarmChunkSize then
            chunkIndex = chunkIndex + 1
            brawlersInChunk = 0
        end
    end
    startChunk(1, swarmActors)
    -- return chunkIndex
end

-- the FIRST enemy to go uses the built-in AI and takes its turn normally, this keeps the turn open
-- all other enemies go at the same time, using the Brawl AI
-- possible for the first enemy's turn to end early, and then it bleeds over into the player turn, but unusual
local function startSwarmTurn(swarmActors, nonSwarmActors, isBeforePlayer)
    if M.Utils.isToT() and Mods.ToT.PersistentVars.Scenario and Mods.ToT.PersistentVars.Scenario.Round ~= nil and not State.Session.TBSMToTSkippedPrepRound then
        debugPrint("skipping ToT prep round")
        State.Session.TBSMToTSkippedPrepRound = true
        State.Session.SwarmTurnActive = false
        return
    end
    if nonSwarmActors and next(nonSwarmActors) then
        unsetEnemyTurnsComplete(nonSwarmActors)
    end
    if swarmActors and next(swarmActors) then
        debugPrint("startSwarmTurn", isBeforePlayer, #swarmActors)
        for _, uuid in ipairs(swarmActors) do
            debugPrint(M.Utils.getDisplayName(uuid), uuid)
        end
        State.Session.TurnBasedSwarmModePlayerTurnEnded = {}
        State.Session.SwarmTurnActive = true
        State.Session.SwarmActors = swarmActors
        State.Session.SwarmTurnIsBeforePlayer = isBeforePlayer
        startEnemyTurn(swarmActors)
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

-- enemyRun: fire swarm AI on alive members. playerTeam: no-op (engine drives). Dead-filter prevents cursor stall on slots where members died mid-round.
local function fireSwarmSlot(slot)
    if slot.kind == "enemyRun" then
        if not slot.uuids or #slot.uuids == 0 then
            return advancePerPlayerSlotCursor()
        end
        local alive, skipped = {}, {}
        for _, uuid in ipairs(slot.uuids) do
            if Osi.IsDead(uuid) == 0 and M.Roster.getBrawlerByUuid(uuid) then
                table.insert(alive, uuid)
            else
                table.insert(skipped, M.Utils.getDisplayName(uuid) or uuid)
            end
        end
        if #skipped > 0 then
            debugPrint(string.format("fireSwarmSlot enemyRun: skipped %d dead/missing (%s)", #skipped, table.concat(skipped, ", ")))
        end
        if #alive == 0 then
            return advancePerPlayerSlotCursor()
        end
        unsetEnemyTurnsComplete(alive)
        startSwarmTurn(alive, {}, false)
    end
end

advancePerPlayerSlotCursor = function ()
    if not State.Session.PerPlayerSlots then return end
    State.Session.PerPlayerCursor = (State.Session.PerPlayerCursor or 0) + 1
    local slot = State.Session.PerPlayerSlots[State.Session.PerPlayerCursor]
    if not slot then
        debugPrint("Swarm slots exhausted")
        TurnOrder.restoreNaturalInitiative()
        return
    end
    debugPrint("Swarm advance to slot", State.Session.PerPlayerCursor, slot.kind, "#"..#slot.uuids)
    fireSwarmSlot(slot)
    -- Engine may have fired this playerTeam's TurnStarted/TurnEnded earlier during a prior enemyRun's
    -- swarm processing (engine doesn't wait for Brawl). If members already ended, advance immediately.
    if slot.kind == "playerTeam" and isCurrentPlayerTeamSlotFinished() then
        advancePerPlayerSlotCursor()
    end
end

-- Returns true when every player in the currently-active playerTeam slot has ended their turn.
isCurrentPlayerTeamSlotFinished = function ()
    if not State.Session.PerPlayerSlots then return false end
    local slot = State.Session.PerPlayerSlots[State.Session.PerPlayerCursor or 0]
    if not slot or slot.kind ~= "playerTeam" then return false end
    for _, uuid in ipairs(slot.uuids) do
        if not State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid]
                and Utils.isAliveAndCanFight(uuid) then
            return false
        end
    end
    return true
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
            debugPrint("[LATEJOIN] check", M.Utils.getDisplayName(uuid),
                "flag=", tostring(State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid]),
                "alive=", Utils.isAliveAndCanFight(uuid),
                "loseControl=", Utils.hasLoseControlStatus(uuid),
                "isBrawler=", isBrawler)
            -- Only gate on players actually in this combat. Camp-followers and out-of-combat
            -- party members (in State.Session.Players but not brawlers) shouldn't block the
            -- swarm enemy turn from advancing. Also handles late joiners whose flag got stuck
            -- at false because the engine didn't slot them into this round's TurnOrder.
            if isBrawler and Utils.isAliveAndCanFight(uuid) and not State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid] then
                debugPrint("[LATEJOIN] checkAllPlayersFinishedTurns BLOCKED by", M.Utils.getDisplayName(uuid))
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
    State.Session.SwarmTurnActive = false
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
    local numPlayersInBrawlers = 0
    for _, _ in pairs(State.Session.SwarmTurnOrderPlayers) do
        numPlayersInBrawlers = numPlayersInBrawlers + 1
    end
    local numTotalPlayers = 0
    if State.Session.Players then
        for _, _ in pairs(State.Session.Players) do
            numTotalPlayers = numTotalPlayers + 1
        end
    end
    debugPrint("[LATEJOIN] onCombatRoundStarted round=", round, "playersInBrawlers=", numPlayersInBrawlers, "totalPlayers=", numTotalPlayers)
    if State.Session.SwarmCurrentRoundMode then
        local enemyList, excludedEnemyList = getEnemyList(true)
        startSwarmTurn(enemyList, excludedEnemyList, true)
    else
        State.Session.PerPlayerSlots = buildSwarmSlots()
        State.Session.PerPlayerCursor = 0
        advancePerPlayerSlotCursor()
    end
end

local function onCombatEnded()
    State.Session.SwarmTurnComplete = {}
    State.Session.SwarmTurnOrderPlayers = {}
    State.Session.PerPlayerSlots = nil
    State.Session.PerPlayerCursor = 0
    State.Session.SwarmCurrentRoundMode = nil
    State.Session.SwarmTurnActive = false
    resetChunkState()
    TurnOrder.clearAllNaturalInitiative()
    cancelTimers()
    Leaderboard.dumpToConsole()
    Leaderboard.postDataToClients()
end

-- When a player character joins combat mid-round (e.g. late entrance into an
-- in-progress fight), recompute initiative/turn ordering so they get slotted
-- into the swarm turn order correctly. Players present at round start are
-- tracked in SwarmTurnOrderPlayers and skipped here to avoid redundant recalcs.
local function onEnteredCombat(uuid)
    if not uuid then return end
    if M.Osi.IsPartyMember(uuid, 1) == 1 then
        if not State.Session.SwarmTurnOrderPlayers[uuid] then
            debugPrint("[LATEJOIN] Swarm.onEnteredCombat", M.Utils.getDisplayName(uuid),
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
    if State.Session.SwarmCurrentRoundMode == false and State.Session.PerPlayerSlots then
        if Osi.IsDead(uuid) ~= 0 then return end
        if not M.Roster.getBrawlerByUuid(uuid) then return end
        local cursor = State.Session.PerPlayerCursor or 0
        local targetSlot, targetIdx = nil, nil
        for i = math.max(1, cursor), #State.Session.PerPlayerSlots do
            local slot = State.Session.PerPlayerSlots[i]
            if slot and slot.kind == "enemyRun" then
                targetSlot, targetIdx = slot, i
                break
            end
        end
        if not targetSlot then
            -- No upcoming enemyRun; append a new one at end.
            targetSlot = {kind = "enemyRun", uuids = {}}
            table.insert(State.Session.PerPlayerSlots, targetSlot)
            targetIdx = #State.Session.PerPlayerSlots
        end
        for _, existing in ipairs(targetSlot.uuids) do
            if existing == uuid then return end  -- dedup
        end
        table.insert(targetSlot.uuids, uuid)
        debugPrint(string.format("[LATEJOIN] non-party %s appended to slot %d (#%d members)",
            M.Utils.getDisplayName(uuid) or uuid, targetIdx, #targetSlot.uuids))
        -- If we're currently firing this slot, also add to active SwarmActors and fire singleCharacterTurn so Brawl AI runs for them.
        if State.Session.SwarmTurnActive and State.Session.SwarmActors and targetIdx == cursor then
            local brawler = M.Roster.getBrawlerByUuid(uuid)
            if brawler then
                table.insert(State.Session.SwarmActors, uuid)
                State.Session.SwarmTurnComplete[uuid] = false
                local chunkIndex = State.Session.CurrentChunkIndex or 1
                State.Session.BrawlerChunks[chunkIndex] = State.Session.BrawlerChunks[chunkIndex] or {}
                State.Session.BrawlerChunks[chunkIndex][uuid] = brawler
                singleCharacterTurn(brawler, 0, State.Session.SwarmActors)  -- idx=0: fire immediately, no stagger
            end
        end
    end
end

local function onTurnStarted(uuid)
    debugPrint("ON TURN STARTED**********************************", M.Utils.getDisplayName(uuid))
    if uuid and M.Osi.IsPartyMember(uuid, 1) == 1 then
        debugPrint("[LATEJOIN] onTurnStarted player", M.Utils.getDisplayName(uuid),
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
    if uuid then
        local brawlStillActive = State.Session.ActionsInProgress[uuid] and next(State.Session.ActionsInProgress[uuid])
        cancelActionSequenceFailsafeTimer(uuid)
        if brawlStillActive then
            debugPrint(M.Utils.getDisplayName(uuid), "leftover ActionsInProgress", #State.Session.ActionsInProgress[uuid])
            cancelActionTimers({uuid})
            State.Session.ActionsInProgress[uuid] = {}
        end
        if M.Osi.IsPartyMember(uuid, 1) == 0 and State.Session.SwarmTurnActive then
            if not brawlStillActive then
                debugPrint(M.Utils.getDisplayName(uuid), "onTurnEnded: Larian done")
                State.Session.SwarmTurnComplete[uuid] = true
                if State.Session.SwarmBrawlerIndexDelay[uuid] ~= nil then
                    Ext.Timer.Cancel(State.Session.SwarmBrawlerIndexDelay[uuid])
                    State.Session.SwarmBrawlerIndexDelay[uuid] = nil
                end
                -- Check if chunk/swarm can advance (Larian might be the last to finish)
                local swarmActors = State.Session.SwarmActors
                local chunkIndex = State.Session.CurrentChunkIndex or 1
                if State.Session.BrawlerChunks and State.Session.BrawlerChunks[chunkIndex] and isChunkDone(chunkIndex) then
                    if State.Session.ChunkInProgress == chunkIndex then
                        State.Session.ChunkInProgress = nil
                        if State.Session.CurrentChunkTimer then
                            Ext.Timer.Cancel(State.Session.CurrentChunkTimer)
                            State.Session.CurrentChunkTimer = nil
                        end
                        debugPrint("onTurnEnded advance to next chunk", chunkIndex + 1)
                        startChunk(chunkIndex + 1, swarmActors)
                    end
                end
                if swarmActors and checkSwarmTurnComplete(swarmActors) then
                    resetSwarmTurnComplete(swarmActors)
                end
            else
                debugPrint(M.Utils.getDisplayName(uuid), "onTurnEnded: Larian done but Brawl was still active, deferring to Brawl")
            end
        end
        if M.Roster.getBrawlerByUuid(uuid) and M.Osi.IsPartyMember(uuid, 1) == 1 then
            local prevFlag = State.Session.TurnBasedSwarmModePlayerTurnEnded[uuid]
            debugPrint("[LATEJOIN] onTurnEnded player", M.Utils.getDisplayName(uuid), "round=", TurnOrder.getCurrentCombatRound(), "flag was=", tostring(prevFlag))
            -- Stale-event guard: only `false` means a TurnStarted fired since the last startSwarmTurn reset.
            -- Check for this so we don't trip ALL DONE and trigger the after-player swarm early.
            if prevFlag ~= false then
                debugPrint("[LATEJOIN] STALE onTurnEnded skipped for", M.Utils.getDisplayName(uuid))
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
                if isCurrentPlayerTeamSlotFinished() then
                    advancePerPlayerSlotCursor()
                end
            end
        end
    end
end

local function onDied(uuid)
    if uuid then
        if State.Session.SwarmTurnComplete[uuid] ~= nil then
            State.Session.SwarmTurnComplete[uuid] = true
        end
        cancelActionSequenceFailsafeTimer(uuid)
        if State.Session.SwarmBrawlerIndexDelay[uuid] ~= nil then
            Ext.Timer.Cancel(State.Session.SwarmBrawlerIndexDelay[uuid])
            State.Session.SwarmBrawlerIndexDelay[uuid] = nil
        end
        Roster.handleDeath(M.Osi.GetRegion(uuid), uuid)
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
    debugPrint("FlagSet", flag)
    if flag == "HAV_LiftingTheCurse_State_HalsinInShadowfell_480305fb-7b0b-4267-aab6-0090ddc12322" then
        Quests.halsinPortalEvent()
    end
end

local function onReactionInterruptActionNeeded(uuid)
    Movement.pauseTimers()
    if uuid and M.Osi.IsPartyMember(uuid, 1) == 1 then
        pauseTimers()
    end
end

local function onServerInterruptUsed(entity, label, component)
    if component and component.Interrupts then
        for _, interrupt in pairs(component.Interrupts) do
            for interruptEvent, interruptInfo in pairs(interrupt) do
                if interruptEvent.Target and interruptEvent.Target.Uuid and interruptEvent.Target.Uuid.EntityUuid then
                    local targetUuid = interruptEvent.Target.Uuid.EntityUuid
                    debugPrint("interrupted:", M.Utils.getDisplayName(targetUuid), targetUuid)
                    if State.Session.ActionsInProgress[targetUuid] then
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
    -- pause/resume only pair with player-chosen interrupts; auto-triggered ones never paused, so don't resume
    if isAutoTriggered ~= 0 then
        return
    end
    Movement.resumeTimers()
    if uuid and M.Osi.IsPartyMember(uuid, 1) == 1 then
        resumeTimers()
    end
end

-- thank u focus
local function onServerInterruptDecision()
    if Ext.System.ServerInterruptDecision and Ext.System.ServerInterruptDecision.Decisions then
        for _, _ in pairs(Ext.System.ServerInterruptDecision.Decisions) do
            Movement.resumeTimers()
            return resumeTimers()
        end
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
        onEnteredCombat = onEnteredCombat,
        onTurnStarted = onTurnStarted,
        onTurnEnded = onTurnEnded,
        onDied = onDied,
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
