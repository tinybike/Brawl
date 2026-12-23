local debugPrint = Utils.debugPrint
local debugDump = Utils.debugDump

-- after a few of these, leave the target alone for a bit (melee stuck on something it can't reach)
local MAX_TARGET_STRIKES = 3
local AVOID_TARGET_MS = 20000
local RETRY_PREP_MS = 18000
local RETRY_HELP_MS = 10000
local SAME_HELPER_MS = 30000
local HELP_MAX_MS = Constants.MOVEMENT_MAX_TIME + Constants.ACTION_MAX_TIME
-- fails before the helper has gone anywhere, so there's still time to attack
local CANT_REACH_ERRORS = {
    ["path not found"] = true,
    ["no valid points"] = true,
    ["can't move"] = true,
    ["target too far"] = true,
    ["out of movement"] = true,
    interpolation = true,
    nodes = true,
}
local STRIKE_ERRORS = {
    InvalidTarget = true,
    ["still out of range"] = true,
    ["path not found"] = true,
    ["no valid points"] = true,
    ["target too far"] = true,
}
local NO_HEAL_ERRORS = {
    ["no friendly actions available"] = true,
    ["no direct heals found (self)"] = true,
    ["no direct heals found (other)"] = true,
}

local function noteBadTarget(brawler, targetUuid, err)
    local now = Ext.Utils.MonotonicTime()
    brawler.badTargets = brawler.badTargets or {}
    local bad = brawler.badTargets[targetUuid]
    if not bad or now - bad.time > AVOID_TARGET_MS then
        bad = {strikes = 0}
        brawler.badTargets[targetUuid] = bad
    end
    bad.strikes = bad.strikes + 1
    bad.time = now
    debugPrint(brawler.displayName, "strike on target", M.Utils.getDisplayName(targetUuid), err, bad.strikes)
    if (bad.strikes >= MAX_TARGET_STRIKES or err == "target too far") and not brawler.lockedOnTarget then
        bad.avoidUntil = now + AVOID_TARGET_MS
        if brawler.targetUuid == targetUuid then
            brawler.targetUuid = nil
        end
    end
end

local function isAvoided(brawler, targetUuid)
    local bad = brawler.badTargets and brawler.badTargets[targetUuid]
    return bad ~= nil and bad.avoidUntil ~= nil and bad.avoidUntil > Ext.Utils.MonotonicTime()
end

local function actOnHostileTarget(brawler, target, bonusActionOnly, onSubmitted, onCompleted, onFailed)
    if not brawler or not target then
        return onFailed("brawler/target not found")
    end
    local targetUuid = target.uuid
    local function failed(err)
        local reason = tostring(err)
        if STRIKE_ERRORS[reason] then
            noteBadTarget(brawler, targetUuid, reason)
        end
        onFailed(err)
    end
    local distanceToTarget = M.Osi.GetDistanceTo(brawler.uuid, target.uuid)
    local entity = Ext.Entity.Get(brawler.uuid)
    if not entity or not entity.SpellBookPrepares then
        return onFailed("no prepared spells")
    end
    local preparedSpells = entity.SpellBookPrepares.PreparedSpells
    local damageAmountNeeded = M.Osi.GetHitpoints(target.uuid)
    local companion = nil
    if M.Osi.IsPlayer(brawler.uuid) == 1 then
        local playerClosestToTarget = M.Osi.GetClosestAlivePlayer(target.uuid) or brawler.uuid
        companion = {
            allowAoE = M.Osi.HasPassive(brawler.uuid, "SculptSpells") == 1,
            targetDistanceToParty = M.Osi.GetDistanceTo(target.uuid, playerClosestToTarget),
        }
    end
    local actionToTake = Pick.decideActionOnTarget(brawler, target.uuid, preparedSpells, distanceToTarget, {"Control", "Damage"}, damageAmountNeeded, bonusActionOnly, companion)
    debugPrint(brawler.displayName, "Action to take on hostile target", actionToTake, brawler.uuid, target.uuid, target.displayName, brawler.archetype, bonusActionOnly)
    -- nothing in the spellbook fits (no resources, target immune to all of it), a weapon attack still beats standing there.
    -- not on defense, that could walk a companion out of the perimeter
    if not actionToTake and not bonusActionOnly and not (companion and State.Settings.CompanionTactics == "Defense") then
        local hasRanged = M.Utils.getEquippedRangedWeapon(brawler.uuid) ~= nil
        if hasRanged and distanceToTarget > M.Utils.getMeleeWeaponRange(brawler.uuid) then
            actionToTake = "Projectile_MainHandAttack"
        else
            actionToTake = "Target_MainHandAttack"
        end
        -- oozes and some summons don't have one, and no action left means it'd just fail
        if not Resources.hasEnoughToCastSpell(brawler.uuid, actionToTake) then
            actionToTake = nil
        end
        debugPrint(brawler.displayName, "no spell picked, falling back to", actionToTake)
    end
    if not actionToTake then
        debugPrint("***No hostile actions available for", brawler.uuid, brawler.displayName, bonusActionOnly)
        return onFailed("no hostile actions found")
    end
    -- in real time a ranged character whose shot got blocked (darkness, fog, a wall) could pick a melee attack and
    -- run all the way over. Skip this pulse, shooting into the cloud is still fine
    if not State.Settings.TurnBasedSwarmMode and not M.Utils.isMeleeArchetype(brawler.archetype or "")
            and distanceToTarget > M.Utils.getMeleeWeaponRange(brawler.uuid) + 1
            and M.Osi.HasLineOfSight(brawler.uuid, target.uuid) == 0 then
        local spell = M.Spells.getSpellByName(actionToTake)
        if spell and spell.targetRadius == "MeleeMainWeaponRange" then
            return onFailed("no line of sight")
        end
    end
    brawler.targetUuid = target.uuid -- or in onSubmitted?
    Movement.moveIntoPositionForSpell(brawler.uuid, target.uuid, actionToTake, bonusActionOnly, function ()
        debugPrint(brawler.displayName, "movement completed (hostile)", target.displayName, actionToTake)
        local castTargetUuid = M.Spells.isShout(actionToTake) and brawler.uuid or target.uuid
        Actions.useSpellOnTarget(brawler.uuid, castTargetUuid, actionToTake, false, onSubmitted, function ()
            debugPrint(brawler.displayName, "complete (hostile)", bonusActionOnly)
            if brawler.badTargets then
                brawler.badTargets[targetUuid] = nil
            end
            onCompleted(actionToTake)
        end, failed)
    end, failed)
end

local function actOnFriendlyTarget(brawler, target, bonusActionOnly, onSubmitted, onCompleted, onFailed)
    local distanceToTarget = M.Osi.GetDistanceTo(brawler.uuid, target.uuid)
    local entity = Ext.Entity.Get(brawler.uuid)
    if not entity or not entity.SpellBookPrepares then
        return onFailed("no prepared spells")
    end
    local preparedSpells = entity.SpellBookPrepares.PreparedSpells
    if not preparedSpells then
        return onFailed("no prepared spells")
    end
    local healingAmountNeeded = M.Osi.GetMaxHitpoints(target.uuid) - M.Osi.GetHitpoints(target.uuid)
    -- todo: Utility/Buff spells
    debugPrint(brawler.displayName, "acting on friendly target", brawler.uuid, target.displayName, bonusActionOnly)
    local spellTypes = {"Healing"}
    if brawler.uuid == target.uuid and not M.State.hasDirectHeal(brawler.uuid, preparedSpells, false, bonusActionOnly) then
        debugPrint(brawler.displayName, "No direct heals found (self)", bonusActionOnly)
        return onFailed("no direct heals found (self)")
    end
    if brawler.uuid ~= target.uuid and not M.State.hasDirectHeal(brawler.uuid, preparedSpells, true, bonusActionOnly) then
        debugPrint(brawler.displayName, "No direct heals found (other)", bonusActionOnly)
        return onFailed("no direct heals found (other)")
    end
    local companion = nil
    if M.Osi.IsPlayer(brawler.uuid) == 1 then
        companion = {targetDistanceToParty = 0, allowAoE = true}
    end
    local actionToTake = Pick.decideActionOnTarget(brawler, target.uuid, preparedSpells, distanceToTarget, spellTypes, healingAmountNeeded, bonusActionOnly, companion)
    debugPrint(brawler.displayName, "Action to take on friendly target", actionToTake, brawler.uuid, bonusActionOnly)
    if not actionToTake then
        debugPrint(brawler.displayName, "No friendly actions available for", brawler.uuid, bonusActionOnly)
        return onFailed("no friendly actions available")
    end
    Movement.moveIntoPositionForSpell(brawler.uuid, target.uuid, actionToTake, bonusActionOnly, function ()
        local targetUuid = M.Spells.isShout(actionToTake) and brawler.uuid or target.uuid
        Actions.useSpellOnTarget(brawler.uuid, targetUuid, actionToTake, true, onSubmitted, onCompleted, onFailed)
    end, onFailed)
end

local function findTarget(brawler, bonusActionOnly, onSubmitted, onCompleted, onFailed)
    local brawlers = M.Roster.getBrawlers()
    if brawlers and next(brawlers) then
        local userId
        local wasHealRequested = false
        if M.Osi.IsPlayer(brawler.uuid) == 1 then
            userId = Osi.GetReservedUserID(brawler.uuid)
            wasHealRequested = State.Session.HealRequested[userId]
        end
        local weightedTargets = M.Pick.getWeightedTargets(brawler, brawlers, bonusActionOnly, M.Pick.whoNeedsHealing(brawler.uuid))
        debugDump(weightedTargets)
        if brawler.badTargets then
            local kept = {}
            for uuid, weight in pairs(weightedTargets) do
                if not isAvoided(brawler, uuid) then
                    kept[uuid] = weight
                end
            end
            -- nobody else around, better to keep trying than to stand still
            if next(kept) then
                weightedTargets = kept
            end
        end
        -- the heal check can say yes and then nothing's castable (resources, range). hit something instead of idling
        local function attackInstead(err)
            local hostileUuid, hostileWeight
            if NO_HEAL_ERRORS[err] then
                for uuid, weight in pairs(weightedTargets) do
                    if (hostileWeight == nil or weight < hostileWeight) and M.Utils.isHostileTarget(brawler.uuid, uuid) then
                        hostileUuid, hostileWeight = uuid, weight
                    end
                end
            end
            if not hostileUuid then
                return onFailed(err)
            end
            debugPrint(brawler.displayName, "no heal to give, attacking instead", M.Utils.getDisplayName(hostileUuid))
            return actOnHostileTarget(brawler, brawlers[hostileUuid], bonusActionOnly, onSubmitted, onCompleted, onFailed)
        end
        if wasHealRequested then
            local friendlyTargetUuid = M.Pick.whoNeedsHealing(brawler.uuid)
            if friendlyTargetUuid and brawlers[friendlyTargetUuid] then
                debugPrint(brawler.displayName, "actOnFriendlyTarget", brawler.uuid, friendlyTargetUuid, M.Utils.getDisplayName(friendlyTargetUuid), bonusActionOnly)
                return actOnFriendlyTarget(brawler, brawlers[friendlyTargetUuid], bonusActionOnly, function (request)
                    State.Session.HealRequested[userId] = false
                    onSubmitted(request)
                end, onCompleted, attackInstead)
            end
        end
        local targetUuid = M.Pick.decideOnTarget(weightedTargets)
        if targetUuid then
            local targetBrawler = brawlers[targetUuid]
            if targetBrawler then
                if M.Utils.isHostileTarget(brawler.uuid, targetUuid) then
                    return actOnHostileTarget(brawler, targetBrawler, bonusActionOnly, onSubmitted, onCompleted, onFailed)
                else
                    return actOnFriendlyTarget(brawler, targetBrawler, bonusActionOnly, onSubmitted, onCompleted, attackInstead)
                end
            end
        end
    end
    if not bonusActionOnly then
        debugPrint(brawler.displayName, "can't find a target, holding position", brawler.uuid, bonusActionOnly)
        Movement.holdPosition(brawler.uuid)
    end
    return onFailed("can't find target")
end

-- Total AI Control and Cheaters Spell Scroll hand a companion to the game's own AI with these
local GAME_AI_STATUSES = {"TAC_COMBAT_CONTROL", "XEL_CSS_AUTOMATEPLAYER_ENABLED", "XEL_CSS_AUTOMATEFOLLOWER_ENABLED"}

local function playedByGameAI(uuid)
    for _, status in ipairs(GAME_AI_STATUSES) do
        if M.Osi.HasActiveStatus(uuid, status) == 1 then
            return true
        end
    end
    return false
end

local function willHelp(brawler)
    local mode = State.Settings.HelpDowned
    if mode == "Never" then return false end
    if State.Settings.TurnBasedSwarmMode and Resources.getActionPointsRemaining(brawler.uuid) == 0 then return false end
    if mode == "Not on Offense" then return State.Settings.CompanionTactics ~= "Offense" end
    if mode == "Healers only" then
        local a = brawler.archetype or State.getArchetype(brawler.uuid) or ""
        return a:find("healer", 1, true) ~= nil
    end
    return true
end

-- casts can vanish without an event, so a help only counts for as long as it could still be going
local function isBeingHelped(player)
    return player.help ~= nil and Ext.Utils.MonotonicTime() < player.help.expires
end

local function isWalkingToHelp(uuid)
    for _, player in pairs(State.Session.Players) do
        if isBeingHelped(player) and player.help.helper == uuid then
            return Movement.getActiveMovement(uuid) ~= nil
        end
    end
    return false
end

local function canTryHelp(uuid, playerUuid, player)
    local now = Ext.Utils.MonotonicTime()
    if isBeingHelped(player) or now < (player.skipHelpUntil or 0) or now < (player.failedHelpers and player.failedHelpers[uuid] or 0) then
        return false
    end
    -- lying on a ledge or across a gap: keep fighting instead of dashing around below them
    if M.Movement.findPathToTargetUuid(uuid, playerUuid) then
        return true
    end
    -- pretty much everyone can jump, just not always that far
    local teleport = Movement.selectTeleport(uuid)
    if teleport == "Projectile_Jump" then
        return M.Osi.GetDistanceTo(uuid, playerUuid) <= M.Movement.calculateJumpDistance(uuid)
    end
    return teleport ~= nil
end

local function giveUpHelp(player, err)
    local help = player.help
    player.help = nil
    -- far away in swarm takes a few turns, that's fine as long as they're getting closer
    local distance = Osi.GetDistanceTo(help.helper, help.target)
    if distance and distance < help.distance - 3 then
        return
    end
    local now = Ext.Utils.MonotonicTime()
    player.failedHelpers = player.failedHelpers or {}
    player.failedHelpers[help.helper] = now + SAME_HELPER_MS
    if not CANT_REACH_ERRORS[err] then
        player.skipHelpUntil = now + RETRY_HELP_MS
    end
end

-- for casts that timed out, those never call onFailed
local function stopHelping(uuid)
    for _, player in pairs(State.Session.Players) do
        if player.help and player.help.helper == uuid then
            giveUpHelp(player, "timed out")
        end
    end
end

local function act(brawler, bonusActionOnly, onSubmitted, onCompleted, onFailed)
    onSubmitted = onSubmitted or Utils.noop
    onCompleted = onCompleted or Utils.noop
    onFailed = onFailed or Utils.noop
    if not brawler or not brawler.uuid or not Utils.canAct(brawler.uuid) or Roster.isExcludedFromAI(brawler.uuid) then
        return onFailed("can't act or brawler not found")
    end
    if State.Settings.DisableEnemyAI and M.Osi.IsPlayer(brawler.uuid) == 0 then
        return onFailed("enemy AI disabled")
    end
    if State.Settings.TurnBasedSwarmMode and M.Osi.IsPartyMember(brawler.uuid, 1) == 1 and playedByGameAI(brawler.uuid) then
        return onFailed("the game's AI is playing this one")
    end
    -- moving for a new action flushes the osiris queue, which cancels the cast still going from the last pulse
    if not State.Settings.TurnBasedSwarmMode and M.Osi.IsInForceTurnBasedMode(brawler.uuid) == 0 and Actions.isCasting(brawler.uuid) then
        return onFailed("still casting")
    end
    if M.Utils.isPlayerOrAlly(brawler.uuid) and not bonusActionOnly and willHelp(brawler) then
        local players = State.Session.Players
        for playerUuid, player in pairs(players) do
            local distance = brawler.uuid ~= playerUuid and M.Utils.isDowned(playerUuid) and M.Osi.GetDistanceTo(playerUuid, brawler.uuid)
            if distance and distance < Constants.HELP_DOWNED_MAX_RANGE and canTryHelp(brawler.uuid, playerUuid, player) then
                local help = {helper = brawler.uuid, target = playerUuid, distance = distance, expires = Ext.Utils.MonotonicTime() + HELP_MAX_MS}
                player.help = help
                brawler.targetUuid = nil
                debugPrint(brawler.displayName, "Helping target", playerUuid, M.Utils.getDisplayName(playerUuid))
                -- never got there or got interrupted: let someone else try, nobody did before and they stayed down
                local function helpFailed(err)
                    -- an old walk timing out, someone else could be helping by now
                    if player.help ~= help then
                        return onFailed(err)
                    end
                    giveUpHelp(player, err)
                    if not CANT_REACH_ERRORS[err] then
                        return onFailed(err)
                    end
                    if State.Settings.TurnBasedSwarmMode and Resources.getActionPointsRemaining(brawler.uuid) == 0 then
                        return onFailed("no action left")
                    end
                    act(brawler, bonusActionOnly, onSubmitted, onCompleted, onFailed)
                end
                return Movement.moveIntoPositionForSpell(brawler.uuid, playerUuid, "Target_Help", bonusActionOnly, function ()
                    -- dashing over took the action, help them next turn
                    if State.Settings.TurnBasedSwarmMode and Resources.getActionPointsRemaining(brawler.uuid) == 0 then
                        player.help = nil
                        return onFailed("no action left")
                    end
                    Actions.useSpellOnTarget(brawler.uuid, playerUuid, "Target_Help", true, onSubmitted, onCompleted, helpFailed)
                end, helpFailed)
            end
        end
    end
    -- barbarians rage first and paladins turn their auras on, in real time too. If the game refuses (heavy armor,
    -- silence) fight without it for a while instead of trying the same thing every turn
    if (brawler.skipPrepUntil or 0) < Ext.Utils.MonotonicTime() then
        local function prepFailed(err)
            brawler.skipPrepUntil = Ext.Utils.MonotonicTime() + RETRY_PREP_MS
            onFailed(err)
        end
        if Pick.shouldRage(brawler.uuid, brawler.rage) then
            return Actions.startRage(brawler.uuid, brawler.rage, onSubmitted, onCompleted, prepFailed)
        end
        if Pick.shouldUseAuras(brawler.uuid, brawler.auras) then
            return Actions.startAuras(brawler.uuid, brawler.auras, onSubmitted, onCompleted, prepFailed)
        end
    end
    -- Doesn't currently have an attack target, so let's find one
    if brawler.targetUuid == nil then
        debugPrint(brawler.displayName, "Find target (no current target)", brawler.uuid, bonusActionOnly)
        return findTarget(brawler, bonusActionOnly, onSubmitted, onCompleted, onFailed)
    end
    -- We have a target and the target is alive
    local brawlers = M.Roster.getBrawlers()
    -- someone you talked down is still the remembered target, and every hit restarted the "you attacked" scene
    if brawlers[brawler.targetUuid] and M.Utils.isAliveAndCanFight(brawler.targetUuid) and M.Utils.isVisible(brawler.uuid, brawler.targetUuid)
            and M.Utils.isHostileTarget(brawler.uuid, brawler.targetUuid) then
        local target = brawlers[brawler.targetUuid]
        if not State.Settings.TurnBasedSwarmMode or M.Movement.findPathToTargetUuid(brawler.uuid, brawler.targetUuid) then
            if brawler.lockedOnTarget and M.Utils.isValidHostileTarget(brawler.uuid, brawler.targetUuid) then
                debugPrint(brawler.displayName, "Locked-on target, attacking", M.Utils.getDisplayName(brawler.targetUuid), bonusActionOnly)
                return actOnHostileTarget(brawler, target, bonusActionOnly, onSubmitted, onCompleted, onFailed)
            end
            if M.Utils.isPlayerOrAlly(brawler.uuid) and State.Settings.CompanionTactics == "Defense" then
                debugPrint(brawler.displayName, "Find target (defense tactics)", brawler.uuid, bonusActionOnly)
                return findTarget(brawler, bonusActionOnly, onSubmitted, onCompleted, onFailed)
            end
            if M.Utils.isValidHostileTarget(brawler.uuid, brawler.targetUuid) and M.Osi.GetDistanceTo(brawler.uuid, brawler.targetUuid) <= M.Utils.getTrackingDistance() then
                debugPrint(brawler.displayName, "Remaining on target, attacking", M.Utils.getDisplayName(brawler.targetUuid), bonusActionOnly)
                return actOnHostileTarget(brawler, target, bonusActionOnly, onSubmitted, onCompleted, onFailed)
            end
        end
    end
    -- Has an attack target but it's already dead or unable to fight, so find a new one
    debugPrint(brawler.displayName, "Find target (current target invalid)", brawler.uuid, bonusActionOnly)
    brawler.targetUuid = nil
    return findTarget(brawler, bonusActionOnly, onSubmitted, onCompleted, onFailed)
end

return {
    actOnHostileTarget = actOnHostileTarget,
    actOnFriendlyTarget = actOnFriendlyTarget,
    findTarget = findTarget,
    act = act,
    isBeingHelped = isBeingHelped,
    isWalkingToHelp = isWalkingToHelp,
    stopHelping = stopHelping,
    playedByGameAI = playedByGameAI,
    isGameAIStatus = function (statusId)
        for _, status in ipairs(GAME_AI_STATUSES) do
            if status == statusId then
                return true
            end
        end
        return false
    end,
}
