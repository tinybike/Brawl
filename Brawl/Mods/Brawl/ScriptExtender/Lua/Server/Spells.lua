local debugPrint = Utils.debugPrint
local debugDump = Utils.debugDump

local function buildTagNameToUuid()
    State.Session.TagNameToUuid = {}
    for _, uuid in ipairs(Ext.StaticData.GetAll("Tag")) do
        State.Session.TagNameToUuid[Ext.StaticData.Get(uuid, "Tag").Name] = uuid
    end
end

local function hasCondition(conditionString, condition)
    local parts = {}
    -- some mods end a condition with ";", Self(); is still Self()
    for part in conditionString:gsub(";", " "):gmatch("%S+") do
        table.insert(parts, part)
    end
    for i, p in ipairs(parts) do
        if p == condition then
            if i == 1 or parts[i - 1] ~= "not" then
                return true
            end
        end
    end
    return false
end

local function hasConditionList(conditionString, condition)
    local yesList = {}
    local noList = {}
    local normalized = conditionString:gsub("%s*and%s*", "|"):gsub("[ \t;]+$", "")
    local terms = {}
    local i = 1
    while i <= #normalized do
        local j = normalized:find("|", i, true)
        if not j then
            local term = normalized:sub(i)
            if term ~= "" then
                table.insert(terms, term)
            end
            break
        end
        local term = normalized:sub(i, j - 1)
        if term ~= "" then
            table.insert(terms, term)
        end
        i = j + 1
    end
    local magic = "[%%%.%^%$%(%)%[%]%*%+%-%?]"
    local escaped = condition:gsub(magic, "%%%1")
    local yesPattern = "^%s*" .. escaped .. "%s*%(%s*'([^']*)'%s*%)%s*$"
    local noPattern = "^%s*not%s+" .. escaped .. "%s*%(%s*'([^']*)'%s*%)%s*$"
    for _, term in ipairs(terms) do
        local label = term:match(noPattern)
        if label then
            table.insert(noList, (escaped == "Tagged") and State.Session.TagNameToUuid[label] or label)
        else
            label = term:match(yesPattern)
            if label then
                table.insert(yesList, (escaped == "Tagged") and State.Session.TagNameToUuid[label] or label)
            end
        end
    end
    if not next(yesList) and not next(noList) then
        return nil
    end
    return {["1"] = next(yesList) and yesList or nil, ["0"] = next(noList) and noList or nil}
end

local function isSafeAoESpell(spellName)
    for _, safeAoESpell in ipairs(Constants.SAFE_AOE_SPELLS) do
        if spellName == safeAoESpell then
            return true
        end
    end
    return false
end

local function hasStringInSpellRoll(spell, target)
    if spell and spell.SpellRoll and spell.SpellRoll.Default then
        return string.find(spell.SpellRoll.Default, target, 1, true) ~= nil
    end
    return false
end

local function spellId(spell, spellName)
    return spell.Name == spellName
end

local function extraAttackSpellCheck(spell)
    return hasStringInSpellRoll(spell, "WeaponAttack") or hasStringInSpellRoll(spell, "UnarmedAttack") or hasStringInSpellRoll(spell, "ThrowAttack") or spellId(spell, "Target_CommandersStrike") or spellId(spell, "Target_Bufotoxin_Frog_Summon") or spellId(spell, "Projectile_ArrowOfSmokepowder")
end

local function isCooldown(cost)
    for _, cooldown in ipairs(Constants.COOLDOWNS) do
        if cost == cooldown then
            return true
        end
    end
    return false
end

