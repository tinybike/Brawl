local debugPrint = Utils.debugPrint
local debugDump = Utils.debugDump

local function getActionResource(entity, resourceType)
    if entity and entity.ActionResources and entity.ActionResources.Resources then
        local resources = entity.ActionResources.Resources
        if resources[Constants.ACTION_RESOURCES[resourceType]] and resources[Constants.ACTION_RESOURCES[resourceType]][1] then
            return resources[Constants.ACTION_RESOURCES[resourceType]][1]
        end
    end
end

local function getActionResourceMaxAmount(entity, resourceType)
    return (getActionResource(entity, resourceType) or {}).MaxAmount
end

local function getActionResourceAmount(entity, resourceType)
    return (getActionResource(entity, resourceType) or {}).Amount
end

local function getActionPointsRemaining(uuid)
    return getActionResourceAmount(Ext.Entity.Get(uuid), "ActionPoint") or 0
end

local function getBonusActionPointsRemaining(uuid)
    return getActionResourceAmount(Ext.Entity.Get(uuid), "BonusActionPoint") or 0
end

local function restoreSpellSlots(uuid)
    if uuid then
        local entity = Ext.Entity.Get(uuid)
        if entity and entity.ActionResources and entity.ActionResources.Resources then
            local spellSlots = entity.ActionResources.Resources[Constants.ACTION_RESOURCES.SpellSlot]
            if spellSlots then
                for _, spellSlot in ipairs(spellSlots) do
                    if spellSlot.Amount < spellSlot.MaxAmount then
                        spellSlot.Amount = spellSlot.MaxAmount
                    end
                end
            end
            entity:Replicate("ActionResources")
        end
    end
end

local function restoreActionResource(entity, resourceType)
    local resource = getActionResource(entity, resourceType)
    if resource and resource.Amount < resource.MaxAmount then
        resource.Amount = resource.MaxAmount
        entity:Replicate("ActionResources")
    end
end

local function getActionResourceInfo(uuid)
    return Ext.StaticData.Get(uuid, "ActionResource")
end

local function getActionResourceName(uuid)
    local actionResourceInfo = getActionResourceInfo(uuid)
    if actionResourceInfo then
        return actionResourceInfo.Name
    end
end

-- thank u celerev and hippo0o
local function restoreAllActionResources(entityUuid)
    local entity = Ext.Entity.Get(entityUuid)
    if entity and entity.ActionResources and entity.ActionResources.Resources then
        for resourceUuid, resourceList in pairs(entity.ActionResources.Resources) do
            for _, resource in pairs(resourceList) do
                local actionResourceInfo = M.Resources.getActionResourceInfo(resource.ResourceUUID)
                if actionResourceInfo and actionResourceInfo.Name and not actionResourceInfo.IsSpellResource then
                    debugPrint("restoring resource", M.Utils.getDisplayName(entityUuid), actionResourceInfo.Name)
                    resource.Amount = resource.MaxAmount
                end
            end
        end
        entity:Replicate("ActionResources")
    end
end

local function decreaseActionResource(uuid, resourceType, amount)
    local entity = Ext.Entity.Get(uuid)
    if entity and entity.ActionResources and entity.ActionResources.Resources then
        local resources = entity.ActionResources.Resources[Constants.ACTION_RESOURCES[resourceType]]
        if resources and resources[1] then
            if resources[1].Amount >= amount then
                resources[1].Amount = resources[1].Amount - amount
            else
                resources[1].Amount = 0.0
            end
        end
        entity:Replicate("ActionResources")
    end
end

local function refillTimerComplete(brawler, resourceType, timerHandle)
    if brawler and brawler.uuid and brawler.actionResources and brawler.actionResources[resourceType] then
        local refillQueue = brawler.actionResources[resourceType].refillQueue
        if refillQueue then
            for i, handle in ipairs(refillQueue) do
                if handle == timerHandle then
                    table.remove(refillQueue, i)
                    break
                end
            end
        end
        local entity = Ext.Entity.Get(brawler.uuid)
        if entity then
            local uuid = brawler.uuid
            local resource = Resources.getActionResource(entity, resourceType)
            if resource then
                local updatedAmount = math.min(resource.MaxAmount, resource.Amount + 1)
                resource.Amount = updatedAmount
                brawler.actionResources[resourceType].amount = updatedAmount
                debugPrint("refillTimerComplete", brawler.displayName, resourceType, updatedAmount)
                entity:Replicate("ActionResources")
            end
        end
    end
end

