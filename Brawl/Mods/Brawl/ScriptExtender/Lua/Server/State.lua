local debugPrint = Utils.debugPrint
local debugDump = Utils.debugDump

-- Settings
local Settings = {
    ModEnabled = true,
    CompanionAIEnabled = true,
    TruePause = true,
    AutoPauseOnDowned = true,
    AutoPauseOnCombatStart = false,
    ActionInterval = 6.0,
    CombatRoundDuration = 6.0,
    FullAuto = false,
    HitpointsMultiplier = 1.0,
    CompanionTactics = "Balanced",
    DefensiveTacticsMaxDistance = 15,
    HelpDowned = "Always",
    CompanionAIMaxSpellLevel = 0,
    HogwildMode = false,
    MaxPartySize = 4,
    TurnBasedSwarmMode = false,
    LeaderboardEnabled = true,
    NoFreezeOnBonusActionsDuringPause = false,
    PlayersGoTogether = true,
    SwarmTurnTimeout = 30.0,
    SwarmChunkSize = 20,
    AutotriggerSwarmModeCompanionAI = false,
    ExcludeEnemyTiers = nil,
    DisableEnemyAI = false,
}
if MCM then
    Settings.ModEnabled = MCM.Get("mod_enabled")
    Settings.CompanionAIEnabled = MCM.Get("companion_ai_enabled")
    Settings.TruePause = MCM.Get("true_pause")
    Settings.AutoPauseOnDowned = MCM.Get("auto_pause_on_downed")
    Settings.AutoPauseOnCombatStart = MCM.Get("auto_pause_on_combat_start")
    Settings.ActionInterval = MCM.Get("action_interval")
    Settings.CombatRoundDuration = MCM.Get("combat_round_duration")
    Settings.FullAuto = MCM.Get("full_auto")
    Settings.HitpointsMultiplier = MCM.Get("hitpoints_multiplier")
    Settings.CompanionTactics = MCM.Get("companion_tactics")
    Settings.DefensiveTacticsMaxDistance = MCM.Get("defensive_tactics_max_distance")
    Settings.HelpDowned = MCM.Get("help_downed") or "Always"
    Settings.CompanionAIMaxSpellLevel = MCM.Get("companion_ai_max_spell_level")
    Settings.HogwildMode = MCM.Get("hogwild_mode")
    Settings.MaxPartySize = MCM.Get("max_party_size")
    Settings.TurnBasedSwarmMode = MCM.Get("turn_based_swarm_mode")
    Settings.LeaderboardEnabled = MCM.Get("leaderboard_enabled")
    Settings.NoFreezeOnBonusActionsDuringPause = MCM.Get("no_freeze_on_bonus_actions_during_pause")
    Settings.PlayersGoTogether = MCM.Get("players_go_together")
    Settings.SwarmTurnTimeout = MCM.Get("swarm_turn_timeout")
    Settings.SwarmChunkSize = MCM.Get("swarm_chunk_size")
    Settings.AutotriggerSwarmModeCompanionAI = MCM.Get("autotrigger_swarm_mode_companion_ai")
    Settings.ExcludeEnemyTiers = MCM.Get("exclude_enemy_tiers")
    if MCM.Get("debug_logging") then
        Constants.DEBUG_LOGGING = true
    end
end

