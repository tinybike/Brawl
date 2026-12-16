local debugPrint = Utils.debugPrint
local debugDump = Utils.debugDump
local noop = Utils.noop

local CAST_GRACE_MS = 3000

local function getActionInProgress(casterUuid, requestUuid)
    local actionsInProgress = State.Session.ActionsInProgress[casterUuid]
    if actionsInProgress and next(actionsInProgress) then
        for _, actionInProgress in ipairs(actionsInProgress) do
            -- debugPrint("checking action", actionInProgress.requestUuid, requestUuid)
            if actionInProgress.requestUuid == requestUuid then
                return actionInProgress
            end
        end
    end
end

local function getActionInProgressByName(casterUuid, spellName)
    local actionsInProgress = State.Session.ActionsInProgress[casterUuid]
    if actionsInProgress and next(actionsInProgress) then
        for _, actionInProgress in ipairs(actionsInProgress) do
            -- debugPrint("checking action by name", actionInProgress.spellName, spellName)
            if actionInProgress.spellName == spellName then
                return actionInProgress
            end
        end
    end
end

local function registerActionInProgress(casterUuid, spellName, requestUuid, onCompleted, onFailed)
    State.Session.ActionsInProgress[casterUuid] = State.Session.ActionsInProgress[casterUuid] or {}
    table.insert(State.Session.ActionsInProgress[casterUuid], {
        spellName = spellName,
        requestUuid = requestUuid,
        onCompleted = onCompleted or noop,
        onFailed = onFailed or noop,
        queuedAt = Ext.Utils.MonotonicTime(),
    })
end

-- casts that never report back would block the caster for good, so only recent ones count
local function isCasting(casterUuid)
    local now = Ext.Utils.MonotonicTime()
    for _, actionInProgress in ipairs(State.Session.ActionsInProgress[casterUuid] or {}) do
        if now - actionInProgress.queuedAt < CAST_GRACE_MS then
            return true
        end
    end
    return false
end

local function removeActionInProgress(casterUuid, requestUuid)
    if State.Session.ActionsInProgress[casterUuid] then
        local foundActionInProgress = false
        local actionsInProgressIndex = nil
        local actionsInProgress = State.Session.ActionsInProgress[casterUuid]
        for i, actionInProgress in ipairs(actionsInProgress) do
            if actionInProgress.requestUuid == requestUuid then
                foundActionInProgress = true
                actionsInProgressIndex = i
                break
            end
        end
        if foundActionInProgress then
            for i = actionsInProgressIndex, 1, -1 do
                debugPrint("complete action in progress", i, M.Utils.getDisplayName(casterUuid), actionsInProgress[i].spellName)
                if i < actionsInProgressIndex then
                    actionsInProgress[i].onFailed("stale action cleared")
                end
                table.remove(actionsInProgress, i)
            end
        end
    end
end

local function playAttackSound(attackerUuid, defenderUuid, damageType)
    if damageType == "Slashing" then
        Osi.PlaySound(attackerUuid, "Action_Cast_Slash")
        Osi.PlaySound(defenderUuid, "Action_Impact_Slash")
    elseif damageType == "Piercing" then
        Osi.PlaySound(attackerUuid, "Action_Cast_PiercingThrust")
        Osi.PlaySound(defenderUuid, "Action_Impact_PiercingThrust")
    else
        Osi.PlaySound(attackerUuid, "Action_Cast_Smash")
        Osi.PlaySound(defenderUuid, "Action_Impact_Smash")
    end
end

local function hasExtraAttacksRemaining(uuid)
    return State.Session.ExtraAttacksRemaining[uuid] ~= nil and State.Session.ExtraAttacksRemaining[uuid] > 0
end

local function checkExtraAttacksReady(attackerUuid, defenderUuid)
    return hasExtraAttacksRemaining(attackerUuid) and M.Utils.isAliveAndCanFight(attackerUuid) and M.Utils.isAliveAndCanFight(defenderUuid)
end