local function actionResourcesCallback(entity, _, _)
    if not State.Settings.TurnBasedSwarmMode and entity and entity.Uuid and entity.Uuid.EntityUuid then
        if Pause.isInFTB(entity) then
            return restoreActionResource(entity, "Movement")
        end
        local uuid = entity.Uuid.EntityUuid
        local brawler = Roster.getBrawlerByUuid(uuid)
        if brawler then
            for _, resourceType in ipairs(Constants.PER_TURN_ACTION_RESOURCES) do
                local savedActionResource = brawler.actionResources[resourceType]
                if savedActionResource and savedActionResource.amount then
                    local resource = getActionResource(entity, resourceType)
                    if resource and resource.Amount then
                        if resource.Amount < savedActionResource.amount then
                            local timer
                            timer = Ext.Timer.WaitFor(brawler.actionInterval, function ()
                                refillTimerComplete(brawler, resourceType, timer)
                            end)
                            table.insert(savedActionResource.refillQueue, timer)
                        end
                        savedActionResource.amount = resource.Amount
                    end
                end
            end
        end
    end
end

local function pauseActionResourcesRefillTimers(brawler)
    if brawler and brawler.actionResources then
        for _, resourceType in ipairs(Constants.PER_TURN_ACTION_RESOURCES) do
            if brawler.actionResources[resourceType] then
                local refillQueue = brawler.actionResources[resourceType].refillQueue
                if refillQueue then
                    for _, refillTimer in ipairs(refillQueue) do
                        Ext.Timer.Pause(refillTimer)
                    end
                end
            end
        end
    end
end

local function resumeActionResourcesRefillTimers(brawler)
    if brawler and brawler.actionResources then
        for _, resourceType in ipairs(Constants.PER_TURN_ACTION_RESOURCES) do
            if brawler.actionResources[resourceType] then
                local refillQueue = brawler.actionResources[resourceType].refillQueue
                if refillQueue then
                    for _, refillTimer in ipairs(refillQueue) do
                        Ext.Timer.Resume(refillTimer)
                    end
                end
            end
        end
    end
end

-- built once a tick (memoized), checking every spell against the whole list got slow on big spellbooks
local function getPreparedSet(uuid)
    local set = {}
    local entity = Ext.Entity.Get(uuid)
    if entity and entity.SpellBookPrepares and entity.SpellBookPrepares.PreparedSpells then
        for _, preparedSpell in ipairs(entity.SpellBookPrepares.PreparedSpells) do
            set[preparedSpell.OriginatorPrototype] = true
        end
    end
    return set
end

local function isSpellPrepared(uuid, spellName)
    return M.Resources.getPreparedSet(uuid)[spellName]
end

local function isSpellOnCooldown(uuid, spellName)
    if not spellName or not uuid then
        return true
    end
    local entity = Ext.Entity.Get(uuid)
    if not entity then
        return true
    end
    if entity.SpellBookCooldowns and entity.SpellBookCooldowns.Cooldowns then
        for _, cooldown in ipairs(entity.SpellBookCooldowns.Cooldowns) do
            if cooldown.SpellId and cooldown.SpellId.OriginatorPrototype == spellName then
                debugPrint(M.Utils.getDisplayName(uuid), "spell on cooldown", spellName, uuid)
                return true
            end
        end
    end
    return false
end

-- NPCs get charged the lowest free slot at or above the spell level (see deductCastedSpell). Players cast through
-- the game and it charges them itself, so they keep the exact level check.
local function hasSpellSlot(uuid, costType, level)
    if M.Osi.IsPlayer(uuid) == 1 then
        return (M.Osi.GetActionResourceValuePersonal(uuid, costType, level) or 0) >= 1
    end
    local entity = Ext.Entity.Get(uuid)
    local spellSlots = entity and entity.ActionResources and entity.ActionResources.Resources and entity.ActionResources.Resources[Constants.ACTION_RESOURCES[costType]]
    if spellSlots then
        for _, spellSlot in ipairs(spellSlots) do
            if spellSlot.Level >= level and spellSlot.Amount >= 1 then
                return true
            end
        end
    end
    return false
end

local function hasEnoughToCastSpell(casterUuid, spellName, variant, upcastLevel)
    if not M.Resources.isSpellPrepared(casterUuid, spellName) then
        debugPrint("Caster does not have spell", spellName, "prepared")
        return false
    end
    if variant ~= nil then
        spellName = variant
    end
    local spell = M.Spells.getSpellByName(spellName)
    if not spell then
        debugPrint("Error: spell not found")
        return false
    end
    local isExtraAttack = State.Session.ExtraAttackInProgress and State.Session.ExtraAttackInProgress[casterUuid]
    if isExtraAttack and not spell.triggersExtraAttack then
        return false
    end
    for costType, costValue in pairs(spell.costs) do
        -- Extra attacks don't cost AP/BA
        if isExtraAttack and (costType == "ActionPoint" or costType == "BonusActionPoint") then
            -- skip
        elseif costType == "LongRest" or costType == "ShortRest" then
            if costValue and M.Resources.isSpellOnCooldown(casterUuid, spellName) then
                return false
            end
        elseif costType == "SpellSlot" or costType == "WarlockSpellSlot" then
            local spellLevel = upcastLevel or costValue
            if not hasSpellSlot(casterUuid, costType, spellLevel) then
                debugPrint(costType, "No level", spellLevel, "slot to cast", spellName)
                return false
            end
        else
            local availableResourceValue = M.Osi.GetActionResourceValuePersonal(casterUuid, costType, 0)
            if availableResourceValue ~= nil and availableResourceValue < costValue then
                debugPrint(costType, "Needs", costValue, "to cast", spellName, ";", availableResourceValue, "available")
                return false
            end
        end
    end
    return true