-- Session state
local Session = {
    SpellTable = {},
    SpellTableByName = {},
    Listeners = {},
    Brawlers = {},
    Players = {},
    PulseActionTimers = {},
    DashSpeedBoosts = {},
    IsAttackingOrBeingAttackedByPlayer = {},
    ClosestEnemyBrawlers = {},
    PlayerMarkedTarget = {},
    PlayerCurrentTarget = {},
    ActionsInProgress = {},
    PlayerTargetingSpellCast = {},
    PlayerCommittedCast = {},
    IsNextCombatRoundQueued = false,
    MovementQueue = {},
    MovementResourceListeners = {},
    PartyMembersHitpointsListeners = {},
    TurnBasedListeners = {},
    TranslateChangedEventListeners = {},
    FTBLockedIn = {},
    PreExistingCastAtPause = {},
    TurnOrderListener = {},
    BoostChangedEventListener = {},
    RefresherCombatHelper = {},
    LastClickPosition = {},
    ActiveCombatGroups = {},
    AwaitingTarget = {},
    RemainingMovement = {},
    HealRequested = {},
    HealRequestedTimer = {},
    CountdownTimer = {},
    ExtraAttacksRemaining = {},
    ExtraAttackInProgress = {},
    StoryActionIDs = {},
    TagNameToUuid = {},
    ExcludedFromAI = {},
    ToTTimer = nil,
    ModStatusMessageTimer = nil,
    ActiveMovements = {},
    TurnBasedSwarmModePlayerTurnEnded = {},
    ReactionInterruptCount = {},
    ReactionInterruptLoopDetected = {},
    TBSMToTSkippedPrepRound = false,
    SwarmTurnComplete = {},
    SwarmTurnOrderPlayers = {},
    ResurrectedPlayer = {},
    SwarmActors = nil,
    ActionSequenceFailsafeTimer = {},
    SwarmTurnActive = nil,
    Leaderboard = {},
    LeaderboardUpdateTimer = nil,
    LeaderboardPendingUpdateOnly = nil,
    QueuedCompanionAIAction = {},
    CombatRoundTimer = {},
    MovementSpeedThresholds = Constants.MOVEMENT_SPEED_THRESHOLDS.EASY,
    MeanInitiativeRoll = nil,
    ExcludeEnemyTierIndex = Utils.getTierIndex(Settings.ExcludeEnemyTiers),
    CombatHelper = nil,
    IsInDialog = false,
    -- in-memory copies of the ModifiedHitpoints/MovementDistances mod vars, loaded lazily
    ModifiedHitpoints = nil,
    MovementDistances = nil,
    HitpointsUpdating = {},
    MovementUpdating = {},
}

-- Persistent state
Ext.Vars.RegisterModVariable(ModuleUUID, "SpellRequirements", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "ModifiedHitpoints", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "MovementDistances", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "BaseSpeeds", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "SpeedsMigrated", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "PartyArchetypes", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "CharacterLoadouts", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "SummonReactionMode", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "SharedCampChestAccess", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "NaturalInitiative", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "AutoSpawnEncounterOnCombatStart", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "HostileToAllEncounter", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "AutoSpawnEncounterPerRoundEnabled", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "AutoSpawnEncounterPerRoundChance", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "RandomEncountersInWildEnabled", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "RandomEncountersInWildChance", {Server = true, Client = false, SyncToClient = false})
Ext.Vars.RegisterModVariable(ModuleUUID, "EncounterSpawns", {Server = true, Client = false, SyncToClient = false})

local function getArchetype(uuid)
    local archetype
    if Session.Players and Session.Players[uuid] then
        local modVars = Ext.Vars.GetModVariables(ModuleUUID)
        local partyArchetypes = modVars.PartyArchetypes
        if partyArchetypes == nil then
            partyArchetypes = {}
            modVars.PartyArchetypes = partyArchetypes
        else
            archetype = partyArchetypes[uuid]
        end
    end
    if archetype == nil or archetype == "" then
        archetype = M.Osi.GetActiveArchetype(uuid)
    end
    if not Constants.ARCHETYPE_WEIGHTS[archetype] then
        if archetype == nil or archetype == "base" then
            archetype = "melee"
        -- the combined ones first, "healer_melee" would match "healer" too
        elseif archetype:find("healer_melee") ~= nil then
            archetype = "healer_melee"
        elseif archetype:find("melee_magic") ~= nil then
            archetype = "melee_magic"
        elseif archetype:find("monk") ~= nil then
            archetype = "monk"
        elseif archetype:find("healer") ~= nil then
            archetype = "healer"
        elseif archetype:find("ranged") ~= nil then
            archetype = "ranged"
        elseif archetype:find("mage") ~= nil then
            archetype = "mage"
        else
            archetype = "melee"
        end
    end
    return archetype
