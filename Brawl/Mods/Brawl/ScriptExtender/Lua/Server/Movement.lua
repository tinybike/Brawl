local debugPrint = Utils.debugPrint
local debugDump = Utils.debugDump
local clearOsirisQueue = Utils.clearOsirisQueue
local noop = Utils.noop

local MAX_CHASE_DISTANCE = 80
local MELEE_REACH_MAX = 3
local REACH_MARGIN = 0.5

local function playerMovementDistanceToSpeed(movementDistance)
    if movementDistance > 10 then
        return "Sprint"
    elseif movementDistance > 6 then
        return "Run"
    elseif movementDistance > 3 then
        return "Walk"
    else
        return "Stroll"
    end
end

local function enemyMovementDistanceToSpeed(movementDistance)
    if movementDistance > State.Session.MovementSpeedThresholds.Sprint then
        return "Sprint"
    elseif movementDistance > State.Session.MovementSpeedThresholds.Run then
        return "Run"
    elseif movementDistance > State.Session.MovementSpeedThresholds.Walk then
        return "Walk"
    else
        return "Stroll"
    end
end

local function getMovementDistanceAmount(entity)
    if entity and entity.ActionResources and entity.ActionResources.Resources and entity.ActionResources.Resources[Constants.ACTION_RESOURCES.Movement] and entity.ActionResources.Resources[Constants.ACTION_RESOURCES.Movement][1] then
        return entity.ActionResources.Resources[Constants.ACTION_RESOURCES.Movement][1].Amount
    end
    return 0
end

local function getMovementDistanceMaxAmount(entity)
    if entity and entity.ActionResources and entity.ActionResources.Resources and entity.ActionResources.Resources[Constants.ACTION_RESOURCES.Movement] and entity.ActionResources.Resources[Constants.ACTION_RESOURCES.Movement][1] then
        return entity.ActionResources.Resources[Constants.ACTION_RESOURCES.Movement][1].MaxAmount
    end
    return 0
end

local function getMovementSpeed(entityUuid)
    -- Players/allies out of combat should move at Run, not Sprint. Movement
    -- distance is always pinned to 1000 so the threshold check below would
    -- otherwise always return Sprint for them.
    if M.Utils.isPlayerOrAlly(entityUuid) and M.Osi.IsInCombat(entityUuid) == 0 then
        return "Run"
    end
    local entity = Ext.Entity.Get(entityUuid)
    local movementDistance = getMovementDistanceAmount(entity)
    local movementSpeed = M.Utils.isPlayerOrAlly(entityUuid) and playerMovementDistanceToSpeed(movementDistance) or enemyMovementDistanceToSpeed(movementDistance)
    return movementSpeed
end

local function setMovementToMax(entity)
    if entity and entity.Uuid and entity.Uuid.EntityUuid and entity.ActionResources and entity.ActionResources.Resources then
        local resources = entity.ActionResources.Resources
        resources[Constants.ACTION_RESOURCES.Movement][1].Amount = resources[Constants.ACTION_RESOURCES.Movement][1].MaxAmount
        resources[Constants.ACTION_RESOURCES.ActionPoint][1].Amount = 1.0
        resources[Constants.ACTION_RESOURCES.BonusActionPoint][1].Amount = 1.0
        resources[Constants.ACTION_RESOURCES.ReactionActionPoint][1].Amount = 1.0
        entity:Replicate("ActionResources")
    end
end

local function getRemainingMovement(entity)
    if entity and entity.ActionResources and entity.ActionResources.Resources then
        local resources = entity.ActionResources.Resources
        if resources[Constants.ACTION_RESOURCES.Movement] and resources[Constants.ACTION_RESOURCES.Movement][1] then
            return getMovementDistanceAmount(entity)
        end
    end
end

-- A path solve blocks the server and swarm enemies ask for one per target on every action. Right next to
-- the target there's nothing to solve, and nobody moves far in a few seconds, so answers are reused.
local PATH_CACHE_MS = 3000
local pathCache, pathCacheSize = {}, 0

local function findPathToTargetUuid(uuid, targetUuid)
    local distance = M.Osi.GetDistanceTo(uuid, targetUuid)
    if distance and distance <= 1.5 then
        return true
    end
    local key = uuid .. targetUuid
    local now = Ext.Utils.MonotonicTime()
    local cached = pathCache[key]
    if cached and now - cached.time < PATH_CACHE_MS then
        return cached.found
    end
    if pathCacheSize > 2000 then
        pathCache, pathCacheSize = {}, 0
    end
    local x, y, z = M.Osi.GetPosition(targetUuid)
    local validX, validY, validZ = M.Osi.FindValidPosition(x, y, z, 3.0, uuid, 1)
    local goalFound = false
    if validX ~= nil and validY ~= nil and validZ ~= nil then
        local path = Ext.Level.BeginPathfindingImmediate(Ext.Entity.Get(uuid), {validX, validY, validZ})
        path.CanUseLadders = true
        goalFound = Ext.Level.FindPath(path)
        Ext.Level.ReleasePath(path)
    end
    if cached == nil then
        pathCacheSize = pathCacheSize + 1
    end
    pathCache[key] = {time = now, found = goalFound}
    return goalFound