local function parseSpellCosts(spell, costType)
    local costs = M.Utils.split(spell[costType], ";")
    local spellCosts = {
        ShortRest = spell.Cooldown == "OncePerShortRest" or spell.Cooldown == "OncePerShortRestPerItem",
        LongRest = spell.Cooldown == "OncePerRest" or spell.Cooldown == "OncePerRestPerItem",
        Combat = spell.Cooldown == "OncePerCombat",
    }
    -- local hitCost = nil -- divine smite only..?
    for _, cost in ipairs(costs) do
        local costTable = M.Utils.split(cost, ":")
        local costLabel = costTable[1]:match("^%s*(.-)%s*$")
        local costAmount = tonumber(costTable[#costTable])
        if costLabel == "SpellSlotsGroup" then
            -- e.g. SpellSlotsGroup:1:1:2
            -- NB: what are the first two numbers?
            spellCosts.SpellSlot = costAmount
        else
            spellCosts[costLabel] = costAmount
        end
    end
    -- costs[spell.Cooldown] = true
    return spellCosts
end

local function hasUseCosts(spell, targetCost)
    if spell and spell.UseCosts then
        local costs = parseSpellCosts(spell, "UseCosts")
        if costs then
            for cost, _ in pairs(costs) do
                if cost == targetCost then
                    return true
                end
            end
        end
    end
    return false
end

local function extraAttackCheck(spell)
    return extraAttackSpellCheck(spell) and hasUseCosts(spell, "ActionPoint")
end

local function isSpellOfType(spell, spellType)
    if not spell then
        return false
    end
    local isOfType = spell.VerbalIntent == spellType
    if not isOfType and spellType == "Damage" then
        if spell.SpellSuccess then
            for j, spellSuccess in ipairs(spell.SpellSuccess) do
                if spellSuccess.Functors then
                    for i, functor in ipairs(spellSuccess.Functors) do
                        if functor.TypeId == "DealDamage" then
                            isOfType = true
                            break
                        end
                    end
                end
            end
        end
    end
    return isOfType
end

local function getSpellTypeByName(name)
    local spellStats = Ext.Stats.Get(name)
    if spellStats then
        local spellType = spellStats.VerbalIntent
        if spellType == "None" and isSpellOfType(spellStats, "Damage") then
            spellType = "Damage"
        end
        return spellType
    end
end

local function isWeaponOrUnarmed(value)
    local keywords = {
        "MainMeleeWeapon",
        "MainMeleeWeaponDamageType",
        "OffhandMeleeWeapon",
        "OffhandMeleeWeaponDamageType",
        "MainRangedWeapon",
        "MainRangedWeaponDamageType",
        "OffhandRangedWeapon",
        "OffhandRangedWeaponDamageType",
        "UnarmedDamage",
        "MartialArtsUnarmedDamage",
    }
    for _, marker in ipairs(keywords) do
        if value:find(marker) then
            return true
        end
    end
    return false
end

-- Damage/heal formulas get compiled once and evaluated per caster, since they depend on the caster's level and
-- ability mods. Anything we don't know (weapon damage...) counts as 0.
local casterVars = {}
local levelMaps

-- LevelMapValue(SneakAttack) and the like, the average at the caster's level
local function levelMapValue(name)
    if not levelMaps then
        levelMaps = {}
        for _, id in ipairs(Ext.StaticData.GetAll("LevelMap")) do
            local map = Ext.StaticData.Get(id, "LevelMap")
            if map then
                levelMaps[tostring(map.Name)] = map
            end
        end
    end
    local map = levelMaps[name]
    if not map then
        return 0
    end
    local ok, value = pcall(function ()
        local values = map.LevelMaps
        local entry = values[math.max(1, math.min(casterVars.Level or 1, #values))]
        if type(entry) == "number" then
            return entry
        end
        local sides = tonumber(tostring(entry.DiceValue):match("%d+"))
        return entry.AmountOfDices*(sides + 1)/2
    end)
    return ok and tonumber(value) or tonumber(map.FallbackValue) or 0
end

local formulaEnv = setmetatable({max = math.max, min = math.min, LMV = levelMapValue}, {__index = function (_, k)
    return casterVars[k] or 0
end})
local compiledFormulas = {}

local function substituteCantripDice(str)
    return (str:gsub("LevelMapValue%(D(%d+)Cantrip%)", function (sides)
        return "CantripDice*" .. tostring((tonumber(sides) + 1)/2)
    end))
end

-- Returns a number, or {fn = compiled formula, dice = average of just the dice as a fallback}
local function compileFormula(expr)
    expr = tostring(expr)
    if compiledFormulas[expr] then
        return compiledFormulas[expr]
    end
    local dice = 0
    local str = substituteCantripDice(expr)
        :gsub("LevelMapValue%(([%w_]+)%)", 'LMV("%1")')
        :gsub("ClassLevel%(%w*%)", "Level")
        :gsub("ClassLevel", "Level")
        :gsub("CharacterLevel", "Level")
        :gsub("(%d+)d(%d+)", function (numDice, numSides)
            local mean = tonumber(numDice)*(tonumber(numSides) + 1)/2
            dice = dice + mean
            return "(" .. tostring(mean) .. ")"
        end)
    local formula = dice
    -- SE has its own load() with a different signature, so the env goes in as an argument instead
    local fn = load("local _ENV = ...; return " .. str)
    if fn then
        if str:find("%a") then
            formula = {fn = fn, dice = dice}
        else
            local ok, result = pcall(fn, formulaEnv)
            if ok and type(result) == "number" then
                formula = result
            end
        end
    end
    compiledFormulas[expr] = formula
    return formula
end

local function parseTooltipDamage(damageString)
    damageString = substituteCantripDice(damageString)
    local isWeaponOrUnarmedDamage = false
    local formulas = {}
    -- balanced, LevelMapValue(X) has brackets of its own
    for rawArg in damageString:gmatch("DealDamage(%b())") do
        local damageValue = rawArg:sub(2, -2):match("([^,]+)")
        if damageValue then
            if isWeaponOrUnarmed(damageValue) then
                isWeaponOrUnarmedDamage = true
            end
            table.insert(formulas, compileFormula(damageValue))
        end
    end
    return isWeaponOrUnarmedDamage, formulas
end

local function checkForUnarmedDamage(spell)
    if spell and spell.SpellSuccess then
        for j, spellSuccess in ipairs(spell.SpellSuccess) do
            if spellSuccess.Functors then
                for i, functor in ipairs(spellSuccess.Functors) do
                    if functor.TypeId == "DealDamage" and functor.WeaponType == "UnarmedDamage" then
                        return true
                    end
                end
            end
        end
    end
    return false
end

local function checkForConcentration(spellFlags)
    if not spellFlags or spellFlags == "" then
        return false
    end
    for _, flag in ipairs(spellFlags) do
        if flag == "IsConcentration" then
            return true
        end
    end
    return false
end

local function checkForApplyStatus(spell, applyStatusType)
    if spell and spell[applyStatusType] then
        for j, spellSuccess in ipairs(spell[applyStatusType]) do
            if spellSuccess.Functors then
                for i, functor in ipairs(spellSuccess.Functors) do
                    if functor.TypeId == "ApplyStatus" and functor.StatusId then
                        return functor.StatusId
                    end
                end
            end
        end
    end
    return false
end

-- NB: some weird stuff gets picked up by this, probably need a finer-grained classification
-- (for example Teleportation_Revivify_Deva, Target_TAD_TransfuseHealth, Target_Regenerate all have RegainHitPoints functors -- what other examples are there...?)
local function checkForDirectHeal(spell)
    if spell and spell.SpellProperties then
        local spellName = spell.Name
        if spellName == "Teleportation_Revivify_Deva" or spellName == "Target_TAD_TransfuseHealth" or string.find(spellName, "Target_Regenerate", 1, true) == 1 then
            return false
        end
        local spellProperties = spell.SpellProperties
        if spellProperties then
            for _, spellProperty in ipairs(spellProperties) do
                local functors = spellProperty.Functors
                if functors then
                    for _, functor in ipairs(functors) do
                        if functor.TypeId == "RegainHitPoints" then
                            return true, compileFormula(functor.HitPoints.Code)
                        end
                    end
                end
            end
        end
    end
    return false, nil
end

local function isAutoPathfinding(spell)
    if spell and spell.Trajectories then
        local trajectories = M.Utils.split(spell.Trajectories, ",")
        for _, trajectory in ipairs(trajectories) do
            if trajectory == Constants.MAGIC_MISSILE_PATHFIND_UUID then
                return true
            end
        end
    end
    return false
end

local function parseRequirementString(str)
    if str ~= "" then
        local reqs = {
            IsTagged = hasConditionList(str, "Tagged"),
            HasActiveStatus = hasConditionList(str, "HasStatus"),
            HasPassive = hasConditionList(str, "HasPassive"),
            IsImmuneToStatus = hasConditionList(str, "IsImmuneToStatus"),
        }
        return next(reqs) ~= nil and reqs or nil
    end
end

local function isSingleSelect(spellName)
    local stats = Ext.Stats.Get(spellName)
    if stats and stats.SpellFlags then
        for _, flag in ipairs(stats.SpellFlags) do
            if flag == "IgnorePreviouslyPickedEntities" then
                return true
            end
        end
    end
    return false
end

local function isShout(spellName)
    return Utils.startsWith(spellName, "Shout_")
end

local function getSpellInfo(spellName, spell)
    local outOfCombatOnly = false
    for _, req in ipairs(spell.Requirements) do
        if req.Requirement == "Combat" and req.Not == true then
            outOfCombatOnly = true
        end
    end
    local hasVerbalComponent = false
    for _, flag in ipairs(spell.SpellFlags) do
        if flag == "HasVerbalComponent" then
            hasVerbalComponent = true
        end
    end
    local isWeaponOrUnarmedDamage, damage = parseTooltipDamage(spell.TooltipDamageList)
    local costs = parseSpellCosts(spell, "UseCosts")
    local hitCosts = parseSpellCosts(spell, "HitCosts")
    for hitCost, hitCostAmount in pairs(hitCosts) do
        if hitCost == "LongRest" or hitCost == "ShortRest" then
            costs[hitCost] = costs[hitCost] or hitCostAmount
        else
            -- Exclude weird edge cases, e.g. Projectile_EnsnaringStrike_4, Projectile_Smite_Banishing_7, etc.
            if hitCostAmount and costs[hitCost] then
                return nil
            end
            costs[hitCost] = hitCostAmount
        end
    end
    local directHeal, healing = checkForDirectHeal(spell)
    local spellInfo = {
        level = spell.Level,
        areaRadius = tonumber(spell.AreaRadius) or 0,
        damageType = spell.DamageType,
        isGapCloser = spell.SpellType == "Rush",
        isSpell = spell.SpellSchool ~= "None",
        isEvocation = spell.SpellSchool == "Evocation",
        targetRadius = spell.TargetRadius,
        range = spell.Range,
        costs = costs,
        amountOfTargets = spell.AmountOfTargets ~= "" and tonumber(spell.AmountOfTargets) or nil,
        hasVerbalComponent = hasVerbalComponent,
        damage = damage,
        healing = healing,
        isWeaponOrUnarmedDamage = isWeaponOrUnarmedDamage,
        isUnarmedDamage = checkForUnarmedDamage(spell),
        triggersExtraAttack = extraAttackCheck(spell),
        isDirectHeal = directHeal,
        isBonusAction = costs.BonusActionPoint ~= nil and costs.ActionPoint == nil,
        isReaction = costs.ReactionActionPoint ~= nil,
        isSafeAoE = isSafeAoESpell(spellName),
        applyStatusOnSuccess = checkForApplyStatus(spell, "SpellSuccess"),
        applyStatus = checkForApplyStatus(spell, "SpellProperties"),
        isConcentration = checkForConcentration(spell.SpellFlags),
        isSelfOnly = hasCondition(spell.TargetConditions, "Self()"),
        -- projectiles can't be aimed at yourself, the game answers InvalidTarget
        cantTargetSelf = Utils.isProjectileSpell(spellName) or spell.TargetConditions:find("not%s+Self%(%)") ~= nil,
        isCharacterOnly = hasCondition(spell.TargetConditions, "Character()"),
        conditions = {
            caster = parseRequirementString(spell.RequirementConditions),
            target = parseRequirementString(spell.TargetConditions),
        },
        outOfCombatOnly = outOfCombatOnly,
        isAutoPathfinding = isAutoPathfinding(spell),
    }
    return spellInfo
end

local function deepEqual(a, b)
    if type(a) ~= type(b) then
        return false
    end
    if type(a) ~= "table" then
        return a == b
    end
    for k, v in pairs(a) do
        if not deepEqual(v, b[k]) then
            return false
        end
    end
    for k in pairs(b) do
        if a[k] == nil then
            return false
        end
    end
    return true
end

local function removeDuplicates(list)
    local unique = {}
    for _, item in ipairs(list) do
        local isDuplicate = false
        for _, u in ipairs(unique) do
            if deepEqual(item, u) then
                isDuplicate = true
                break
            end
        end
        if not isDuplicate then
            table.insert(unique, item)
        end
    end
    return unique
end

local tickingWithSource = {}

local function buildSpellTable()
    buildTagNameToUuid()
    tickingWithSource = {}
    local spellTable = {}
    local spellTableByName = {}
    local seen = {}
    local skipped = {}
    for _, spellType in ipairs(Constants.ALL_SPELL_TYPES) do
        spellTable[spellType] = {}
    end
    local function addSpell(spellName, spell)
        if seen[spellName] then
            return
        end
        seen[spellName] = true
        spell = spell or Ext.Stats.Get(spellName)
        if not spell then
            return
        end
        -- a spell can be its VerbalIntent type and also Damage if it deals any
        local types = {}
        if spellTable[spell.VerbalIntent] then
            table.insert(types, spell.VerbalIntent)
        end
        if spell.VerbalIntent ~= "Damage" and isSpellOfType(spell, "Damage") then
            table.insert(types, "Damage")
        end
        if not types[1] then
            return
        end
        -- other mods' spells can have data we don't expect, skip those instead of losing the whole table
        local ok, info = pcall(getSpellInfo, spellName, spell)
        if not ok then
            skipped[#skipped + 1] = spellName
            return
        end
        if not info then
            return
        end
        for _, spellType in ipairs(types) do
            local entry = {}
            for k, v in pairs(info) do
                entry[k] = v
            end
            entry.type = spellType
            spellTable[spellType][spellName] = entry
        end
        -- by name, go with what the game says the spell is for
        spellTableByName[spellName] = spellTable[types[1]][spellName]
    end
    for _, spellName in ipairs(Ext.Stats.GetStats("SpellData")) do
        local spell = Ext.Stats.Get(spellName)
        if spell and spell.ContainerSpells and spell.ContainerSpells ~= "" then
            for _, containerSpellName in ipairs(M.Utils.split(spell.ContainerSpells, ";")) do
                addSpell(containerSpellName)
            end
        else
            addSpell(spellName, spell)
        end
    end
    if skipped[1] then
        print(string.format("[Brawl] skipped %d spells it couldn't read, e.g. %s", #skipped, table.concat(skipped, ", ", 1, math.min(5, #skipped))))
    end
    State.Session.SpellTable = spellTable
    State.Session.SpellTableByName = spellTableByName
end

local function getCasterVars(uuid)
    local level = M.Osi.GetLevel(uuid) or 1
    local vars = {
        Level = level,
        CantripDice = level >= 10 and 3 or (level >= 5 and 2 or 1),
    }
    local entity = Ext.Entity.Get(uuid)
    local stats = entity and entity.Stats
    if stats and stats.AbilityModifiers then
        for ability, index in pairs(Constants.ABILITIES) do
            vars[ability .. "Modifier"] = stats.AbilityModifiers[index] or 0
        end
        vars.ProficiencyBonus = stats.ProficiencyBonus
        -- close enough, casters almost always have their casting stat highest
        vars.SpellCastingAbilityModifier = math.max(vars.IntelligenceModifier, vars.WisdomModifier, vars.CharismaModifier)
        vars.UnarmedMeleeAbilityModifier = math.max(vars.StrengthModifier, vars.DexterityModifier)
    end
    return vars
end

local function evalFormula(formula)
    if type(formula) == "number" then
        return formula
    end
    -- pcall since it's whatever the stat files had in them
    local ok, result = pcall(formula.fn, formulaEnv)
    if ok and type(result) == "number" then
        return result
    end
    return formula.dice
end

local function getAverageDamage(spell, uuid)
    casterVars = M.Spells.getCasterVars(uuid)
    local total = 0
    for _, formula in ipairs(spell.damage) do
        total = total + evalFormula(formula)
    end
    return total
end

local function getAverageHealing(spell, uuid)
    if spell.healing then
        casterVars = M.Spells.getCasterVars(uuid)
        return evalFormula(spell.healing)
    end
end

-- Engine doesn't fire TurnStarted on enemies in RT mode, so any status whose tick-source is an enemy never ticks down.
-- Compensate by directly decrementing CurrentLifeTime on each such status once per RT round.
-- (Thank you Focus!)
local function tickStatusDurations()
    for uuid, _ in pairs(M.Roster.getBrawlers()) do
        if not M.Utils.isCombatHelper(uuid) then
            local entity = Ext.Entity.Get(uuid)
            local statusManager = entity and entity.ServerCharacter and entity.ServerCharacter.StatusManager
            if statusManager and statusManager.Statuses then
                for _, status in ipairs(statusManager.Statuses) do
                    if status.CurrentLifeTime and status.CurrentLifeTime > 0 then
                        local hasTickingWithSource = tickingWithSource[status.StatusId]
                        if hasTickingWithSource == nil then
                            hasTickingWithSource = false
                            local stat = Ext.Stats.Get(status.StatusId)
                            if stat and stat.StatusPropertyFlags then
                                for _, flag in ipairs(stat.StatusPropertyFlags) do
                                    if flag == "TickingWithSource" then
                                        hasTickingWithSource = true
                                    elseif flag == "FreezeDuration" then
                                        -- mods use these as counters, the game never ticks them either
                                        hasTickingWithSource = "frozen"
                                        break
                                    end
                                end
                            end
                            tickingWithSource[status.StatusId] = hasTickingWithSource
                        end
                        -- Tick-source is the caster if TWS, otherwise the target.  Engine ticks iff the tick-source is a player.
                        local tickSourceIsPlayer
                        if hasTickingWithSource then
                            tickSourceIsPlayer = status.CauseGUID and M.Osi.IsPartyMember(status.CauseGUID, 1) == 1
                        else
                            tickSourceIsPlayer = M.Osi.IsPartyMember(uuid, 1) == 1
                        end
                        if not tickSourceIsPlayer and hasTickingWithSource ~= "frozen" then
                            local newLifeTime = status.CurrentLifeTime - 6.0
                            if newLifeTime <= 0 then
                                -- Manually remove statuses that we're mutating here
                                Osi.RemoveStatus(uuid, status.StatusId)
                            else
                                status.CurrentLifeTime = newLifeTime
                                status.RequestClientSync = true
                            end
                        end
                    end
                end
            end
        end
    end
end

local function resetSpellData()
    local modVars = Ext.Vars.GetModVariables(ModuleUUID)
    if modVars and modVars.SpellRequirements then
        local spellReqs = modVars.SpellRequirements
        for spellName, req in pairs(spellReqs) do
            local spell = Ext.Stats.Get(spellName)
            if spell then
                local requirements = spell.Requirements
                table.insert(requirements, {Requirement = req.Requirement, Param = req.Param, Not = req.Not})
                spell.Requirements = requirements
                spell:Sync()
            end
        end
        modVars.SpellRequirements = nil
    end
end

local function getAuras(entityUuid)
    local auras = {}
    if entityUuid then
        local entity = Ext.Entity.Get(entityUuid)
        if entity and entity.SpellBookPrepares and entity.SpellBookPrepares.PreparedSpells then
            local preparedSpells = entity.SpellBookPrepares.PreparedSpells
            for _, preparedSpell in ipairs(preparedSpells) do
                local spellName = preparedSpell.OriginatorPrototype
                if Utils.startsWith(spellName, "Shout_AuraOf_") then
                    local stats = Ext.Stats.Get(spellName)
                    local spell = M.Spells.getSpellByName(spellName)
                    if spell and stats.UseCosts == "" and spell.applyStatus and spell.applyStatus ~= "AI_HELPER_BUFF" then
                        table.insert(auras, spellName)
                    end
                end
            end
        end
    end
    return auras
end

local function getRageAbility(entityUuid)
    if entityUuid then
        local entity = Ext.Entity.Get(entityUuid)
        if entity and entity.SpellBookPrepares and entity.SpellBookPrepares.PreparedSpells then
            local preparedSpells = entity.SpellBookPrepares.PreparedSpells
            for _, rageAbility in ipairs(Constants.RAGE_ABILITIES) do
                for _, preparedSpell in ipairs(preparedSpells) do
                    local spellName = preparedSpell.OriginatorPrototype
                    if spellName and Utils.startsWith(spellName, rageAbility) then
                        return spellName
                    end
                end
            end
        end
    end
end

local function getSpellByName(name)
    if name then
        return State.Session.SpellTableByName[name]
    end
end

return {
    isSingleSelect = isSingleSelect,
    isShout = isShout,
    isCooldown = isCooldown,
    buildSpellTable = buildSpellTable,
    resetSpellData = resetSpellData,
    tickStatusDurations = tickStatusDurations,
    getAuras = getAuras,
    getRageAbility = getRageAbility,
    getSpellByName = getSpellByName,
    getCasterVars = getCasterVars,
    getAverageDamage = getAverageDamage,
    getAverageHealing = getAverageHealing,
}