end

local function areAnyPlayersTargeting()
    for uuid, _ in pairs(Session.Players) do
        if Session.PlayerTargetingSpellCast[uuid] then
            return true
        end
    end
end

-- True iff any directly-controlled player char has a spell cast committed and in flight (move-into-range or
-- cast-in-progress phase).  Used to defer round turnover so the engine doesn't flush their queued action.
local function isAnyDirectlyControlledCasting()
    for uuid, _ in pairs(Session.PlayerCommittedCast or {}) do
        return true
    end
    return false
end

local function checkForDownedOrDeadPlayers()
    local players = Session.Players
    if players then
        for uuid, player in pairs(players) do
            if M.Osi.IsDead(uuid) == 1 or M.Utils.isDowned(uuid) then
                Utils.clearOsirisQueue(uuid)
                Osi.LieOnGround(uuid)
            end
        end
    end
end

local function isInCombat(uuid)
    return M.Osi.IsInCombat(uuid or M.Osi.GetHostCharacter()) == 1
end

local function areAnyPlayersBrawling()
    if Session.Players then
        for playerUuid, player in pairs(Session.Players) do
            local level = M.Osi.GetRegion(playerUuid)
            if level and Session.Brawlers[level] and Session.Brawlers[level][playerUuid] then
                return true
            end
        end
    end
    return false
end

-- a dialog whose end we never hear about mustn't freeze the fight for good
local function isDialogHolding()
    if Session.IsInDialog and Session.DialogSince and Ext.Utils.MonotonicTime() - Session.DialogSince > 60000 then
        Session.IsInDialog = false
    end
    return Session.IsInDialog
end

local function getNumEnemiesRemaining(level)
    local numEnemiesRemaining = 0
    local hostUuid = M.Osi.GetHostCharacter()
    for brawlerUuid, _ in pairs(Session.Brawlers[level]) do
        if not Session.Players[brawlerUuid]
                and not M.Utils.isCombatHelper(brawlerUuid)
                and M.Osi.IsInCombat(brawlerUuid) == 1
                and M.Utils.isAliveAndCanFight(brawlerUuid)
                and Osi.IsOnStage(brawlerUuid) == 1
                and M.Osi.IsAlly(hostUuid, brawlerUuid) == 0
                and M.Osi.IsEnemy(hostUuid, brawlerUuid) == 1 then
            numEnemiesRemaining = numEnemiesRemaining + 1
        end
    end
    return numEnemiesRemaining
end

local function isPlayerControllingDirectly(entityUuid)
    return Session.Players[entityUuid] ~= nil and Session.Players[entityUuid].isControllingDirectly == true
end

local function getPlayerByUserId(userId)
    if Session.Players then
        for uuid, player in pairs(Session.Players) do
            if player.userId == userId and player.isControllingDirectly then
                return player
            end
        end
    end
    return nil
end

local function isPartyInRealTime()
    if Session.Players then
        for uuid, _ in pairs(Session.Players) do
            if M.Osi.IsInForceTurnBasedMode(uuid) == 1 then
                return false
            end
        end
    end
    return true
end

local function getToTCombatHelper()
    if Utils.isToT() and Mods.ToT.PersistentVars.Scenario then
        return Mods.ToT.PersistentVars.Scenario.CombatHelper
    end
end

local function isToTCombatHelper(uuid)
    return Utils.isToT() and Mods.ToT.PersistentVars.Scenario and uuid == Mods.ToT.PersistentVars.Scenario.CombatHelper
end

local function disableDynamicCombatCamera()
    Ext.ServerNet.BroadcastMessage("DisableDynamicCombatCamera", "")
end