end

local function findPathToPosition(uuid, position, callback)
    local validX, validY, validZ = M.Osi.FindValidPosition(position[1], position[2], position[3], 0, uuid, 1)
    if validX == nil or validY == nil or validZ == nil then
        return callback("Can't get there", nil)
    end
    local validPosition = {validX, validY, validZ}
    debugPrint("Got valid position", uuid, validX, validY, validZ)
    local path = Ext.Level.BeginPathfindingImmediate(Ext.Entity.Get(uuid), validPosition)
    local goalFound = Ext.Level.FindPath(path)
    Ext.Level.ReleasePath(path)
    if not goalFound then
        return callback("Can't get there", nil)
    end
    callback(nil, validPosition)
end

local function finishMovement(uuid, eventUuid, activeMovement, override)
    if uuid and activeMovement and uuid == activeMovement.moverUuid then
        -- Check if the entity actually reached near the goal position
        if activeMovement.goalPosition and not override then
            local entity = Ext.Entity.Get(uuid)
            if entity and entity.Transform then
                local pos = entity.Transform.Transform.Translate
                local gp = activeMovement.goalPosition
                local dist = math.sqrt((pos[1] - gp[1])^2 + (pos[2] - gp[2])^2 + (pos[3] - gp[3])^2)
                if dist > 2.0 then
                    debugPrint(M.Utils.getDisplayName(uuid), "finishMovement SPURIOUS: still", dist, "from goal, ignoring")
                    return
                end
            end
        end
        debugPrint(M.Utils.getDisplayName(uuid), "finishMovement")
        if activeMovement.timer and activeMovement.timer.handle then
            Ext.Timer.Cancel(activeMovement.timer.handle)
            activeMovement.timer.paused = false
        end
        State.Session.ActiveMovements[eventUuid] = nil
        if not override then
            activeMovement.onCompleted()
        end
    end
end

local function getActiveMovement(moverUuid)
    if State.Session.ActiveMovements and next(State.Session.ActiveMovements) then
        for _, activeMovement in pairs(State.Session.ActiveMovements) do
            if activeMovement.moverUuid == moverUuid then
                return activeMovement
            end
        end
    end
end

local function getActiveMovements(moverUuid)
    local activeMovements = {}
    if State.Session.ActiveMovements and next(State.Session.ActiveMovements) then
        for eventUuid, activeMovement in pairs(State.Session.ActiveMovements) do
            if activeMovement.moverUuid == moverUuid then
                activeMovements[eventUuid] = activeMovement
            end
        end
    end
    return activeMovements
end

local function clearActiveMovements(moverUuid)
    if State.Session.ActiveMovements and next(State.Session.ActiveMovements) then
        for eventUuid, activeMovement in pairs(State.Session.ActiveMovements) do
            if activeMovement.moverUuid == moverUuid then
                finishMovement(moverUuid, eventUuid, activeMovement, true)
            end
        end
    end
end

local function pauseTimers()
    if State.Settings.TurnBasedSwarmMode and State.Session.ActiveMovements and next(State.Session.ActiveMovements) then
        for _, activeMovement in pairs(State.Session.ActiveMovements) do
            if activeMovement and activeMovement.timer and activeMovement.timer.handle and not activeMovement.timer.paused then
                Ext.Timer.Pause(activeMovement.timer.handle)
                activeMovement.timer.paused = true
            end
        end
    end
end

local function resumeTimers()
    if State.Settings.TurnBasedSwarmMode and State.Session.ActiveMovements and next(State.Session.ActiveMovements) then
        for _, activeMovement in pairs(State.Session.ActiveMovements) do
            if activeMovement and activeMovement.timer and activeMovement.timer.handle and activeMovement.timer.paused then
                Ext.Timer.Resume(activeMovement.timer.handle)
                activeMovement.timer.paused = false
            end
        end
    end
end

local function registerActiveMovement(moverUuid, goalPosition, goalTarget, onCompleted, onFailed)
    local eventUuid = Utils.createUuid()
    State.Session.ActiveMovements[eventUuid] = {
        moverUuid = moverUuid,
        goalPosition = goalPosition,
        goalTarget = goalTarget,
        onCompleted = onCompleted or _P,
    }
    State.Session.ActiveMovements[eventUuid].timer = {
        handle = Ext.Timer.WaitFor(Constants.MOVEMENT_MAX_TIME, function ()
            debugPrint(M.Utils.getDisplayName(moverUuid), "movement timed out")
            State.Session.ActiveMovements[eventUuid] = nil
            if onFailed then
                onFailed("movement timed out")
            end
        end),
        paused = false,
    }
    return eventUuid
end

local function moveToTargetUuid(uuid, targetUuid, override, onCompleted, onFailed)
    debugPrint(M.Utils.getDisplayName(uuid), "moveToTargetUuid", targetUuid, override)
    if override then
        clearOsirisQueue(uuid)
    end
    debugPrint("character move to", uuid, targetUuid, getMovementSpeed(uuid))
    local eventUuid = registerActiveMovement(uuid, nil, targetUuid, onCompleted, onFailed)
    Osi.CharacterMoveTo(uuid, targetUuid, getMovementSpeed(uuid), eventUuid)
    return eventUuid