local function reapplyAttackDamage(attackerUuid, defenderUuid, damageAmount, damageType)
    Ext.Timer.WaitFor(150, function ()
        if checkExtraAttacksReady(attackerUuid, defenderUuid) then
            playAttackSound(attackerUuid, defenderUuid, damageType)
            Ext.Timer.WaitFor(150, function ()
                if checkExtraAttacksReady(attackerUuid, defenderUuid) then
                    State.Session.ExtraAttacksRemaining[attackerUuid] = State.Session.ExtraAttacksRemaining[attackerUuid] - 1
                    debugPrint("Applying damage", defenderUuid, damageAmount, damageType)
                    Osi.ApplyDamage(defenderUuid, damageAmount, damageType, "")
                    Osi.ApplyStatus(defenderUuid, "INTERRUPT_RIPOSTE", 1)
                    Leaderboard.updateDamage(attackerUuid, defenderUuid, damageAmount)
                    reapplyAttackDamage(attackerUuid, defenderUuid, damageAmount, damageType)
                else
                    State.Session.ExtraAttacksRemaining[attackerUuid] = nil
                end
            end)
        else
            State.Session.ExtraAttacksRemaining[attackerUuid] = nil
        end
    end)
end

local function useActionPointSurplus(uuid, resourceType)
    local pointSurplus = math.floor(M.Osi.GetActionResourceValuePersonal(uuid, resourceType, 0) - 1)
    if pointSurplus > 0 then
        Resources.decreaseActionResource(uuid, resourceType, pointSurplus)
    end
    return pointSurplus
end

local function useBonusAttacks(uuid)
    local numBonusAttacks = 0
    if M.Osi.GetEquippedWeapon(uuid) ~= nil then
        if M.Osi.HasActiveStatus(uuid, "GREAT_WEAPON_MASTER_BONUS_ATTACK") == 1 then
            Osi.RemoveStatus(uuid, "GREAT_WEAPON_MASTER_BONUS_ATTACK", "")
            numBonusAttacks = numBonusAttacks + 1
        end
        if M.Osi.HasActiveStatus(uuid, "POLEARM_MASTER_BONUS_ATTACK") == 1 then
            Osi.RemoveStatus(uuid, "POLEARM_MASTER_BONUS_ATTACK", "")
            numBonusAttacks = numBonusAttacks + 1
        end
    else
        if M.Osi.HasActiveStatus(uuid, "MARTIAL_ARTS_BONUS_UNARMED_STRIKE") == 1 then
            Osi.RemoveStatus(uuid, "MARTIAL_ARTS_BONUS_UNARMED_STRIKE", "")
            numBonusAttacks = numBonusAttacks + 1
        end
    end
    if not State.Settings.TurnBasedSwarmMode then
        numBonusAttacks = numBonusAttacks + useActionPointSurplus(uuid, "ActionPoint")
        numBonusAttacks = numBonusAttacks + useActionPointSurplus(uuid, "BonusActionPoint")
    end
    return numBonusAttacks
end

local function handleExtraAttacks(attackerUuid, defenderUuid, storyActionID, damageType, damageAmount)
    if State.Settings.TurnBasedSwarmMode then
        return
    end
    if attackerUuid ~= nil and defenderUuid ~= nil and storyActionID ~= nil and damageAmount ~= nil and damageAmount > 0 then
        if State.Session.StoryActionIDs[storyActionID] and State.Session.StoryActionIDs[storyActionID].spellName then
            local spellName = State.Session.StoryActionIDs[storyActionID].spellName
            debugPrint("Handle extra attacks", spellName, attackerUuid, defenderUuid, storyActionID, damageType, damageAmount)
            State.Session.StoryActionIDs[storyActionID] = nil
            local spell = Spells.getSpellByName(spellName)
            if spell ~= nil and spell.triggersExtraAttack == true and State.Session.ExtraAttacksRemaining[attackerUuid] == nil then
                local brawler = M.Roster.getBrawlerByUuid(attackerUuid)
                if brawler and M.Utils.isAliveAndCanFight(attackerUuid) and M.Utils.isAliveAndCanFight(defenderUuid) then
                    local numBonusAttacks = useBonusAttacks(attackerUuid)
                    debugPrint("Initiating extra attacks", attackerUuid, spellName, storyActionID, brawler.numExtraAttacks, numBonusAttacks)
                    State.Session.ExtraAttacksRemaining[attackerUuid] = brawler.numExtraAttacks + numBonusAttacks
                    reapplyAttackDamage(attackerUuid, defenderUuid, damageAmount, damageType)
                end
            end
        end
    end