local function hasDirectHeal(uuid, preparedSpells, excludeSelfOnly, bonusActionOnly)
    if M.Utils.isSilenced(uuid) then
        return false
    end
    for _, preparedSpell in ipairs(preparedSpells) do
        local spellName = preparedSpell.OriginatorPrototype
        local spell = Session.SpellTable.Healing[spellName]
        local isUsableHeal = (spell ~= nil) and spell.isDirectHeal
        if isUsableHeal and excludeSelfOnly then
            isUsableHeal = isUsableHeal and not spell.isSelfOnly
        end
        if bonusActionOnly then
            isUsableHeal = isUsableHeal and spell.isBonusAction
        end
        if isUsableHeal then
            if Settings.HogwildMode then
                return true
            elseif M.Resources.hasEnoughToCastSpell(uuid, spellName) then
                return true
            end
        end
    end
    return false
end

-- Records live in Session and only get written back to the mod var when one is added or removed.
-- Old saves can have {updating = false} stubs with nothing to restore, those get dropped here.
local function loadRecords(name, requiredField)
    local modVars = Ext.Vars.GetModVariables(ModuleUUID)
    local records = {}
    local dropped = false
    for uuid, rec in pairs(modVars[name] or {}) do
        if type(rec) == "table" and rec[requiredField] ~= nil then
            local copy = {}
            for k, v in pairs(rec) do
                if k ~= "updating" then
                    copy[k] = v
                end
            end
            records[uuid] = copy
        else
            dropped = true
        end
    end
    if dropped then
        modVars[name] = records
    end
    Session[name] = records
    return records
end

local function saveRecords(name)
    Ext.Vars.GetModVariables(ModuleUUID)[name] = Session[name]
end

local function hitpointsRecords()
    return Session.ModifiedHitpoints or loadRecords("ModifiedHitpoints", "maxHp")
end

local function movementRecords()
    return Session.MovementDistances or loadRecords("MovementDistances", "originalMaxAmount")
end

-- mod vars only come in with the save, so re-read them at level start
local function reloadRecords()
    Session.ModifiedHitpoints = nil
    Session.MovementDistances = nil
end

local function getMovementResource(entity)
    local resources = entity and entity.ActionResources and entity.ActionResources.Resources
    local movement = resources and resources[Constants.ACTION_RESOURCES.Movement]
    return movement and movement[1]
end

local function uncapMovementDistance(entityUuid)
    local records = movementRecords()
    if records[entityUuid] == nil and M.Osi.IsCharacter(entityUuid) == 1 and M.Osi.IsDead(entityUuid) == 0 then
        debugPrint("Uncap movement distance", entityUuid, Constants.UNCAPPED_MOVEMENT_DISTANCE)
        local entity = Ext.Entity.Get(entityUuid)
        local movement = getMovementResource(entity)
        if movement then
            records[entityUuid] = {originalMaxAmount = Movement.getMovementDistanceMaxAmount(entity)}
            saveRecords("MovementDistances")
            Session.MovementUpdating[entityUuid] = true
            movement.MaxAmount = Constants.UNCAPPED_MOVEMENT_DISTANCE
            movement.Amount = Constants.UNCAPPED_MOVEMENT_DISTANCE
            entity:Replicate("ActionResources")
            Session.MovementUpdating[entityUuid] = nil
        end
    end
end

local function capMovementDistance(entityUuid)
    local records = movementRecords()
    local record = records[entityUuid]
    if record and M.Osi.IsCharacter(entityUuid) == 1 then
        local entity = Ext.Entity.Get(entityUuid)
        local movement = getMovementResource(entity)
        if movement then
            Session.MovementUpdating[entityUuid] = true
            movement.MaxAmount = record.originalMaxAmount
            movement.Amount = record.originalMaxAmount
            entity:Replicate("ActionResources")
            Session.MovementUpdating[entityUuid] = nil
        end
        records[entityUuid] = nil
        saveRecords("MovementDistances")
    end