end

local function moveToPosition(uuid, position, override, onCompleted, onFailed)
    debugPrint(M.Utils.getDisplayName(uuid), "moveToPosition", position[1], position[2], position[3], override)
    if override then
        clearOsirisQueue(uuid)
        local ent = Ext.Entity.Get(uuid)
        if ent and ent.ServerCharacter and ent.ServerCharacter.AiMovementMachine and ent.ServerCharacter.AiMovementMachine.CachedStates and ent.ServerCharacter.AiMovementMachine.CachedStates[4] and not ent.ServerCharacter.AiMovementMachine.CachedStates[4].Finished then
            ent.ServerCharacter.AiMovementMachine.CachedStates[4].Finished = true
        end
    end
    -- debugPrint("character move to", uuid, position[1], position[2], position[3], getMovementSpeed(uuid))
    -- Osi.RequestPing(position[1], position[2], position[3], Osi.GetHostCharacter(), "")
    local eventUuid = registerActiveMovement(uuid, position, nil, onCompleted, onFailed)
    Osi.CharacterMoveToPosition(uuid, position[1], position[2], position[3], getMovementSpeed(uuid), eventUuid)
    -- _D(Ext.Entity.Get(uuid).ServerCharacter.OsirisController.Tasks)
    return eventUuid
end

local function moveCompanionsToTargetUuid(targetUuid)
    local players = State.Session.Players
    for uuid, _ in pairs(players) do
        if not State.isPlayerControllingDirectly(uuid) or State.Settings.FullAuto then
            moveToTargetUuid(uuid, targetUuid, true)
        end
    end
end

-- Compute a forward unit vector in the xz-plane: travel direction from leaderUuid's current position to `destination`, falling back to the
-- leader's facing direction when the travel distance is too small to be meaningful.
local function computeForwardVector(leaderUuid, destination)
    local fx, fz = 0, 1  -- arbitrary default
    if not leaderUuid or not destination then return fx, fz end
    local px, _, pz = M.Osi.GetPosition(leaderUuid)
    if px and pz then
        local dx, dz = destination[1] - px, destination[3] - pz
        local distSq = dx*dx + dz*dz
        if distSq > 0.25 then  -- > 0.5m, use travel vector
            local d = math.sqrt(distSq)
            return dx / d, dz / d
        end
    end
    local lfx, _, lfz = M.Utils.getForwardVector(leaderUuid)
    if lfx and lfz then
        local mag = math.sqrt(lfx*lfx + lfz*lfz)
        if mag > 0.001 then return lfx / mag, lfz / mag end
    end
    return fx, fz
end

-- Generate the i'th of n companion offset positions, distributed in a semicircle BEHIND the leader's forward direction (so the leader appears
-- at the front of the formation).  i is 1-based.  Returns {x, y, z}.
local function getRearGuardPosition(center, fx, fz, i, n, radius)
    local angle = math.pi/2 + math.pi * i / (n + 1)
    -- Rotate (fx, fz) by `angle` around the y-axis to get the offset direction.
    local ox = fx * math.cos(angle) - fz * math.sin(angle)
    local oz = fx * math.sin(angle) + fz * math.cos(angle)
    return {center[1] + radius * ox, center[2], center[3] + radius * oz}
end

