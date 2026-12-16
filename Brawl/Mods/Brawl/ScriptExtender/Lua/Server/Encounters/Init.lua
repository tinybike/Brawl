Encounters = Encounters or {}

local debugPrint = Utils.debugPrint

local function getAutoSpawnOnCombatStart()
    return Ext.Vars.GetModVariables(ModuleUUID).AutoSpawnEncounterOnCombatStart == true
end

local function setAutoSpawnOnCombatStart(enabled)
    Ext.Vars.GetModVariables(ModuleUUID).AutoSpawnEncounterOnCombatStart = (enabled == true)
end

local function getHostileToAllEncounter()
    return Ext.Vars.GetModVariables(ModuleUUID).HostileToAllEncounter == true
end

local function setHostileToAllEncounter(enabled)
    Ext.Vars.GetModVariables(ModuleUUID).HostileToAllEncounter = (enabled == true)
end

local function getAutoSpawnPerRoundEnabled()
    return Ext.Vars.GetModVariables(ModuleUUID).AutoSpawnEncounterPerRoundEnabled == true
end

local function setAutoSpawnPerRoundEnabled(enabled)
    Ext.Vars.GetModVariables(ModuleUUID).AutoSpawnEncounterPerRoundEnabled = (enabled == true)
end

local function getAutoSpawnPerRoundChance()
    local v = Ext.Vars.GetModVariables(ModuleUUID).AutoSpawnEncounterPerRoundChance
    if type(v) ~= "number" then return 5 end
    return math.max(0, math.min(100, math.floor(v)))
end

local function setAutoSpawnPerRoundChance(value)
    local n = tonumber(value) or 0
    Ext.Vars.GetModVariables(ModuleUUID).AutoSpawnEncounterPerRoundChance = math.max(0, math.min(100, math.floor(n)))
end

local function getRandomEncountersInWildEnabled()
    return Ext.Vars.GetModVariables(ModuleUUID).RandomEncountersInWildEnabled == true
end

local function setRandomEncountersInWildEnabled(enabled)
    Ext.Vars.GetModVariables(ModuleUUID).RandomEncountersInWildEnabled = (enabled == true)
end

local function getRandomEncountersInWildChance()
    local v = Ext.Vars.GetModVariables(ModuleUUID).RandomEncountersInWildChance
    if type(v) ~= "number" then return 5 end
    return math.max(0, math.min(100, math.floor(v)))
end

local function setRandomEncountersInWildChance(value)
    local n = tonumber(value) or 0
    Ext.Vars.GetModVariables(ModuleUUID).RandomEncountersInWildChance = math.max(0, math.min(100, math.floor(n)))
end

Encounters.getAutoSpawnOnCombatStart = getAutoSpawnOnCombatStart
Encounters.setAutoSpawnOnCombatStart = setAutoSpawnOnCombatStart
Encounters.getHostileToAllEncounter = getHostileToAllEncounter
Encounters.setHostileToAllEncounter = setHostileToAllEncounter
Encounters.getAutoSpawnPerRoundEnabled = getAutoSpawnPerRoundEnabled
Encounters.setAutoSpawnPerRoundEnabled = setAutoSpawnPerRoundEnabled
Encounters.getAutoSpawnPerRoundChance = getAutoSpawnPerRoundChance
Encounters.setAutoSpawnPerRoundChance = setAutoSpawnPerRoundChance
Encounters.getRandomEncountersInWildEnabled = getRandomEncountersInWildEnabled
Encounters.setRandomEncountersInWildEnabled = setRandomEncountersInWildEnabled
Encounters.getRandomEncountersInWildChance = getRandomEncountersInWildChance
Encounters.setRandomEncountersInWildChance = setRandomEncountersInWildChance

-- Vanilla "Evil_NPC" faction. Normally applied via applyFactionWhenMerged (deferred to avoid splinter/autopause loop);
-- hostileToAll spawns apply it immediately because the merge wait never resolves and the late SetFaction breaks bystander hostility.
local ENEMY_FACTION = "64321d50-d516-b1b2-cfac-2eb773de1ff6"