end

local function revertHitpoints(entityUuid)
    local records = hitpointsRecords()
    local record = records[entityUuid]
    if record and M.Osi.IsCharacter(entityUuid) == 1 then
        local entity = Ext.Entity.Get(entityUuid)
        if entity and entity.Health then
            local multiplier = record.multiplier or Settings.HitpointsMultiplier
            local maxHp = entity.Health.MaxHp
            -- small changes (Aid etc) still carry our multiplier, but if it's back near the unmodified value the game
            -- recalculated it (level up, gear...) and there's nothing of ours left to undo
            if math.abs(maxHp - record.maxHp) < math.abs(maxHp - record.maxHp/multiplier) then
                Session.HitpointsUpdating[entityUuid] = true
                entity.Health.MaxHp = math.floor(entity.Health.MaxHp/multiplier + 0.5)
                entity.Health.Hp = math.floor(entity.Health.Hp/multiplier + 0.5)
                entity:Replicate("Health")
                Session.HitpointsUpdating[entityUuid] = nil
            else
                debugPrint("MaxHp changed since it was modified, dropping record", entityUuid, record.maxHp, entity.Health.MaxHp)
            end
            records[entityUuid] = nil
            saveRecords("ModifiedHitpoints")
        end
    end
end

local function modifyHitpoints(entityUuid)
    local records = hitpointsRecords()
    if records[entityUuid] == nil and M.Osi.IsCharacter(entityUuid) == 1 and M.Osi.IsDead(entityUuid) == 0 then
        local entity = Ext.Entity.Get(entityUuid)
        if entity and entity.Health then
            Session.HitpointsUpdating[entityUuid] = true
            entity.Health.MaxHp = math.floor(entity.Health.MaxHp*Settings.HitpointsMultiplier + 0.5)
            entity.Health.Hp = math.floor(entity.Health.Hp*Settings.HitpointsMultiplier + 0.5)
            entity:Replicate("Health")
            Session.HitpointsUpdating[entityUuid] = nil
            records[entityUuid] = {maxHp = entity.Health.MaxHp, multiplier = Settings.HitpointsMultiplier}
            saveRecords("ModifiedHitpoints")
        end
    end
end

-- revert + modify, unless the record already matches the current multiplier. Saves the mod var writes and
-- the +1 hp rounding drift from dividing and multiplying again.
local function refreshHitpoints(entityUuid)
    local record = hitpointsRecords()[entityUuid]
    if record and record.multiplier == Settings.HitpointsMultiplier then
        local entity = Ext.Entity.Get(entityUuid)
        if entity and entity.Health and entity.Health.MaxHp == record.maxHp then
            return
        end
    end
    revertHitpoints(entityUuid)
    modifyHitpoints(entityUuid)
end

local function onMovementResourceChanged(entity, _, _)
    local uuid = entity.Uuid.EntityUuid
    if Session.MovementUpdating[uuid] then
        return
    end
    if Movement.getMovementDistanceMaxAmount(entity) ~= Constants.UNCAPPED_MOVEMENT_DISTANCE then
        -- something else reset max movement, uncap again from the new value
        local records = movementRecords()
        if records[uuid] then
            debugDump(records[uuid])
            records[uuid] = nil
            saveRecords("MovementDistances")
        end
        uncapMovementDistance(uuid)
    end
end

local function onPartyMemberHealthChanged(entity, _, _)
    local uuid = entity.Uuid.EntityUuid
    if Session.HitpointsUpdating[uuid] then
        return
    end
    local records = hitpointsRecords()
    local record = records[uuid]
    if record == nil or record.maxHp ~= entity.Health.MaxHp then
        -- MaxHp got recalculated without our multiplier (or never had it), apply it again
        if record then
            debugDump(record)
            records[uuid] = nil
            saveRecords("ModifiedHitpoints")
        end
        modifyHitpoints(uuid)
    end