end

local function getPreparedSpell(entity, spellName)
    if entity and entity.SpellBookPrepares and entity.SpellBookPrepares.PreparedSpells then
        for _, preparedSpell in ipairs(entity.SpellBookPrepares.PreparedSpells) do
            if preparedSpell.OriginatorPrototype == spellName then
                return preparedSpell
            end
        end
    end
end

local function deductCastedSpell(uuid, spellName, requestUuid)
    local entity = Ext.Entity.Get(uuid)
    local spell = M.Spells.getSpellByName(spellName)
    if entity and spell then
        for costType, costValue in pairs(spell.costs) do
            -- Game engine handles AP/BA deduction; we handle everything else
            if costType == "ActionPoint" or costType == "BonusActionPoint" then
                -- skip, game deducts these
            elseif costType == "LongRest" or costType == "ShortRest" then
                local preparedSpell = getPreparedSpell(entity, spellName)
                local stats = Ext.Stats.Get(spellName)
                if preparedSpell and costValue and entity.SpellBookCooldowns and entity.SpellBookCooldowns.Cooldowns and stats.Cooldown then
                    debugPrint("deductCastedSpell cooldown for", M.Utils.getDisplayName(uuid), spellName, costType, costValue)
                    entity.SpellBookCooldowns.Cooldowns[#entity.SpellBookCooldowns.Cooldowns + 1] = {
                        Cooldown = -1.0,
                        CooldownType = Constants.COOLDOWN_TYPES[stats.Cooldown],
                        SpellId = {
                            OriginatorPrototype = preparedSpell.OriginatorPrototype,
                            ProgressionSource = preparedSpell.ProgressionSource,
                            Source = preparedSpell.Source,
                            SourceType = preparedSpell.SourceType,
                            Prototype = spellName,
                        },
                        field_29 = 3,
                        field_30 = requestUuid,
                    }
                    entity:Replicate("SpellBookCooldowns")
                end
            elseif costType == "SpellSlot" or costType == "WarlockSpellSlot" then
                if entity.ActionResources and entity.ActionResources.Resources then
                    local spellSlots = entity.ActionResources.Resources[Constants.ACTION_RESOURCES[costType]]
                    if spellSlots then
                        for _, spellSlot in ipairs(spellSlots) do
                            if spellSlot.Level >= costValue and spellSlot.Amount > 0 then
                                spellSlot.Amount = spellSlot.Amount - 1
                                break
                            end
                        end
                    end
                end
            else
                if entity.ActionResources and entity.ActionResources.Resources and Constants.ACTION_RESOURCES[costType] then
                    local resources = entity.ActionResources.Resources[Constants.ACTION_RESOURCES[costType]]
                    if resources then
                        local resource = resources[1]
                        if resource.Amount ~= nil then
                            if resource.Amount >= costValue then
                                resource.Amount = resource.Amount - costValue
                            else
                                resource.Amount = 0
                            end
                        end
                    end
                end
            end
        end
        entity:Replicate("ActionResources")
    end
end

return {
    getActionResource = getActionResource,
    getActionResourceMaxAmount = getActionResourceMaxAmount,
    getActionResourceAmount = getActionResourceAmount,
    getActionResourceInfo = getActionResourceInfo,
    getActionResourceName = getActionResourceName,
    getActionPointsRemaining = getActionPointsRemaining,
    getBonusActionPointsRemaining = getBonusActionPointsRemaining,
    restoreAllActionResources = restoreAllActionResources,
    restoreActionResource = restoreActionResource,
    restoreSpellSlots = restoreSpellSlots,
    decreaseActionResource = decreaseActionResource,
    actionResourcesCallback = actionResourcesCallback,
    pauseActionResourcesRefillTimers = pauseActionResourcesRefillTimers,
    resumeActionResourcesRefillTimers = resumeActionResourcesRefillTimers,
    getPreparedSet = getPreparedSet,
    isSpellPrepared = isSpellPrepared,
    isSpellOnCooldown = isSpellOnCooldown,
    hasEnoughToCastSpell = hasEnoughToCastSpell,
    deductCastedSpell = deductCastedSpell,
}