-- Spread companions behind the leader instead of all piling onto the leader's destination.  Active char goes to the exact spot; companions
-- distribute in a semicircle behind the leader's facing direction.  Engine handles unreachable offsets by moving the companion to the
-- closest reachable point, so we don't bother validating each offset.
local function moveCompanionsToPosition(position, leaderUuid)
    local companions = {}
    for uuid, _ in pairs(State.Session.Players) do
        if not State.isPlayerControllingDirectly(uuid) or State.Settings.FullAuto then
            companions[#companions + 1] = uuid
        end
    end
    local n = #companions
    if n == 0 then return end
    local fx, fz = computeForwardVector(leaderUuid, position)
    for i, uuid in ipairs(companions) do
        moveToPosition(uuid, getRearGuardPosition(position, fx, fz, i, n, Constants.COMPANION_FORMATION_RADIUS), true)
    end
end

local function calculateEnRouteCoords(moverUuid, targetUuid, goalDistance)
    local xMover, yMover, zMover = M.Osi.GetPosition(moverUuid)
    local xTarget, yTarget, zTarget = M.Osi.GetPosition(targetUuid)
    local dx = xMover - xTarget
    local dy = yMover - yTarget
    local dz = zMover - zTarget
    local fracDistance = goalDistance / math.sqrt(dx*dx + dy*dy + dz*dz)
    return M.Osi.FindValidPosition(xTarget + dx*fracDistance, yTarget + dy*fracDistance, zTarget + dz*fracDistance, 2.0, moverUuid, 1)
end

local function moveToDistanceFromTarget(moverUuid, targetUuid, goalDistance, onCompleted, onFailed)
    local x, y, z = calculateEnRouteCoords(moverUuid, targetUuid, goalDistance)
    if x ~= nil and y ~= nil and z ~= nil then
        return moveToPosition(moverUuid, {x, y, z}, not State.Settings.TurnBasedSwarmMode, onCompleted, onFailed)
    end
    debugPrint(M.Utils.getDisplayName(moverUuid), "Failed to get en route coordinates", M.Utils.getDisplayName(targetUuid), x, y, z, goalDistance)
    if onFailed then
        onFailed("Failed to get en route coordinates")
    end
end

-- Command: Approach makes the target walk up to the caster. The game's AI does that on its own
-- turn, but Brawl runs the turns, so nobody was doing it.
local function approachCommander(uuid)
    if M.Osi.HasActiveStatus(uuid, "COMMAND_APPROACH") ~= 1 then
        return false
    end
    local entity = Ext.Entity.Get(uuid)
    local statuses = entity and entity.ServerCharacter and entity.ServerCharacter.StatusManager.Statuses or {}
    for _, status in ipairs(statuses) do
        local caster = status.StatusId == "COMMAND_APPROACH" and status.CauseGUID
        if caster and caster ~= "" then
            if M.Osi.GetDistanceTo(uuid, caster) > 2 then
                moveToDistanceFromTarget(uuid, caster, 1.5)
            end
            return true
        end
    end
    return false
end

local function holdPosition(entityUuid)
    if not M.Utils.isPlayerOrAlly(entityUuid) then
        -- Example monk looping animations (can these be interruptable?)
        -- (https://bg3.norbyte.dev/search?iid=Resource.6b05dbcc-19ef-475f-62a2-d18c1e640aa7)
        -- animMK = "e85be5a8-6e48-4da4-8486-0d168159df4e"
        -- animMK = "7bb52cd4-0b1c-4926-9165-fa92b75876a3"
        Osi.PlayAnimation(entityUuid, Constants.LOOPING_COMBAT_ANIMATION_ID, "")
        -- Osi.PlayLoopingAnimation(entityUuid, Constants.LOOPING_COMBAT_ANIMATION_ID, Constants.LOOPING_COMBAT_ANIMATION_ID, Constants.LOOPING_COMBAT_ANIMATION_ID, Constants.LOOPING_COMBAT_ANIMATION_ID, Constants.LOOPING_COMBAT_ANIMATION_ID, Constants.LOOPING_COMBAT_ANIMATION_ID, Constants.LOOPING_COMBAT_ANIMATION_ID)
    end
end

-- TODO make this a little smarter...
local function repositionRelativeToTarget(brawlerUuid, targetUuid)
    -- mapped, so AI mods with their own archetype names still count as melee
    local archetype = State.getArchetype(brawlerUuid)
    local distanceToTarget = M.Osi.GetDistanceTo(brawlerUuid, targetUuid)
    if archetype == "melee" then
        if distanceToTarget > M.Utils.getMeleeWeaponRange(brawlerUuid) then
            Osi.FlushOsirisQueue(brawlerUuid)
            moveToTargetUuid(brawlerUuid, targetUuid, false)
        else
            holdPosition(brawlerUuid)
        end
    else
        debugPrint("misc bucket reposition", brawlerUuid, M.Utils.getDisplayName(brawlerUuid))
        if distanceToTarget <= M.Utils.getMeleeWeaponRange(brawlerUuid) then
            holdPosition(brawlerUuid)
        elseif distanceToTarget < Constants.RANGED_RANGE_MIN then
            moveToDistanceFromTarget(brawlerUuid, targetUuid, Constants.RANGED_RANGE_SWEETSPOT)
        elseif distanceToTarget < M.Utils.getRangedWeaponRange(brawlerUuid) then
            holdPosition(brawlerUuid)
        else
            moveToDistanceFromTarget(brawlerUuid, targetUuid, Constants.RANGED_RANGE_SWEETSPOT)
        end
    end
end

-- Jump has a base range of 4.5 m / 15 ft and is increased by 1 m / 3 ft for 2 points of Strength above 10
local function calculateJumpDistance(uuid)
    local entity = Ext.Entity.Get(uuid)
    local strength = M.Utils.getAbility(entity, "Strength") or 10
    local jumpDistance = 4.5 + math.max(0, math.floor((strength - 10)/2))
    if M.Utils.hasPassive(entity, "UnarmoredMovement_DifficultTerrain") then
        jumpDistance = jumpDistance + 6
    end
    if M.Utils.hasPassive(entity, "RemarkableAthlete_Jump") then
        jumpDistance = jumpDistance + 3
    end
    if M.Utils.hasStatus(entity, "LONG_JUMP") then
        jumpDistance = jumpDistance*3
    end
    if M.Utils.hasPassive(entity, "Athlete_StandUp") then
        jumpDistance = jumpDistance*1.5
    end
    if M.Utils.hasStatus(entity, "RAGE_TOTEM_TIGER") then
        jumpDistance = jumpDistance*1.5
    end
    if M.Utils.hasStatus(entity, "ENCUMBERED_LIGHT") then
        jumpDistance = jumpDistance*0.5
    end
    return jumpDistance
end

local function selectBonusActionDash(uuid)
    for _, bonusActionDash in ipairs(Constants.BONUS_ACTION_DASH) do
        if M.Resources.hasEnoughToCastSpell(uuid, bonusActionDash) then
            return bonusActionDash
        end
    end
end

local function selectDash(uuid, bonusActionOnly)
    local bonusActionDash = selectBonusActionDash(uuid)
    if bonusActionDash then
        return bonusActionDash
    end
    if not bonusActionOnly then
        if M.Resources.hasEnoughToCastSpell(uuid, "Shout_Dash") then
            return "Shout_Dash"
        elseif M.Resources.hasEnoughToCastSpell(uuid, "Shout_Dash_NPC") then
            return "Shout_Dash_NPC"
        end
    end
end

local function selectTeleport(uuid)
    for _, teleport in ipairs(Constants.TELEPORTS) do
        if M.Resources.hasEnoughToCastSpell(uuid, teleport) then
            return teleport
        end
    end
end

local function getRemainingMovementByUuid(uuid)
    return getRemainingMovement(Ext.Entity.Get(uuid))
end

local function getEffectiveSpellRange(uuid, spellName)
    -- if we're blinded, we need to be in melee range to do anything that isn't a shout
    if M.Utils.isBlinded(uuid) and not M.Spells.isShout(spellName) then
        local spell = M.Spells.getSpellByName(spellName)
        if spell and spell.isWeaponOrUnarmedDamage and not spell.isUnarmedDamage then
            return M.Utils.getMeleeWeaponRange(uuid)
        end
        return Constants.MELEE_RANGE
    end
    return M.Utils.convertSpellRangeToNumber(M.Utils.getSpellRange(spellName), uuid)
end

-- smallest AI bound, so a creature never counts as bigger than it is
local function getBodyRadius(uuid)
    local entity = Ext.Entity.Get(uuid)
    local radius = 0
    if entity and entity.Bound then
        for _, bound in pairs(entity.Bound.Bound.AIBounds) do
            if bound.Radius > radius then
                radius = bound.Radius
            end
        end
    end
    return radius
end

-- melee reach goes from body edge to body edge, an ogre can hit you from well past 1.5 m centre to centre.
-- ranged stays as it was, padding the far end of a bow shot would only add misses
local function getSpellReach(uuid, targetUuid, spellName)
    local range = getEffectiveSpellRange(uuid, spellName)
    if uuid == targetUuid or range > MELEE_REACH_MAX then
        return range
    end
    return range + math.max(0, getBodyRadius(uuid) + getBodyRadius(targetUuid) - REACH_MARGIN)
end

-- NB: why does this sometimes enqueue multiple movements? trigger onFailed before that happens / clear out ActiveMovements between attempts
local function moveIntoPositionForSpell(uuid, targetUuid, spellName, bonusActionOnly, onSuccess, onFailed)
    onSuccess = onSuccess or noop
    onFailed = onFailed or noop
    debugPrint(M.Utils.getDisplayName(uuid), "moveIntoPositionForSpell", M.Utils.getDisplayName(targetUuid), spellName, bonusActionOnly)
    -- the swarm run this move belongs to, so callbacks can tell if it ended (or a new one started) meanwhile
    local swarmRun = State.Session.SwarmRun
    local function swarmRunOver()
        return State.Settings.TurnBasedSwarmMode and swarmRun ~= nil and State.Session.SwarmRun ~= swarmRun
    end
    local spellRange = getSpellReach(uuid, targetUuid, spellName)
    local startDistance = M.Osi.GetDistanceTo(uuid, targetUuid)
    debugPrint(M.Utils.getDisplayName(uuid), "got effective spell range", spellName, spellRange, startDistance)
    -- a party member in camp can still be in the city fight, don't path or jump across the map
    if not startDistance or startDistance > MAX_CHASE_DISTANCE then
        return onFailed("target too far")
    end
    -- can't move at all (sentinel etc)
    if not M.Utils.canMove(uuid) then
        if startDistance - spellRange > 0 then
            return onFailed("can't move")
        end
    end
    local baseMove = getRemainingMovementByUuid(uuid)
    local numActions = Resources.getActionPointsRemaining(uuid)
    local numBonusActions = Resources.getBonusActionPointsRemaining(uuid)
    local override = not State.Settings.TurnBasedSwarmMode
    local movementRetries = 0
    debugPrint(M.Utils.getDisplayName(uuid), "starting movement and points", baseMove, numActions, numBonusActions)
    local function tryMove(allowedDistance, isDashAvailable, isBonusDashOnly)
        debugPrint(M.Utils.getDisplayName(uuid), "tryMove", allowedDistance)
        local tx, ty, tz = M.Osi.GetPosition(targetUuid)
        local distToTarget = M.Osi.GetDistanceTo(uuid, targetUuid)
        local need = distToTarget - spellRange
        -- already in range?
        if need <= 0 then
            return onSuccess()
        end
        -- wrap onSuccess to re-check distance after movement completes (target may have moved)
        local function onSuccessWithCorrection()
            local postMoveDist = M.Osi.GetDistanceTo(uuid, targetUuid)
            local remaining = getRemainingMovementByUuid(uuid)
            if postMoveDist and postMoveDist - spellRange > 0 and remaining > 0 and movementRetries < Constants.MAX_MOVEMENT_RETRIES then
                movementRetries = movementRetries + 1
                debugPrint(M.Utils.getDisplayName(uuid), "movement correction retry", movementRetries, postMoveDist, spellRange, remaining)
                return tryMove(remaining, false, false)
            end
            -- casting from here goes in with NoMovement and the game just says InvalidTarget. swarm checks range in useSpell
            if not State.Settings.TurnBasedSwarmMode and postMoveDist - spellRange > 0 then
                debugPrint(M.Utils.getDisplayName(uuid), "still out of range after moving", postMoveDist, spellRange)
                return onFailed("still out of range")
            end
            return onSuccess()
        end
        -- dash if we need more than base move
        if isDashAvailable and need > allowedDistance then
            debugPrint(M.Utils.getDisplayName(uuid), "need to dash")
            local dashSpellName
            if isBonusDashOnly then
                dashSpellName = selectBonusActionDash(uuid)
            else
                dashSpellName = selectDash(uuid, bonusActionOnly)
            end
            if not dashSpellName then
                debugPrint(M.Utils.getDisplayName(uuid), "no dash...")
                return tryMove(getRemainingMovementByUuid(uuid), false, false)
            end
            debugPrint(M.Utils.getDisplayName(uuid), "dashing")
            return Actions.useSpellOnTarget(uuid, uuid, dashSpellName, true, function (request)
                debugPrint(M.Utils.getDisplayName(uuid), "dash request submitted", dashSpellName)
                Swarm.startActionSequenceFailsafeTimer(M.Roster.getBrawlerByUuid(uuid), request, swarmRun, swarmRun and swarmRun.actors, onFailed)
            end, function (spellName)
                debugPrint(M.Utils.getDisplayName(uuid), "dash ok", spellName)
                Ext.Timer.WaitFor(Constants.TIME_BETWEEN_ACTIONS, function ()
                    -- if this is an NPC acting during Swarm Turn, make sure the swarm turn is still active now
                    if swarmRunOver() then
                        return onFailed("swarm turn expired (dash)")
                    end
                    tryMove(getRemainingMovementByUuid(uuid), Resources.getBonusActionPointsRemaining(uuid) > 0, true)
                end)
            end, onFailed)
        end
        -- find a valid point just outside the target (tighter radius for melee, fallback to 3.0 for large units)
        local findRadius = math.min(spellRange, 3.0)
        local gx, gy, gz = M.Osi.FindValidPosition(tx, ty, tz, findRadius, uuid, 1)
        if not gx and findRadius < 3.0 then
            gx, gy, gz = M.Osi.FindValidPosition(tx, ty, tz, 3.0, uuid, 1)
        end
        if not gx then
            return onFailed("no valid points")
        end
        if need > 0 and allowedDistance == 0 then
            -- TODO maybe teleport?
            return onFailed("out of movement")
        end
        -- queue pathfinding
        local goalPos = {gx, gy, gz}
        local path = Ext.Level.BeginPathfinding(Ext.Entity.Get(uuid), goalPos, function (path)
            -- pathfinding is async, the swarm turn can be over by the time this comes back
            if swarmRunOver() then
                return onFailed("swarm turn expired (path)")
            end
            if not path or not path.GoalFound or #path.Nodes == 0 then
                -- if no path, try teleporting if we have one available
                local teleportSpellName = selectTeleport(uuid)
                if not teleportSpellName then
                    return onFailed("path not found")
                end
                return Actions.useSpellOnTarget(uuid, targetUuid, teleportSpellName, false, function (request)
                    debugPrint(M.Utils.getDisplayName(uuid), "teleport request submitted", teleportSpellName)
                    -- NB: need to do this for RT also for RIC?
                    if State.Settings.TurnBasedSwarmMode then
                        Swarm.startActionSequenceFailsafeTimer(M.Roster.getBrawlerByUuid(uuid), request, swarmRun, swarmRun and swarmRun.actors, onFailed)
                    end
                end, function (spellName)
                    debugPrint(M.Utils.getDisplayName(uuid), "teleport ok", spellName)
                    Ext.Timer.WaitFor(Constants.TIME_BETWEEN_ACTIONS, function ()
                        if swarmRunOver() then
                            return onFailed("swarm turn expired (teleport)")
                        end
                        tryMove(getRemainingMovementByUuid(uuid), isDashAvailable, isBonusDashOnly)
                    end)
                end, onFailed)
            end
            if path.Nodes[#path.Nodes].Distance <= allowedDistance then
                debugPrint(M.Utils.getDisplayName(uuid), "goal within range, moving to")
                return moveToPosition(uuid, path.Nodes[#path.Nodes].Position, override, onSuccessWithCorrection, onFailed)
            end
            -- best in-range node, plus a fallback
            local bestPos, bestDist = nil, -1
            local farPos, farDist = nil, -1
            local nextPos, nextDist = nil, nil
            for _, n in ipairs(path.Nodes) do
                local d = n.Distance
                -- furthest reachable
                if d <= allowedDistance and d > farDist then
                    farPos, farDist = {n.Position[1], n.Position[2], n.Position[3]}, d
                    debugPrint(M.Utils.getDisplayName(uuid), "furthest reachable", n.Position[1], n.Position[2], n.Position[3], d)
                end
                -- first node beyond base move (for interpolation)
                if not nextPos and d > allowedDistance then
                    nextPos, nextDist = {n.Position[1], n.Position[2], n.Position[3]}, d
                    debugPrint(M.Utils.getDisplayName(uuid), "next reachable node", n.Position[1], n.Position[2], n.Position[3], d)
                end
                -- in spell range?
                local px, py, pz = n.Position[1], n.Position[2], n.Position[3]
                local eu = math.sqrt((px - tx)^2 + (py - ty)^2 + (pz - tz)^2)
                if eu <= spellRange and d > bestDist then
                    bestPos, bestDist = {px, py, pz}, d
                    debugPrint(M.Utils.getDisplayName(uuid), "in spell range", px, py, pz, d)
                end
            end
            -- 1) if bestPos is within baseMove, move there
            if bestPos and bestDist <= allowedDistance then
                debugPrint(M.Utils.getDisplayName(uuid), "best within range, moving to")
                return moveToPosition(uuid, bestPos, override, onSuccessWithCorrection, onFailed)
            end
            -- 2) interpolation fallback if farDist < baseMove
            if farPos and nextPos and farDist < allowedDistance then
                local origFrac = (allowedDistance - farDist)/(nextDist - farDist)
                local frac = origFrac
                local valid = false
                for attempt = 1, Constants.MOVEMENT_INTERPOLATION_LIMIT do
                    local ix = farPos[1] + (nextPos[1] - farPos[1])*frac
                    local iy = farPos[2] + (nextPos[2] - farPos[2])*frac
                    local iz = farPos[3] + (nextPos[3] - farPos[3])*frac
                    local vx, vy, vz = M.Osi.FindValidPosition(ix, iy, iz, 0.5, uuid, 1)
                    if vx then
                        farPos = {vx, vy, vz}
                        valid = true
                        break
                    end
                    frac = origFrac*((Constants.MOVEMENT_INTERPOLATION_LIMIT - attempt)/Constants.MOVEMENT_INTERPOLATION_LIMIT)
                end
                debugPrint(M.Utils.getDisplayName(uuid), "interpolation result")
                debugDump(farPos)
                if not valid then
                    return onFailed("interpolation")
                end
            end
            if not farPos then
                return onFailed("nodes")
            end
            -- 3) final fallback move
            debugPrint("final fallback move")
            moveToPosition(uuid, farPos, override, onSuccessWithCorrection, onFailed)
        end)
        if path then
            path.CanUseLadders = true
        end
    end
    tryMove(baseMove, State.Settings.TurnBasedSwarmMode, bonusActionOnly)
end

-- Additive speed boost multipliers per status. Base is 1.0x (no boost).
local SPEED_BOOST_VALUES = {
    DASH = 1.0,
    DASH_STACKED = 1.0,
    DASH_STACKED_2 = 1.0,
    -- Smarter AI's free dash
    DASH_FREE = 1.0,
    HASTE = 0.5,
    LONGSTRIDER = 0.1,
}

local function isSpeedBoostStatus(statusId)
    return SPEED_BOOST_VALUES[statusId] ~= nil
end

local function computeSpeedMultiplier(uuid)
    local multiplier = 1.0
    for status, bonus in pairs(SPEED_BOOST_VALUES) do
        if M.Osi.HasActiveStatus(uuid, status) == 1 then
            multiplier = multiplier + bonus
        end
    end
    return multiplier
end

local function hasActiveSpeedBoostStatus(uuid)
    for status, _ in pairs(SPEED_BOOST_VALUES) do
        if M.Osi.HasActiveStatus(uuid, status) == 1 then
            return true
        end
    end
    return false
end

-- The character template gets saved, so a reload in the middle of a boost would bake it in. The speeds from
-- before the boost go in a mod var that's saved along with it, so they come back after a reload too.
local function savedBaseSpeeds()
    return Ext.Vars.GetModVariables(ModuleUUID).BaseSpeeds or {}
end

local function saveBaseSpeed(uuid, speeds)
    local modVars = Ext.Vars.GetModVariables(ModuleUUID)
    local saved = modVars.BaseSpeeds or {}
    if saved[uuid] == nil and speeds == nil then
        return
    end
    saved[uuid] = speeds
    modVars.BaseSpeeds = saved
end

-- Versions before 2.2.3 had no saved base, so a leftover boost could only be spotted against the root template.
-- That also undid speed mods that raise the character's own template, so it only runs once per save now.
local function getBaseSpeeds(uuid, template, migrate)
    local sprint, run = template.MovementSpeedSprint, template.MovementSpeedRun
    local cached = State.Session.DashSpeedBoosts[uuid] or savedBaseSpeeds()[uuid]
    if cached then
        return cached.Sprint, cached.Run
    end
    local rootId = template.TemplateName
    if migrate and rootId and rootId ~= "" and rootId ~= template.Id then
        local root = Ext.Template.GetRootTemplate(rootId)
        if root and root.MovementSpeedRun and root.MovementSpeedRun > 0 and run > root.MovementSpeedRun*1.45 then
            sprint = math.min(sprint, root.MovementSpeedSprint)
            run = root.MovementSpeedRun
        end
    end
    return sprint, run
end

local function updateSpeedBoost(uuid, migrate)
    local entity = Ext.Entity.Get(uuid)
    if not entity or not entity.ServerCharacter or not entity.ServerCharacter.Template then return end
    local template = entity.ServerCharacter.Template
    local sprint, run = getBaseSpeeds(uuid, template, migrate)
    local multiplier = computeSpeedMultiplier(uuid)
    if multiplier <= 1.0 then
        template.MovementSpeedSprint = sprint
        template.MovementSpeedRun = run
        State.Session.DashSpeedBoosts[uuid] = nil
        saveBaseSpeed(uuid, nil)
        debugPrint("Speed boost removed from", uuid)
    else
        State.Session.DashSpeedBoosts[uuid] = {Sprint = sprint, Run = run}
        saveBaseSpeed(uuid, {Sprint = sprint, Run = run})
        template.MovementSpeedSprint = sprint * multiplier
        template.MovementSpeedRun = run * multiplier
        debugPrint("Speed boost updated for", uuid, multiplier)
    end
end

local function removeAllDashSpeedBoosts()
    local uuids = {}
    for uuid, _ in pairs(State.Session.DashSpeedBoosts) do
        table.insert(uuids, uuid)
    end
    for uuid, _ in pairs(savedBaseSpeeds()) do
        if not State.Session.DashSpeedBoosts[uuid] then
            table.insert(uuids, uuid)
        end
    end
    for _, uuid in ipairs(uuids) do
        local entity = Ext.Entity.Get(uuid)
        if entity and entity.ServerCharacter and entity.ServerCharacter.Template then
            local template = entity.ServerCharacter.Template
            template.MovementSpeedSprint, template.MovementSpeedRun = getBaseSpeeds(uuid, template)
        end
        State.Session.DashSpeedBoosts[uuid] = nil
    end
    if next(savedBaseSpeeds()) then
        Ext.Vars.GetModVariables(ModuleUUID).BaseSpeeds = {}
    end
end

local function setMovementSpeedThresholds()
    State.Session.MovementSpeedThresholds = Constants.MOVEMENT_SPEED_THRESHOLDS[M.Utils.getDifficulty()]
end

return {
    playerMovementDistanceToSpeed = playerMovementDistanceToSpeed,
    enemyMovementDistanceToSpeed = enemyMovementDistanceToSpeed,
    getActiveMovement = getActiveMovement,
    getActiveMovements = getActiveMovements,
    clearActiveMovements = clearActiveMovements,
    getMovementSpeed = getMovementSpeed,
    getMovementDistanceAmount = getMovementDistanceAmount,
    getMovementDistanceMaxAmount = getMovementDistanceMaxAmount,
    getRemainingMovement = getRemainingMovement,
    finishMovement = finishMovement,
    pauseTimers = pauseTimers,
    resumeTimers = resumeTimers,
    setMovementToMax = setMovementToMax,
    moveToTargetUuid = moveToTargetUuid,
    moveToPosition = moveToPosition,
    findPathToTargetUuid = findPathToTargetUuid,
    findPathToPosition = findPathToPosition,
    moveCompanionsToPosition = moveCompanionsToPosition,
    computeForwardVector = computeForwardVector,
    getRearGuardPosition = getRearGuardPosition,
    moveCompanionsToTargetUuid = moveCompanionsToTargetUuid,
    calculateEnRouteCoords = calculateEnRouteCoords,
    moveToDistanceFromTarget = moveToDistanceFromTarget,
    approachCommander = approachCommander,
    calculateJumpDistance = calculateJumpDistance,
    moveIntoPositionForSpell = moveIntoPositionForSpell,
    getSpellReach = getSpellReach,
    selectTeleport = selectTeleport,
    MAX_CHASE_DISTANCE = MAX_CHASE_DISTANCE,
    holdPosition = holdPosition,
    repositionRelativeToTarget = repositionRelativeToTarget,
    setMovementSpeedThresholds = setMovementSpeedThresholds,
    selectDash = selectDash,
    selectBonusActionDash = selectBonusActionDash,
    selectTeleport = selectTeleport,
    isSpeedBoostStatus = isSpeedBoostStatus,
    hasActiveSpeedBoostStatus = hasActiveSpeedBoostStatus,
    updateSpeedBoost = updateSpeedBoost,
    removeAllDashSpeedBoosts = removeAllDashSpeedBoosts,
}