end

-- older versions left NPCs uncapped after their fight, put back the ones that are around and not fighting
local function capIdleNpcs()
    local uuids = {}
    for uuid, _ in pairs(movementRecords()) do
        if Ext.Entity.Get(uuid) and M.Osi.IsPartyMember(uuid, 1) == 0 and M.Osi.IsInCombat(uuid) == 0 then
            table.insert(uuids, uuid)
        end
    end
    for _, uuid in ipairs(uuids) do
        capMovementDistance(uuid)
    end
end

local function stopMovementListener(uuid)
    if Session.MovementResourceListeners[uuid] then
        Ext.Entity.Unsubscribe(Session.MovementResourceListeners[uuid])
        Session.MovementResourceListeners[uuid] = nil
    end
end

local function uncapMovementDistances()
    for entityUuid, _ in pairs(M.Roster.getBrawlers()) do
        if entityUuid and Ext.Entity.Get(entityUuid) then
            capMovementDistance(entityUuid)
            uncapMovementDistance(entityUuid)
            if Session.MovementResourceListeners[entityUuid] ~= nil then
                Ext.Entity.Unsubscribe(Session.MovementResourceListeners[entityUuid])
            end
            Session.MovementResourceListeners[entityUuid] = Ext.Entity.Subscribe("ActionResources", onMovementResourceChanged, Ext.Entity.Get(entityUuid))
        else
            print("WARN brawler uuid or entity not found, what happened here?", entityUuid, M.Utils.getDisplayName(entityUuid))
        end
    end
end

local function setupPartyMembersHitpoints()
    for partyMemberUuid, _ in pairs(Session.Players) do
        if Ext.Entity.Get(partyMemberUuid) then
            refreshHitpoints(partyMemberUuid)
            if Session.PartyMembersHitpointsListeners[partyMemberUuid] ~= nil then
                Ext.Entity.Unsubscribe(Session.PartyMembersHitpointsListeners[partyMemberUuid])
            end
            Session.PartyMembersHitpointsListeners[partyMemberUuid] = Ext.Entity.Subscribe("Health", onPartyMemberHealthChanged, Ext.Entity.Get(partyMemberUuid))
        else
            print("WARN party member uuid or entity not found, what happened here?", partyMemberUuid)
        end
    end
end

local function recapMovementDistances()
    -- copy the keys first, capMovementDistance removes records as it goes
    local uuids = {}
    for uuid, _ in pairs(movementRecords()) do
        table.insert(uuids, uuid)
    end
    for _, uuid in ipairs(uuids) do
        capMovementDistance(uuid)
    end
    for _, listener in pairs(Session.MovementResourceListeners) do
        Ext.Entity.Unsubscribe(listener)
    end
    Session.MovementResourceListeners = {}
end

local function revertAllModifiedHitpoints()
    local uuids = {}
    for uuid, _ in pairs(hitpointsRecords()) do
        table.insert(uuids, uuid)
    end
    for _, uuid in ipairs(uuids) do
        revertHitpoints(uuid)
    end
    for _, listener in pairs(Session.PartyMembersHitpointsListeners) do
        Ext.Entity.Unsubscribe(listener)
    end
    Session.PartyMembersHitpointsListeners = {}
end

local function setMaxPartySize()
    Osi.SetMaxPartySizeOverride(Settings.MaxPartySize)
    Osi.PROC_CheckPartyFull()
end

local function setupPlayer(guid)
    local uuid = M.Osi.GetUUID(guid)
    if uuid then
        if not Session.Players then
            Session.Players = {}
        end
        Session.Players[uuid] = {
            uuid = uuid,
            guid = guid,
            displayName = Utils.getDisplayName(uuid),
            userId = Osi.GetReservedUserID(uuid),
        }
        Osi.SetCanJoinCombat(uuid, 1)
    end
end