end

local function buildTarget(uuid, targetingType)
    local entity = Ext.Entity.Get(uuid)
    local target = {
        Target = entity,
        TargetingType = targetingType,
    }
    if entity and entity.Transform then
        local pos = entity.Transform.Transform.Translate
        target.Position = {pos[1], pos[2], pos[3]}
    end
    -- If target is dead, use position-only targeting so AoE spells still work
    if M.Osi.IsDead(uuid) == 1 then
        debugPrint("buildTarget: target is dead, using position-only", M.Utils.getDisplayName(uuid))
        target.Target = nil
    end
    return target
end

local function buildTargets(casterUuid, spellName, targetUuid, targetingType, isFriendlyTarget)
    local targets = {buildTarget(targetUuid, targetingType)}
    local spell = isFriendlyTarget and M.Spells.getSpellByName(spellName)
    if spell and spell.amountOfTargets and spell.amountOfTargets > 1 then
        local spellRange = M.Utils.convertSpellRangeToNumber(M.Utils.getSpellRange(spellName), casterUuid)
        local brawlersInLevel = State.Session.Brawlers[M.Osi.GetRegion(casterUuid)]
        if brawlersInLevel and spellRange then
            for extraTargetUuid, _ in pairs(brawlersInLevel) do
                if #targets >= spell.amountOfTargets then
                    break
                end
                if extraTargetUuid ~= targetUuid and M.Osi.IsDead(extraTargetUuid) == 0 and M.Osi.IsAlly(casterUuid, extraTargetUuid) == 1 and M.Osi.GetDistanceTo(casterUuid, extraTargetUuid) <= spellRange then
                    table.insert(targets, buildTarget(extraTargetUuid, targetingType))
                end
            end
        end
    end
    return targets
end

local function buildSpell(entity, spellName, stats)
    local originatorPrototype = M.Utils.getOriginatorPrototype(spellName, stats)
    -- Players use spellbook source (game handles resources/cooldowns natively)
    -- NPCs use Osiris source (avoids CantCast issues with turn state)
    local uuid = entity.Uuid and entity.Uuid.EntityUuid
    if uuid and M.Osi.IsPlayer(uuid) == 1 then
        if entity.SpellBookPrepares and entity.SpellBookPrepares.PreparedSpells then
            for _, preparedSpell in ipairs(entity.SpellBookPrepares.PreparedSpells) do
                if preparedSpell.OriginatorPrototype == originatorPrototype then
                    return {
                        OriginatorPrototype = originatorPrototype,
                        ProgressionSource = preparedSpell.ProgressionSource,
                        Prototype = spellName,
                        Source = preparedSpell.Source,
                        SourceType = preparedSpell.SourceType,
                    }
                end
            end
        end
    end
    return {
        OriginatorPrototype = originatorPrototype,
        ProgressionSource = Constants.NULL_UUID,
        Prototype = spellName,
        Source = Constants.NULL_UUID,
        SourceType = "Osiris",
    }
end