local function applyFactionImmediately(guids)
    local applied = 0
    for _, g in ipairs(guids) do
        if Osi.IsDead(g) ~= 1 then
            Osi.SetFaction(g, ENEMY_FACTION)
            applied = applied + 1
        end
    end
    debugPrint(string.format("[Encounters] hostileToAll: SetFaction applied immediately to %d/%d", applied, #guids))
end

local function applyFactionWhenMerged(guids, host)
    if not guids or #guids == 0 or not host then return end

    local done = false
    local handle = nil

    local function applyFaction()
        local applied = 0
        for _, g in ipairs(guids) do
            if Osi.IsDead(g) ~= 1 then
                Osi.SetFaction(g, ENEMY_FACTION)
                applied = applied + 1
            end
        end
        debugPrint(string.format("[Encounters] SetFaction applied to %d/%d spawned enemies", applied, #guids))
    end

    local function isMerged()
        local hostCombat = Osi.CombatGetGuidFor(host)
        if not hostCombat or hostCombat == "" then return false end
        for _, g in ipairs(guids) do
            if Osi.IsDead(g) ~= 1 and Osi.CombatGetGuidFor(g) ~= hostCombat then
                return false
            end
        end
        return true
    end

    local function tryFinish()
        if done then return end
        if isMerged() then
            done = true
            if handle then Ext.Osiris.UnregisterListener(handle); handle = nil end
            applyFaction()
        end
    end

    tryFinish()
    if done then return end

    handle = Ext.Osiris.RegisterListener("CombatEnded", 1, "after", tryFinish)

    -- Safety cap: 30s. Apply anyway so persistent hostility still kicks in even if the engine never merged
    -- (e.g. genuine multi-combat scenario). At worst we re-trigger a tiny splinter, which by then is harmless.
    Ext.Timer.WaitFor(30000, function()
        if done then return end
        done = true
        if handle then Ext.Osiris.UnregisterListener(handle); handle = nil end
        debugPrint("[Encounters] applyFactionWhenMerged timeout (30s) — applying anyway")
        applyFaction()
    end)
end

function Encounters.testSpawn(templateUuid, distance, peaceful)
    if not templateUuid or templateUuid == "" then
        debugPrint("[Encounters] testSpawn: templateUuid required")
        return
    end
    distance = distance or 5

    local host = Osi.GetHostCharacter()
    local px, py, pz = Osi.GetPosition(host)
    local point = Spawn.findValidNear({px + distance, py, pz + distance}, 5, host)
    if not point then
        debugPrint("[Encounters] testSpawn: no valid position found near host")
        return
    end
    if peaceful then
        local guid = Osi.CreateAt(templateUuid, point[1], point[2], point[3], 0, 1, "")
        if guid and guid ~= "" then
            Osi.SetCanJoinCombat(guid, 1)
            Osi.SetCanFight(guid, 1)
        end
        return guid
    end
    return Spawn.enemyAt(templateUuid, point, host, "test")
end

function Encounters.spawnWave(templateUuid, count, radius)
    if not templateUuid or templateUuid == "" then
        debugPrint("[Encounters] spawnWave: templateUuid required")
        return
    end
    count = count or 5
    radius = radius or 14

    local host = Osi.GetHostCharacter()
    local points = SpawnPoints.ringAround(host, count, radius)
    if #points == 0 then
        debugPrint("[Encounters] spawnWave: no valid spawn points generated")
        return
    end

    local guids = {}
    for i, point in ipairs(points) do
        local guid = Spawn.enemyAt(templateUuid, point, host, "anchor " .. i)
        if guid then table.insert(guids, guid) end
    end
    debugPrint(string.format("[Encounters] spawnWave: spawned %d/%d enemies", #guids, count))
    Spawn.ensureInCombat(guids, host)
    return guids
end

local ENGAGEMENT_RANGE_M = 7  -- engine's flat engagement range; per-enemy search radius for hostile-to-all pull-in

local function makeHostileToAll(spawnedGuids)
    local spawnedSet = {}
    for _, guid in ipairs(spawnedGuids) do spawnedSet[guid] = true end

    -- one pass over the level's characters against every spawn, not a full scan per spawned enemy
    local spots = {}
    for _, spawnedGuid in ipairs(spawnedGuids) do
        local e = Ext.Entity.Get(spawnedGuid)
        if e and e.Transform then spots[#spots + 1] = e.Transform.Transform.Translate end
    end
    local rangeSquared = ENGAGEMENT_RANGE_M * ENGAGEMENT_RANGE_M
    local bystanderSet = {}
    for _, e in ipairs(Ext.Entity.GetAllEntitiesWithComponent("ServerCharacter")) do
        local candidateUuid = e.Uuid and e.Uuid.EntityUuid
        local pos = e.Transform and e.Transform.Transform and e.Transform.Transform.Translate
        local near = false
        for _, s in ipairs(pos and candidateUuid and not spawnedSet[candidateUuid] and spots or {}) do
            local dx, dy, dz = s[1] - pos[1], s[2] - pos[2], s[3] - pos[3]
            if dx*dx + dy*dy + dz*dz <= rangeSquared then near = true break end
        end
        -- allies and NPCs the story keeps out of fights (CanJoinCombat 0) stay out of it
        if near
                and Utils.isAliveAndCanFight(candidateUuid)
                and Osi.IsPartyMember(candidateUuid, 1) ~= 1
                and Osi.IsAlly(Osi.GetHostCharacter(), candidateUuid) ~= 1
                and Osi.CanJoinCombat(candidateUuid) == 1
                and not Utils.isCombatHelper(candidateUuid)
                and Osi.IsDead(candidateUuid) ~= 1 then
            bystanderSet[candidateUuid] = true
        end
    end

    local bystanderCount = 0
    for _ in pairs(bystanderSet) do bystanderCount = bystanderCount + 1 end

    local engaged = 0
    for bystanderUuid in pairs(bystanderSet) do
        for _, spawnedGuid in ipairs(spawnedGuids) do
            Osi.SetRelationTemporaryHostile(spawnedGuid, bystanderUuid)
            Osi.SetRelationTemporaryHostile(bystanderUuid, spawnedGuid)
            Osi.EnterCombat(spawnedGuid, bystanderUuid)
            Osi.EnterCombat(bystanderUuid, spawnedGuid)
            engaged = engaged + 1
        end
    end
    debugPrint(string.format("[Encounters] hostileToAll: %d bystanders, %d pairs engaged", bystanderCount, engaged))
end

local BYSTANDER_RADIUS_M = 30
local MAX_LIVING_SPAWNS = 20

-- spawns drag in whoever's close (camp companions, townsfolk, story NPCs). returns why not, or nil
local function spawnBlocker(host)
    local hostEntity = Ext.Entity.Get(host)
    if not hostEntity or not hostEntity.Transform then return "No spawn point" end
    if hostEntity.CampPresence ~= nil then return "No encounters in camp" end
    if State.Session.IsInDialog then return "No encounters during dialog" end

    local hostPos = hostEntity.Transform.Transform.Translate
    local hostCombat = Osi.CombatGetGuidFor(host)
    local rangeSquared = BYSTANDER_RADIUS_M * BYSTANDER_RADIUS_M
    for _, e in ipairs(Ext.Entity.GetAllEntitiesWithComponent("ServerCharacter")) do
        local uuid = e.Uuid and e.Uuid.EntityUuid
        local pos = e.Transform and e.Transform.Transform.Translate
        if uuid and pos and uuid ~= host then
            local dx, dy, dz = pos[1] - hostPos[1], pos[2] - hostPos[2], pos[3] - hostPos[3]
            if dx*dx + dy*dy + dz*dz <= rangeSquared
                    and Osi.IsDead(uuid) == 0
                    and Osi.IsOnStage(uuid) == 1
                    and Osi.CanJoinCombat(uuid) == 1
                    and Osi.CanFight(uuid) == 1
                    and (e.Health and e.Health.MaxHp or 0) >= 10 -- rats and birds don't count
                    and Osi.IsPartyMember(uuid, 1) ~= 1
                    and not Encounters.Tracking.spawned[uuid]
                    and not Utils.isCombatHelper(uuid) then
                -- enemies we're already fighting are fine, story NPCs off doing their own thing aren't
                local fightingUs = hostCombat and hostCombat ~= "" and Osi.CombatGetGuidFor(uuid) == hostCombat
                if Osi.IsEnemy(host, uuid) == 0 or (e.IsGlobal and not fightingUs) then
                    debugPrint(string.format("[Encounters] spawn refused, bystander %s", uuid))
                    return "Too many people around for an encounter"
                end
            end
        end
    end
end

function Encounters.spawnAtPlayer(opts)
    opts = opts or {}
    local host = opts.host or Osi.GetHostCharacter()
    local blocker = spawnBlocker(host)
    local alive = Encounters.Tracking.countAlive()
    if not blocker and alive >= MAX_LIVING_SPAWNS then
        blocker = "Too many encounter enemies still up"
    end
    if blocker then
        debugPrint("[Encounters] spawnAtPlayer refused: " .. blocker)
        if not opts.quiet then Utils.showNotification(host, blocker) end
        return nil, blocker
    end

    local playerLevel = opts.levelOverride or Compositions.hostLevel(host)
    local difficultyOffset = opts.difficultyOffset or 0
    local effLevel = math.max(1, playerLevel + difficultyOffset)
    local budget = opts.budget or Compositions.tierBudgetForPlayerLevel(effLevel)
    local hostileToAll = opts.hostileToAll == true

    local picks = Compositions.pickEncounterByTier(budget)
    if #picks == 0 then
        debugPrint("[Encounters] spawnAtPlayer: pickEncounterByTier returned no picks")
        return
    end
    -- boss is picked first, so trimming from the end keeps it
    while #picks > MAX_LIVING_SPAWNS - alive do
        table.remove(picks)
    end

    local anchorCount = opts.anchorCount or math.max(3, #picks)  -- one anchor per pick, no shared spawn positions
    local maxRadius = opts.maxRadius or opts.radius or 11
    local minRadius = opts.minRadius or 5
    local jitterM = opts.jitterM or 0

    debugPrint(string.format("[Encounters] spawnAtPlayer: playerLevel=%d (eff=%d) budget=%d, %d picks hostileToAll=%s",
        playerLevel, effLevel, budget, #picks, tostring(hostileToAll)))

    local anchors = SpawnPoints.ringAround(host, anchorCount, maxRadius, minRadius)
    if #anchors == 0 then
        debugPrint("[Encounters] spawnAtPlayer: no valid anchors generated")
        return
    end

    -- Suppress the resulting CombatStarted from re-triggering auto-spawn. Timer auto-clears if no event fires.
    Encounters.SuppressNextAutoSpawn = true
    Ext.Timer.WaitFor(5000, function() Encounters.SuppressNextAutoSpawn = false end)

    local guids = {}
    for slot, entry in ipairs(picks) do
        local anchorIdx = ((slot - 1) % #anchors) + 1
        local anchor = anchors[anchorIdx]
        local jx = anchor[1] + (math.random() * 2 - 1) * jitterM
        local jz = anchor[3] + (math.random() * 2 - 1) * jitterM
        local point = Spawn.findValidNear({jx, anchor[2], jz}, 3, host) or anchor

        local guid = Spawn.enemyAt(entry.uuid, point, host, string.format("enemy %d (%s)", slot, entry.tier))
        if guid then
            table.insert(guids, guid)
            Encounters.Tracking.add(guid, entry.tier)
        end
    end

    debugPrint(string.format("[Encounters] spawn: %d/%d enemies spawned", #guids, #picks))
    Spawn.ensureInCombat(guids, host)

    if hostileToAll and #guids > 0 then
        applyFactionImmediately(guids)
        Ext.Timer.WaitFor(2500, function() makeHostileToAll(guids) end)
    else
        applyFactionWhenMerged(guids, host)
    end

    return guids
end

-- Spawning and the encounter settings are host only. A refused setter sends the real value back so the
-- client's checkbox doesn't stay wrong.
local function hostOnly(handler, stateChannel, getState)
    return function(channel, payload, userId)
        if Commands.isHostUser(userId) then
            handler(payload, userId)
        elseif stateChannel then
            Ext.ServerNet.PostMessageToUser(userId, stateChannel, tostring(getState()))
        end
    end
end

Ext.RegisterNetListener("Encounters.SpawnAtPlayer", hostOnly(function(payload, userId)
    local opts = {}
    if payload and payload ~= "" then
        local ok, parsed = pcall(Ext.Json.Parse, payload)
        if ok and type(parsed) == "table" then
            opts = parsed
        else
            -- older clients sent just the difficulty offset
            opts = {difficultyOffset = tonumber(payload) or 0}
        end
    end
    -- spawn at whoever the host is controlling right now
    if not opts.host then
        local player = State.getPlayerByUserId(Utils.peerToUserId(userId))
        if player and player.uuid then opts.host = player.uuid end
    end
    Encounters.spawnAtPlayer(opts)
end))

Ext.RegisterNetListener("Encounters.SetAutoSpawnOnCombatStart", hostOnly(function(payload)
    setAutoSpawnOnCombatStart(payload == "true")
    debugPrint(string.format("[Encounters] AutoSpawnOnCombatStart = %s", tostring(getAutoSpawnOnCombatStart())))
end, "Encounters.AutoSpawnState", getAutoSpawnOnCombatStart))

Ext.RegisterNetListener("Encounters.RequestAutoSpawnState", function(channel, payload, userId)
    Ext.ServerNet.PostMessageToUser(userId, "Encounters.AutoSpawnState", tostring(getAutoSpawnOnCombatStart()))
end)

Ext.RegisterNetListener("Encounters.SetHostileToAll", hostOnly(function(payload)
    setHostileToAllEncounter(payload == "true")
    debugPrint(string.format("[Encounters] HostileToAllEncounter = %s", tostring(getHostileToAllEncounter())))
end, "Encounters.HostileToAllState", getHostileToAllEncounter))

Ext.RegisterNetListener("Encounters.RequestHostileToAllState", function(channel, payload, userId)
    Ext.ServerNet.PostMessageToUser(userId, "Encounters.HostileToAllState", tostring(getHostileToAllEncounter()))
end)

Ext.RegisterNetListener("Encounters.SetAutoSpawnPerRoundEnabled", hostOnly(function(payload)
    setAutoSpawnPerRoundEnabled(payload == "true")
    debugPrint(string.format("[Encounters] AutoSpawnPerRoundEnabled = %s", tostring(getAutoSpawnPerRoundEnabled())))
end, "Encounters.AutoSpawnPerRoundEnabledState", getAutoSpawnPerRoundEnabled))

Ext.RegisterNetListener("Encounters.RequestAutoSpawnPerRoundEnabled", function(channel, payload, userId)
    Ext.ServerNet.PostMessageToUser(userId, "Encounters.AutoSpawnPerRoundEnabledState", tostring(getAutoSpawnPerRoundEnabled()))
end)

Ext.RegisterNetListener("Encounters.SetAutoSpawnPerRoundChance", hostOnly(function(payload)
    setAutoSpawnPerRoundChance(payload)
    debugPrint(string.format("[Encounters] AutoSpawnPerRoundChance = %d", getAutoSpawnPerRoundChance()))
end, "Encounters.AutoSpawnPerRoundChanceState", getAutoSpawnPerRoundChance))

Ext.RegisterNetListener("Encounters.RequestAutoSpawnPerRoundChance", function(channel, payload, userId)
    Ext.ServerNet.PostMessageToUser(userId, "Encounters.AutoSpawnPerRoundChanceState", tostring(getAutoSpawnPerRoundChance()))
end)

Ext.RegisterNetListener("Encounters.SetRandomEncountersInWildEnabled", hostOnly(function(payload)
    setRandomEncountersInWildEnabled(payload == "true")
    debugPrint(string.format("[Encounters] RandomEncountersInWildEnabled = %s", tostring(getRandomEncountersInWildEnabled())))
end, "Encounters.RandomEncountersInWildEnabledState", getRandomEncountersInWildEnabled))

Ext.RegisterNetListener("Encounters.RequestRandomEncountersInWildEnabled", function(channel, payload, userId)
    Ext.ServerNet.PostMessageToUser(userId, "Encounters.RandomEncountersInWildEnabledState", tostring(getRandomEncountersInWildEnabled()))
end)

Ext.RegisterNetListener("Encounters.SetRandomEncountersInWildChance", hostOnly(function(payload)
    setRandomEncountersInWildChance(payload)
    debugPrint(string.format("[Encounters] RandomEncountersInWildChance = %d", getRandomEncountersInWildChance()))
end, "Encounters.RandomEncountersInWildChanceState", getRandomEncountersInWildChance))

Ext.RegisterNetListener("Encounters.RequestRandomEncountersInWildChance", function(channel, payload, userId)
    Ext.ServerNet.PostMessageToUser(userId, "Encounters.RandomEncountersInWildChanceState", tostring(getRandomEncountersInWildChance()))
end)

-- Auto-spawn fires once per combat on the first party-member EnteredCombat (NPC-on-NPC fights don't trigger).
Encounters.AutoSpawnedCombats = Encounters.AutoSpawnedCombats or {}

local function modOn()
    return State and State.Settings and State.Settings.ModEnabled
end

Ext.Osiris.RegisterListener("EnteredCombat", 2, "after", function(entityGuid, combatGuid)
    if not modOn() or not getAutoSpawnOnCombatStart() then return end
    if Encounters.AutoSpawnedCombats[combatGuid] then return end
    if Osi.IsPartyMember(entityGuid, 1) ~= 1 then return end
    if Encounters.SuppressNextAutoSpawn then
        Encounters.SuppressNextAutoSpawn = false
        Encounters.AutoSpawnedCombats[combatGuid] = true
        return
    end
    Encounters.AutoSpawnedCombats[combatGuid] = true
    local host = M.Osi.GetUUID(entityGuid) or Osi.GetHostCharacter()
    -- give the enemies a moment to join, or the bystander check sees them as not in our fight yet
    Ext.Timer.WaitFor(1000, function()
        if not modOn() or Osi.CombatGetGuidFor(host) ~= combatGuid then return end
        Encounters.spawnAtPlayer({hostileToAll = getHostileToAllEncounter(), host = host})
    end)
end)

Ext.Osiris.RegisterListener("CombatEnded", 1, "after", function(combatGuid)
    Encounters.AutoSpawnedCombats[combatGuid] = nil
end)

Ext.Osiris.RegisterListener("LongRestFinished", 0, "after", function()
    Encounters.Tracking.removeAllSurvivors()
end)

-- RT rounds are 6 s and can spin several a second when the turn order breaks, so in RT the chance is per
-- 30 s of combat instead of per round
local RT_ROLL_INTERVAL_MS = 30000
local lastRtRoll = 0

Ext.Osiris.RegisterListener("CombatRoundStarted", 2, "after", function(combatGuid, round)
    if not modOn() or not getAutoSpawnPerRoundEnabled() then return end
    local chance = getAutoSpawnPerRoundChance()
    if chance <= 0 then return end
    local host = Osi.GetHostCharacter()
    if not host then return end
    if Osi.CombatGetGuidFor(host) ~= combatGuid then return end  -- only the host's combat
    if not State.Settings.TurnBasedSwarmMode and not Pause.isPartyInFTB() then
        local now = Ext.Utils.MonotonicTime()
        if now - lastRtRoll < RT_ROLL_INTERVAL_MS then return end
        lastRtRoll = now
    end
    if math.random(1, 100) > chance then return end
    debugPrint(string.format("[Encounters] per-round roll hit (chance=%d%%, round=%s)", chance, tostring(round)))
    Encounters.spawnAtPlayer({hostileToAll = getHostileToAllEncounter(), host = host, quiet = true})
end)

-- Wilderness encounters: poll the host's position and roll once per 20 m walked
local WILD_TICK_MS = 10000
local WILD_METERS_PER_ROLL = 20
local WILD_TELEPORT_THRESHOLD_M = 50
local wildLastPos = nil
local wildDistanceAccum = 0

local function wildernessTick()
    Ext.Timer.WaitFor(WILD_TICK_MS, wildernessTick)
    if not modOn() or not getRandomEncountersInWildEnabled() then
        wildLastPos = nil
        wildDistanceAccum = 0
        return
    end
    local host = Osi.GetHostCharacter()
    if not host then return end
    if Osi.IsInCombat(host) == 1 then
        wildLastPos = nil
        wildDistanceAccum = 0
        return
    end
    -- no rolls during dialog, pause or at camp; drop the last position so a teleport out of it doesn't count as walking
    local hostEntity = Ext.Entity.Get(host)
    if State.Session.IsInDialog or Pause.isPartyInFTB() or (hostEntity and hostEntity.CampPresence ~= nil) then
        wildLastPos = nil
        return
    end
    local px, py, pz = Osi.GetPosition(host)
    if not px then return end
    if wildLastPos then
        local dx = px - wildLastPos[1]
        local dy = py - wildLastPos[2]
        local dz = pz - wildLastPos[3]
        local d = math.sqrt(dx*dx + dy*dy + dz*dz)
        if d > 0 and d < WILD_TELEPORT_THRESHOLD_M then  -- ignore teleports / level loads
            wildDistanceAccum = wildDistanceAccum + d
        end
    end
    wildLastPos = {px, py, pz}
    while wildDistanceAccum >= WILD_METERS_PER_ROLL do
        wildDistanceAccum = wildDistanceAccum - WILD_METERS_PER_ROLL
        local chance = getRandomEncountersInWildChance()
        if chance > 0 and math.random(1, 100) <= chance then
            debugPrint(string.format("[Encounters] wilderness roll hit (chance=%d%%)", chance))
            wildDistanceAccum = 0
            -- refuses near townsfolk, so this only lands out in the wild
            Encounters.spawnAtPlayer({hostileToAll = getHostileToAllEncounter(), host = host, quiet = true})
            return
        end
    end
end

Ext.Timer.WaitFor(WILD_TICK_MS, wildernessTick)