local function resetPlayers()
    Session.Players = {}
    for _, player in pairs(Osi.DB_PartyMembers:Get(nil)) do
        setupPlayer(player[1])
    end
end

local function setIsControllingDirectly()
    if Session.Players ~= nil and next(Session.Players) ~= nil then
        for playerUuid, player in pairs(Session.Players) do
            player.isControllingDirectly = false
        end
        local entities = Ext.Entity.GetAllEntitiesWithComponent("ClientControl")
        for _, entity in ipairs(entities) do
            -- New player (client) just joined: they might not be in the Session.Players table yet
            if Session.Players[entity.Uuid.EntityUuid] == nil then
                resetPlayers()
            end
        end
        Session.LastControlledUuid = Session.LastControlledUuid or {}
        for _, entity in ipairs(entities) do
            local entityUuid = entity.Uuid.EntityUuid
            Session.Players[entityUuid].isControllingDirectly = true
            -- Per-user fallback for round-turnover deselect window.
            local userId = entity.UserReservedFor and entity.UserReservedFor.UserID
            if userId then
                local prev = Session.LastControlledUuid[userId]
                if prev ~= entityUuid then
                    debugPrint(string.format("LastControlledUuid[%s] %s -> %s",
                        tostring(userId),
                        tostring(prev and (M.Utils.getDisplayName(prev) or prev) or "nil"),
                        tostring(M.Utils.getDisplayName(entityUuid) or entityUuid)))
                end
                Session.LastControlledUuid[userId] = entityUuid
                -- the game hands control to the highest initiative as combat starts, often before CombatStarted
                -- reaches us, so remember who it was out of combat too
                if Osi.IsInCombat(entityUuid) ~= 1 then
                    Session.ControlledBeforeCombat = Session.ControlledBeforeCombat or {}
                    Session.ControlledBeforeCombat[userId] = entityUuid
                end
            end
        end
    end
end

local function endBrawls()
    local hostCharacter = M.Osi.GetHostCharacter()
    if hostCharacter then
        local level = M.Osi.GetRegion(hostCharacter)
        if level then
            Roster.endBrawl(level)
        end
    end
end

return {
    getArchetype = getArchetype,
    areAnyPlayersTargeting = areAnyPlayersTargeting,
    isAnyDirectlyControlledCasting = isAnyDirectlyControlledCasting,
    checkForDownedOrDeadPlayers = checkForDownedOrDeadPlayers,
    isInCombat = isInCombat,
    areAnyPlayersBrawling = areAnyPlayersBrawling,
    getNumEnemiesRemaining = getNumEnemiesRemaining,
    isPlayerControllingDirectly = isPlayerControllingDirectly,
    getPlayerByUserId = getPlayerByUserId,
    getToTCombatHelper = getToTCombatHelper,
    isDialogHolding = isDialogHolding,
    isToTCombatHelper = isToTCombatHelper,
    disableDynamicCombatCamera = disableDynamicCombatCamera,
    isPartyInRealTime = isPartyInRealTime,
    hasDirectHeal = hasDirectHeal,
    reloadRecords = reloadRecords,
    revertHitpoints = revertHitpoints,
    modifyHitpoints = modifyHitpoints,
    refreshHitpoints = refreshHitpoints,
    setupPartyMembersHitpoints = setupPartyMembersHitpoints,
    revertAllModifiedHitpoints = revertAllModifiedHitpoints,
    capMovementDistance = capMovementDistance,
    stopMovementListener = stopMovementListener,
    capIdleNpcs = capIdleNpcs,
    uncapMovementDistance = uncapMovementDistance,
    uncapMovementDistances = uncapMovementDistances,
    recapMovementDistances = recapMovementDistances,
    setMaxPartySize = setMaxPartySize,
    setupPlayer = setupPlayer,
    resetPlayers = resetPlayers,
    setIsControllingDirectly = setIsControllingDirectly,
    endBrawls = endBrawls,
    Settings = Settings,
    Session = Session,
}