local function submitSpellRequest(request, insertAtFront)
    local queuedRequests = Ext.System.ServerCastRequest.OsirisCastRequests
    local isPausedRequest = State.Settings.TruePause and Pause.isInFTB(request.Caster)
    if insertAtFront or isPausedRequest then
        for i = #queuedRequests, 1, -1 do
            queuedRequests[i + 1] = queuedRequests[i]
        end
        queuedRequests[1] = request
    else
        queuedRequests[#queuedRequests + 1] = request
    end
    debugPrint(M.Utils.getDisplayName(request.Caster.Uuid.EntityUuid), "inserted cast request", #queuedRequests, request.Spell.Prototype, isPausedRequest, request.RequestGuid)
end

local function getCastOptions(casterUuid)
    if State.Settings.HogwildMode then
        return {"IgnoreHasSpell", "ShowPrepareAnimation", "IgnoreSpellRolls", "IgnoreTargetChecks", "IgnoreCastChecks"}
    end
    local isPlayer = casterUuid and M.Osi.IsPlayer(casterUuid) == 1
    if isPlayer then
        -- Players use FromClient so that game handles resources/cooldowns natively
        if State.Settings.TurnBasedSwarmMode then
            return {"FromClient", "ShowPrepareAnimation", "NoMovement"}
        end
        return {"FromClient", "ShowPrepareAnimation", "AvoidDangerousAuras", "NoMovement"}
    else
        -- NPCs use IgnoreHasSpell with Osiris source
        if State.Settings.TurnBasedSwarmMode then
            return {"IgnoreHasSpell", "ShowPrepareAnimation", "NoMovement"}
        end
        return {"IgnoreHasSpell", "ShowPrepareAnimation", "AvoidDangerousAuras", "NoMovement"}
    end
end

-- thank u focus and mazzle
local function buildSpellRequest(casterUuid, spellName, targetUuid, requestUuid, isFriendlyTarget, castOptions)
    local stats = Ext.Stats.Get(spellName)
    if not stats then
        return nil
    end
    local casterEntity = Ext.Entity.Get(casterUuid)
    return {
        CastOptions = castOptions or getCastOptions(casterUuid),
        Caster = casterEntity,
        -- Item = nil,
        -- NetGuid = "",
        -- Originator = {
        --     ActionGuid = Constants.NULL_UUID,
        --     CanApplyConcentration = true,
        --     InterruptId = "",
        --     PassiveId = "",
        --     StatusId = "",
        -- },
        RequestGuid = requestUuid or Utils.createUuid(),
        Spell = buildSpell(casterEntity, spellName, stats),
        -- StoryActionId = 0,
        Targets = buildTargets(casterUuid, spellName, targetUuid, stats.SpellType, isFriendlyTarget),
        -- field_70 = nil,
        field_A8 = 1,
    }
end

local function queueSpellRequest(casterUuid, spellName, targetUuid, requestUuid, isFriendlyTarget, castOptions, insertAtFront)
    local request = buildSpellRequest(casterUuid, spellName, targetUuid, requestUuid, isFriendlyTarget, castOptions)
    if not request then
        return false
    end
    submitSpellRequest(request, insertAtFront)
    return request
end

local function useSpell(casterUuid, targetUuid, spellName, isFriendlyTarget, variant, upcastLevel, onSubmitted, onCompleted, onFailed)
    onSubmitted = onSubmitted or noop
    onCompleted = onCompleted or noop
    onFailed = onFailed or noop
    debugPrint(M.Utils.getDisplayName(casterUuid), "casting on target", spellName, targetUuid, M.Utils.getDisplayName(targetUuid))
    if targetUuid == nil then
        return onFailed("no target")
    end
    if variant ~= nil then
        spellName = variant
    end
    if upcastLevel ~= nil then
        spellName = spellName .. "_" .. tostring(upcastLevel)
    end
    -- variant/upcast names don't always exist as stats
    if not Ext.Stats.Get(spellName) then
        return onFailed("no stats for " .. spellName)
    end
    if State.Settings.TurnBasedSwarmMode then
        local spellRange = Movement.getSpellReach(casterUuid, targetUuid, spellName)
        local distanceTo = M.Osi.GetDistanceTo(casterUuid, targetUuid)
        if distanceTo ~= nil and math.floor(distanceTo) > spellRange then
            local err = "cast failed, out of range" .. M.Utils.getDisplayName(casterUuid) .. " " .. M.Utils.getDisplayName(targetUuid) .. " " .. tostring(distanceTo) .. " " .. tostring(spellRange) .. " " .. spellName
            debugPrint(err)
            return onFailed(err)
        end
        if spellRange > 2 and M.Osi.HasLineOfSight(casterUuid, targetUuid) == 0 then
            local spell = Spells.getSpellByName(spellName)
            if spell and not spell.isAutoPathfinding then
                local err = "cast failed, no line of sight" .. M.Utils.getDisplayName(casterUuid) .. " " .. M.Utils.getDisplayName(targetUuid) .. " " .. spellName
                debugPrint(err)
                return onFailed(err)
            end
        end
    end
    local retried = false
    local function onCastFailed(err)
        -- our own reaction (an AoO mostly) going off between queue and cast drops the cast. swarm retries on its own
        if tostring(err) ~= "Canceled" or retried or State.Settings.TurnBasedSwarmMode then
            -- spells like the GWM bonus attack only work right after a crit or kill and get canceled otherwise
            local brawler = tostring(err) == "Canceled" and M.Roster.getBrawlerByUuid(casterUuid)
            if brawler and not spellName:find("MainHandAttack", 1, true) and not spellName:find("UnarmedAttack", 1, true) then
                brawler.canceledSpells = brawler.canceledSpells or {}
                brawler.canceledSpells[spellName] = Ext.Utils.MonotonicTime() + 12000
            end
            return onFailed(err)
        end
        retried = true
        Ext.Timer.WaitFor(Constants.TIME_BETWEEN_ACTIONS, function ()
            local distance = Osi.GetDistanceTo(casterUuid, targetUuid)
            if not State.Settings.ModEnabled or not Utils.canAct(casterUuid) or Osi.IsDead(targetUuid) == 1
                    or not distance or distance > Movement.getSpellReach(casterUuid, targetUuid, spellName) then
                return onFailed(err)
            end
            debugPrint(M.Utils.getDisplayName(casterUuid), "cast got canceled, trying once more", spellName)
            local retry = buildSpellRequest(casterUuid, spellName, targetUuid, Utils.createUuid(), isFriendlyTarget)
            if not retry then
                return onFailed(err)
            end
            registerActionInProgress(casterUuid, spellName, retry.RequestGuid, onCompleted, onCastFailed)
            submitSpellRequest(retry)
        end)
    end
    local request = buildSpellRequest(casterUuid, spellName, targetUuid, Utils.createUuid(), isFriendlyTarget)
    if not request then
        return onFailed("no spell request")
    end
    registerActionInProgress(casterUuid, spellName, request.RequestGuid, onCompleted, onCastFailed)
    submitSpellRequest(request)
    onSubmitted(request)
end

local function useSpellOnTarget(attackerUuid, targetUuid, spellName, isFriendlyTarget, onSubmitted, onCompleted, onFailed)
    debugPrint(M.Utils.getDisplayName(attackerUuid), "useSpellOnTarget", attackerUuid, targetUuid, spellName)
    return useSpell(attackerUuid, targetUuid, spellName, isFriendlyTarget, nil, nil, onSubmitted, onCompleted, onFailed)
end

local function startRage(uuid, rage, onSubmitted, onCompleted, onFailed)
    Actions.useSpellOnTarget(uuid, uuid, rage, true, onSubmitted, function (spellName)
        if not Utils.startsWith(spellName, "Shout_Rage_Giant") then
            return onCompleted(spellName)
        end
        Swarm.cancelActionSequenceFailsafeTimer(uuid)
        Ext.Timer.WaitFor(Constants.TIME_BETWEEN_ACTIONS, function ()
            Actions.useSpellOnTarget(uuid, uuid, "Shout_ElementalCleaver_Thunder", true, onSubmitted, onCompleted, onFailed)
        end)
    end, onFailed)
end

local function startAuras(uuid, auras, onSubmitted, onCompleted, onFailed)
    debugPrint(M.Utils.getDisplayName(uuid), "startAuras", #auras)
    local function startAura(index)
        if index > #auras then
            return onCompleted(auras[#auras])
        end
        local aura = auras[index]
        if not M.Pick.checkConditions({caster = uuid, target = uuid}, M.Spells.getSpellByName(aura)) then
            debugPrint(M.Utils.getDisplayName(uuid), aura, "aura checkCondition failed, going to next aura...")
            return startAura(index + 1)
        end
        Actions.useSpellOnTarget(uuid, uuid, aura, true, onSubmitted, function (spellName)
            debugPrint(M.Utils.getDisplayName(uuid), spellName, "aura successfully activated")
            Swarm.cancelActionSequenceFailsafeTimer(uuid)
            Ext.Timer.WaitFor(Constants.TIME_BETWEEN_ACTIONS, function ()
                startAura(index + 1)
            end)
        end, onFailed)
    end
    startAura(1)
end

return {
    getActionInProgress = getActionInProgress,
    getActionInProgressByName = getActionInProgressByName,
    removeActionInProgress = removeActionInProgress,
    isCasting = isCasting,
    handleExtraAttacks = handleExtraAttacks,
    submitSpellRequest = submitSpellRequest,
    queueSpellRequest = queueSpellRequest,
    useSpell = useSpell,
    useSpellOnTarget = useSpellOnTarget,
    startRage = startRage,
    startAuras = startAuras,
}
