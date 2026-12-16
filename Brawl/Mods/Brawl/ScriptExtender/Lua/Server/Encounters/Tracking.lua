Encounters = Encounters or {}
Encounters.Tracking = Encounters.Tracking or {}
Encounters.Tracking.spawned = {}             -- { [uuid] = { tier = "...", level = "..." } }
Encounters.Tracking.pendingPileScore = 0     -- accumulated tier value of slain tracked enemies

local debugPrint = Utils.debugPrint
local trace = function(s) debugPrint("[EncTrack] " .. s) end

-- Spawns are permanent entities, so the list has to survive a reload too (EncounterSpawns mod var)
local function save()
    Ext.Vars.GetModVariables(ModuleUUID).EncounterSpawns = {
        spawned = Encounters.Tracking.spawned,
        pileScore = Encounters.Tracking.pendingPileScore,
    }
end

function Encounters.Tracking.add(guid, tier)
    if guid and guid ~= "" then
        Encounters.Tracking.spawned[guid] = { tier = tier, level = Osi.GetRegion(guid) }
        save()
        trace(string.format("add %s tier=%s count=%d", tostring(guid), tostring(tier), Encounters.Tracking.count()))
    end
end

function Encounters.Tracking.count()
    local n = 0
    for _ in pairs(Encounters.Tracking.spawned) do n = n + 1 end
    return n
end

-- spawns still up in this level, the saved list also holds ones left behind elsewhere
function Encounters.Tracking.countAlive()
    local n = 0
    for uuid in pairs(Encounters.Tracking.spawned) do
        if Ext.Entity.Get(uuid) and Osi.IsDead(uuid) == 0 then n = n + 1 end
    end
    return n
end

function Encounters.Tracking.clear()
    Encounters.Tracking.spawned = {}
    Encounters.Tracking.pendingPileScore = 0
    save()
end

-- Load the saved list and forget anything that's gone from this level. Entries from other levels stay, those
-- entities just aren't loaded right now.
function Encounters.Tracking.load(level)
    local stored = Ext.Vars.GetModVariables(ModuleUUID).EncounterSpawns or {}
    local spawned = {}
    local pruned = 0
    for uuid, rec in pairs(stored.spawned or {}) do
        if rec.level and rec.level ~= level then
            spawned[uuid] = rec
        elseif Ext.Entity.Get(uuid) then
            spawned[uuid] = rec
        else
            pruned = pruned + 1
        end
    end
    Encounters.Tracking.spawned = spawned
    Encounters.Tracking.pendingPileScore = stored.pileScore or 0
    if pruned > 0 then
        save()
    end
    trace(string.format("load level=%s count=%d pruned=%d", tostring(level), Encounters.Tracking.count(), pruned))
end

-- Credit a tracked kill: drop kill-loot, accumulate pile score, drop pile if count -> 0.
-- Idempotent against double-call: returns early if uuid no longer in `spawned`.
local function creditKill(uuid)
    local rec = Encounters.Tracking.spawned[uuid]
    if not rec then return end
    Loot.dropOnKill(uuid)
    Encounters.Tracking.pendingPileScore = Encounters.Tracking.pendingPileScore + Compositions.tierValue(rec.tier)
    Encounters.Tracking.spawned[uuid] = nil
    trace(string.format("kill %s tier=%s pileScore=%d remaining=%d",
        tostring(uuid), tostring(rec.tier), Encounters.Tracking.pendingPileScore, Encounters.Tracking.count()))
    if Encounters.Tracking.count() == 0 then
        local rolls = Encounters.Tracking.pendingPileScore
        Encounters.Tracking.pendingPileScore = 0
        trace(string.format("all down -- pile rolls=%d", rolls))
        Loot.dropEncounterPile(nil, rolls)
    end
    save()
end

-- Only purge DEAD entries; alive spawns (fled, mid-fight, just-spawned during a brief combat-end flicker) persist.
-- Credits dead entries as kills so endBrawl racing ahead of the Died event still drops the pile.
function Encounters.Tracking.pruneDead()
    local removed = 0
    local deadUuids = {}
    for uuid, _ in pairs(Encounters.Tracking.spawned) do
        if not uuid or uuid == "" then
            Encounters.Tracking.spawned[uuid] = nil
            removed = removed + 1
        elseif Osi.IsDead(uuid) == 1 then
            deadUuids[#deadUuids + 1] = uuid
        end
    end
    for _, uuid in ipairs(deadUuids) do
        creditKill(uuid)
        removed = removed + 1
    end
    if removed > 0 then
        save()
        trace(string.format("pruneDead removed=%d remaining=%d", removed, Encounters.Tracking.count()))
    elseif Encounters.Tracking.count() > 0 then
        trace(string.format("pruneDead noop -- %d still alive in spawned", Encounters.Tracking.count()))
    end
end

-- Remove any surviving Brawl-spawned entities. Called on long rest. NOT on combat-end (would nuke fresh spawns).
-- Entries whose entity isn't loaded right now (left behind in another level) are kept for later.
function Encounters.Tracking.removeAllSurvivors()
    local removed = 0
    local kept = {}
    for uuid, rec in pairs(Encounters.Tracking.spawned) do
        if not Ext.Entity.Get(uuid) then
            kept[uuid] = rec
        elseif Osi.IsDead(uuid) == 0 then
            Utils.remove(uuid)
            removed = removed + 1
        end
    end
    if removed > 0 then
        trace(string.format("removeAllSurvivors removed=%d", removed))
    end
    Encounters.Tracking.spawned = kept
    Encounters.Tracking.pendingPileScore = 0
    save()
end

local function onDied(entityGuid)
    local key = Osi.GetUUID(entityGuid)
    if not key then return end
    creditKill(key)
end

Ext.Osiris.RegisterListener("Died", 1, "after", onDied)
Ext.Osiris.RegisterListener("LevelGameplayStarted", 2, "after", function(level, _)
    Encounters.Tracking.load(level)
end)
-- a Lua reset wipes the in-memory list too, LevelGameplayStarted doesn't fire for that
Ext.Events.ResetCompleted:Subscribe(function ()
    local host = Osi.GetHostCharacter()
    if host then
        Encounters.Tracking.load(Osi.GetRegion(host))
    end
end)
