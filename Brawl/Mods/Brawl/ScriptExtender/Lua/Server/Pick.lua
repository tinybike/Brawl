local debugPrint = Utils.debugPrint
local debugDump = Utils.debugDump

local function getSpellTypeWeight(spellType)
    if spellType == "Damage" then
        return 7
    elseif spellType == "Healing" then
        return 7
    elseif spellType == "Control" then
        return 3
    elseif spellType == "Buff" then
        return 3
    end
    return 0
end

local function getResistanceWeight(spell, uuid)
    local entity = Ext.Entity.Get(uuid)
    if entity and entity.Resistances and entity.Resistances.Resistances then
        local resistances = entity.Resistances.Resistances
        if spell.damageType ~= "None" and resistances[Constants.DAMAGE_TYPES[spell.damageType]] and resistances[Constants.DAMAGE_TYPES[spell.damageType]][1] then
            local resistance = resistances[Constants.DAMAGE_TYPES[spell.damageType]][1]
            if resistance == "ImmuneToNonMagical" or resistance == "ImmuneToMagical" then
                return -1000
            elseif resistance == "ResistantToNonMagical" or resistance == "ResistantToMagical" then
                return -5
            elseif resistance == "VulnerableToNonMagical" or resistance == "VulnerableToMagical" then
                return 5
            end
        end
    end
    return 0
end

local function getHighestWeightSpell(weightedSpells)
    if next(weightedSpells) == nil then
        return nil
    end
    local maxWeight = nil
    local selectedSpell = nil
    for spellName, weight in pairs(weightedSpells) do
        if (maxWeight == nil) or (weight > maxWeight) then
            maxWeight = weight
            selectedSpell = spellName
        end
    end
    -- debugPrint("selected spell", selectedSpell, maxWeight)
    return selectedSpell
end

-- Weight peaks at healing or damage == needed, overflow discouraged (higher penalty value = steeper dropoff)
local function getHealingOrDamageAmountWeight(averageAmount, amountNeeded, overflowPenalty)
    if not averageAmount or not amountNeeded then
        print("no amount found, what is this?", averageAmount, amountNeeded, overflowPenalty)
        return 0
    end
    if averageAmount <= amountNeeded then
        return averageAmount
    end
    return amountNeeded*math.exp(-overflowPenalty*(averageAmount - amountNeeded)/amountNeeded)
end

local function getSpellWeight(uuid, spellName, spell, distanceToTarget, hasLineOfSight, archetype, spellType, amountNeeded, numExtraAttacks, targetUuid)
    -- Special target radius labels (NB: are there others besides these two?)
    -- Maybe should weight proportional to distance required to get there...?
    local archetypeWeights = Constants.ARCHETYPE_WEIGHTS[archetype]
    local weight = 0
    -- Favor using spells or non-spells?
    if spell.isSpell then
        weight = weight + archetypeWeights.isSpell
    end
    -- If this spell has a damage type, favor vulnerable enemies
    -- (NB: this doesn't account for physical weapon damage, which is attached to the weapon itself -- todo)
    if spell.damageType ~= nil and spell.damageType ~= "None" then
        weight = weight + M.Pick.getResistanceWeight(spell, targetUuid)
    end
    -- Adjust by spell type (damage and healing spells are somewhat favored in general)
    weight = weight + getSpellTypeWeight(spellType)
    -- Adjust by spell level, if we're in hogwild mode
    if State.Settings.HogwildMode then
        weight = weight + spell.level*2
    end
    if spellType == "Damage" then
        if spell.triggersExtraAttack and numExtraAttacks > 0 then
            weight = weight + numExtraAttacks*archetypeWeights.triggersExtraAttack
        end
        if spell.isWeaponOrUnarmedDamage then
            weight = weight + archetypeWeights.weaponOrUnarmedDamage
        end
        if spell.isUnarmedDamage then
            weight = weight + archetypeWeights.unarmedDamage
        end
        local averageDamage = M.Spells.getAverageDamage(spell, uuid)
        local damageWeight = M.Pick.getHealingOrDamageAmountWeight(averageDamage, amountNeeded, Constants.OVERFLOW_DAMAGE_PENALTY)
        debugPrint("amt damage weight", spellName, averageDamage, amountNeeded, damageWeight)
        weight = weight + archetypeWeights.spellDamage*damageWeight
        if spell.isSafeAoE and spell.areaRadius > 1 then
            weight = weight + 3*spell.areaRadius
        end
        if spell.applyStatusOnSuccess then
            weight = weight + archetypeWeights.applyDebuff
        end
    elseif spellType == "Healing" then
        local averageHealing = M.Spells.getAverageHealing(spell, uuid)
        local healingWeight = archetypeWeights.healing*M.Pick.getHealingOrDamageAmountWeight(averageHealing, amountNeeded, Constants.OVERFLOW_HEALING_PENALTY)
        debugPrint("amt healing weight", spellName, averageHealing, amountNeeded, healingWeight)
        if not spell.isSpell then
            healingWeight = healingWeight + archetypeWeights.healing
        end
        weight = weight + healingWeight
    end
    if spell.isGapCloser then
        if distanceToTarget > Constants.GAP_CLOSER_DISTANCE then
            weight = weight + archetypeWeights.gapCloser
        else
            weight = weight - archetypeWeights.gapCloser
        end
    end
    if spell.targetRadius == "MeleeMainWeaponRange" then
        weight = weight + archetypeWeights.meleeWeapon
        if distanceToTarget <= M.Utils.getMeleeWeaponRange(uuid) then
            weight = weight + archetypeWeights.meleeWeaponInRange
        end
    else
        if spell.targetRadius == "RangedMainWeaponRange" then
            weight = weight + archetypeWeights.rangedWeapon
            if distanceToTarget < M.Utils.getRangedWeaponRange(uuid) then
                weight = weight + archetypeWeights.rangedWeaponInRange
            else
                weight = weight + archetypeWeights.rangedWeaponOutOfRange
            end
        -- NB: should the weights be different from ranged and thrown (e.g. tavern brawler spec)? should we do a lookup for throwing range?
        elseif spell.targetRadius == "ThrownObjectRange" then
            weight = weight + archetypeWeights.rangedWeapon
            if distanceToTarget < Constants.THROWN_RANGE_MAX then
                weight = weight + archetypeWeights.rangedWeaponInRange
            else
                weight = weight + archetypeWeights.rangedWeaponOutOfRange
            end
        else
            local targetRadius = tonumber(spell.targetRadius)
            if targetRadius then
                if distanceToTarget <= targetRadius then
                    weight = weight + archetypeWeights.spellInRange
                end
            else
                local range = tonumber(spell.range)
                if range then
                    if distanceToTarget <= range then
                        weight = weight + archetypeWeights.spellInRange
                    end
                else
                    print("Target radius and range didn't convert to number, what is this?")
                    _D(spell)
                end
            end
        end
        -- Disfavor non-seeking ranged abilities unless we have line-of-sight
        if not spell.isAutoPathfinding and not hasLineOfSight then
            weight = weight/2
        end
    end
    -- Randomize weight by +/- 30% to keep it interesting
    weight = math.floor(weight*(0.7 + math.random()*0.6) + 0.5)
    return weight
end

-- NB need to allow healing, buffs, debuffs etc for companions too
local function isCompanionSpellAvailable(uuid, targetUuid, spellName, spell, isSilenced, isConcentrating, distanceToTarget, targetDistanceToParty, allowAoE, bonusActionOnly)
    if spellName == nil or spell == nil then
        return false
    end
    -- Divine Intervention is too disruptive/scarce to spend automatically
    if M.Utils.startsWith(spellName, "Shout_DivineIntervention_") then
        return false
    end
    -- barbarians kept ending their own rage and paying for a new one
    if M.Utils.startsWith(spellName, "Shout_EndRage") then
        return false
    end
    -- If we're silenced, we can't use spells that have a verbal component
    if isSilenced and spell.hasVerbalComponent then
        return false
    end
    -- If we're already concentrating, don't use another concentration spell
    if isConcentrating and spell.isConcentration then
        return false
    end
    -- Exclude AoE and zone-type damage spells for now (even in Hogwild Mode) so the companions don't blow each other up on accident
    if spell.type ~= "Healing" and (spell.areaRadius > 0 or M.Utils.isZoneSpell(spellName)) and not spell.isSafeAoE then
        if not allowAoE and spell.type == "Damage" then
            return false
        end
        if allowAoE and not spell.isEvocation then
            return false
        end
    end
    -- If it's a healing spell, make sure it's a direct heal
    if spell.type == "Healing" and not spell.isDirectHeal then
        return false
    end
    if bonusActionOnly and not spell.isBonusAction then
        return false
    end
    if State.Settings.TurnBasedSwarmMode and spell.outOfCombatOnly then
        return false
    end
    if spell.isSelfOnly and uuid ~= targetUuid then
        return false
    end
    if spell.cantTargetSelf and uuid == targetUuid then
        return false
    end
    -- cheat spells from other mods sit above 9, nothing real does
    if spell.level > 9 then
        return false
    end
    if not State.Settings.HogwildMode then
        -- Make sure we're not exceeding the user's specified AI max spell level
        if spell.level > State.Settings.CompanionAIMaxSpellLevel then
            return false
        end
        -- Make sure we have the resources to actually cast what we want to cast
        if not M.Resources.hasEnoughToCastSpell(uuid, spellName) then
            return false
        end
    end
    -- For defense tactics:
    --  1. Is the target already within range? Then ok to use
    --  2. If the target is out-of-range, can we hit him without moving outside of the perimeter? Then ok to use
    if State.Settings.CompanionTactics == "Defense" then
        local range = M.Utils.convertSpellRangeToNumber(M.Utils.getSpellRange(spellName), uuid)
        if distanceToTarget > range and targetDistanceToParty > (range + State.Settings.DefensiveTacticsMaxDistance) then
            return false
        end
    end
    return true
end

local unusableNpcSpells = {}
for _, spellName in ipairs(Constants.UNUSABLE_NPC_SPELLS) do
    unusableNpcSpells[spellName] = true
end

local function isNpcSpellUsable(spellName)
    return not unusableNpcSpells[spellName]
end

local function isEnemySpellAvailable(uuid, targetUuid, spellName, spell, isSilenced, isConcentrating, bonusActionOnly)
    if spellName == nil or spell == nil then
        return false
    end
    -- would just fail to cast on anyone else
    if spell.isSelfOnly and uuid ~= targetUuid then
        return false
    end
    if spell.cantTargetSelf and uuid == targetUuid then
        return false
    end
    if M.Utils.startsWith(spellName, "Shout_EndRage") then
        return false
    end
    if spell.level > 9 then
        return false
    end
    if isSilenced and spell.hasVerbalComponent then
        return false
    end
    if isConcentrating and spell.isConcentration then
        return false
    end
    if spell.type == "Healing" and not spell.isDirectHeal then
        return false
    end
    if spell.outOfCombatOnly then
        return false
    end
    if bonusActionOnly and not spell.isBonusAction then
        return false
    end
    if State.Settings.TurnBasedSwarmMode or not State.Settings.HogwildMode then
        if not M.Resources.hasEnoughToCastSpell(uuid, spellName) then
            return false
        end
    end
    return true
end

local function checkEntityConditions(uuid, conditions)
    for fn, conditionPair in pairs(conditions) do
        for req, condition in pairs(conditionPair) do
            for _, label in ipairs(condition) do
                local res
                if fn == "IsImmuneToStatus" then
                    res = M.Osi[fn](uuid, label, "")
                elseif fn == "HasActiveStatus" and Utils.startsWith(label, "SG_") then
                    res = M.Osi.HasActiveStatusWithGroup(uuid, label)
                else
                    res = M.Osi[fn](uuid, label)
                end
                if res ~= tonumber(req) then
                    return false
                end
            end
        end
    end
    return true
end

local function checkConditions(uuids, spell)
    if not spell then
        return false
    end
    if not spell.conditions or not next(spell.conditions) then
        return true
    end
    for k, conditions in pairs(spell.conditions) do
        if not checkEntityConditions(uuids[k], conditions) then
            return false
        end
    end
    return true
end

-- What to do?  In all cases, give extra weight to spells that you're already within range for
-- 1. Check if any friendlies are badly wounded and in-range, if so, heal them.
-- 2. Attack an enemy.
-- 2a. If primarily a caster class, favor spell attacks (cantrips).
-- 2b. If primarily a ranged class, favor ranged attacks.
-- 2c. If primarily a healer/melee class, favor melee abilities and attacks.
-- 2d. If primarily a melee (or other) class, favor melee attacks.
-- 3. Status effects/buffs/debuffs (NYI)
-- companion is nil for enemies, or {targetDistanceToParty = ..., allowAoE = ...} for the party.
-- Conditions get checked here too, so whatever comes out on top can actually be cast on this target.
local function getWeightedSpells(brawler, targetUuid, preparedSpells, distanceToTarget, spellTypes, amountNeeded, bonusActionOnly, companion)
    local uuid = brawler.uuid
    local weightedSpells = {}
    local isSilenced = M.Utils.isSilenced(uuid)
    local isConcentrating = M.Utils.isConcentrating(uuid)
    local hasLineOfSight = M.Osi.HasLineOfSight(uuid, targetUuid) == 1
    local uuids = {caster = uuid, target = targetUuid}
    local canceled = brawler.canceledSpells or {}
    local now = Ext.Utils.MonotonicTime()
    for _, preparedSpell in pairs(preparedSpells) do
        local spellName = preparedSpell.OriginatorPrototype
        if not unusableNpcSpells[spellName] and (canceled[spellName] or 0) < now then
            local spell = nil
            for _, spellType in ipairs(spellTypes) do
                spell = State.Session.SpellTable[spellType][spellName]
                if spell ~= nil then
                    break
                end
            end
            local isAvailable
            if companion then
                isAvailable = isCompanionSpellAvailable(uuid, targetUuid, spellName, spell, isSilenced, isConcentrating, distanceToTarget, companion.targetDistanceToParty, companion.allowAoE, bonusActionOnly)
            else
                isAvailable = isEnemySpellAvailable(uuid, targetUuid, spellName, spell, isSilenced, isConcentrating, bonusActionOnly)
            end
            -- offhand attacks fail unless a main hand attack went first this turn
            if isAvailable and not bonusActionOnly and spellName:find("OffhandAttack", 1, true) then
                isAvailable = false
            end
            -- casting at something immune just burns the turn, and it'd get picked again next time
            if isAvailable and uuid ~= targetUuid then
                if spell.type == "Damage" and spell.damageType and spell.damageType ~= "None" and M.Pick.getResistanceWeight(spell, targetUuid) <= -1000 then
                    isAvailable = false
                end
                local status = spell.type == "Control" and (spell.applyStatusOnSuccess or spell.applyStatus)
                if status and M.Osi.IsImmuneToStatus(targetUuid, status, "") == 1 then
                    isAvailable = false
                end
            end
            if isAvailable and checkConditions(uuids, spell) then
                weightedSpells[spellName] = getSpellWeight(uuid, spellName, spell, distanceToTarget, hasLineOfSight, brawler.archetype, spell.type, amountNeeded, brawler.numExtraAttacks, targetUuid)
            end
        end
    end
    return weightedSpells
end

local function decideActionOnTarget(brawler, targetUuid, preparedSpells, distanceToTarget, spellTypes, amountNeeded, bonusActionOnly, companion)
    local weightedSpells = getWeightedSpells(brawler, targetUuid, preparedSpells, distanceToTarget, spellTypes, amountNeeded, bonusActionOnly, companion)
    debugPrint(brawler.displayName, companion and "companion weighted spells" or "enemy weighted spells", brawler.uuid, brawler.archetype, distanceToTarget, amountNeeded, bonusActionOnly)
    debugDump(weightedSpells)
    return getHighestWeightSpell(weightedSpells)
end

local function selectRandomSpell(preparedSpells)
    local numUsableSpells = 0
    local usableSpells = {}
    for _, preparedSpell in pairs(preparedSpells) do
        local spellName = preparedSpell.OriginatorPrototype
        if M.Pick.isNpcSpellUsable(spellName) then
            if State.Session.SpellTable.Damage[spellName] or State.Session.SpellTable.Control[spellName] then
                table.insert(usableSpells, spellName)
                numUsableSpells = numUsableSpells + 1
            end
        end
    end
    local actionToTake
    if numUsableSpells > 1 then
        actionToTake = usableSpells[math.random(1, numUsableSpells)]
    elseif numUsableSpells == 1 then
        actionToTake = usableSpells[1]
    end
    return actionToTake
end

-- Balanced and Defense only differ in who the anchor is (closest player vs your own character)
local TacticWeights = {
    Offense = {distance = 2, hidden = 1.4, healerOnFriendly = 0.6, hostileForNonHealer = 0.4},
    Balanced = {distance = 3, hidden = 1.8, healerOnFriendly = 0.4, hostileForNonHealer = 0.6, anchored = true},
}
TacticWeights.Defense = TacticWeights.Balanced

local function getWeightedTarget(tactic, distanceToTarget, targetHp, targetHpPct, canSeeTarget, isHealer, isHostile, isMelee, hasPathToTarget, targetUuid, anchorCharacterUuid)
    if not isHostile and targetHpPct == 100.0 then
        return nil
    end
    local weights = TacticWeights[tactic] or TacticWeights.Balanced
    if weights.anchored then
        if not anchorCharacterUuid then
            debugPrint("(" .. tostring(tactic) .. ") Anchor character not found, reverting to Offense weighting")
            weights = TacticWeights.Offense
        else
            -- Only include potential targets that are within X meters of the anchor
            local targetDistanceToAnchor = M.Osi.GetDistanceTo(targetUuid, anchorCharacterUuid)
            if targetDistanceToAnchor == nil or targetDistanceToAnchor >= State.Settings.DefensiveTacticsMaxDistance then
                return nil
            end
        end
    end
    local weightedTarget = weights.distance*distanceToTarget + 0.25*targetHp
    if not canSeeTarget then
        weightedTarget = weightedTarget*weights.hidden
    end
    if isHealer and not isHostile then
        weightedTarget = weightedTarget*weights.healerOnFriendly
    elseif not isHealer and isHostile then
        weightedTarget = weightedTarget*weights.hostileForNonHealer
    end
    if isMelee and not hasPathToTarget then
        weightedTarget = weightedTarget*3
    end
    return weightedTarget
end

local function whoNeedsHealing(uuid)
    local minTargetHpPct = 100.0
    local friendlyTargetUuid = nil
    for targetUuid, target in pairs(M.Roster.getBrawlers()) do
        if M.Osi.IsAlly(uuid, targetUuid) == 1 then
            local targetHpPct = M.Osi.GetHitpointsPercentage(targetUuid)
            if targetHpPct ~= nil and targetHpPct > 0 and targetHpPct < minTargetHpPct then
                minTargetHpPct = targetHpPct
                friendlyTargetUuid = targetUuid
            end
        end
    end
    return friendlyTargetUuid
end

-- same check the heal pick runs later, otherwise a companion walks up to a hurt ally and then has nothing to cast
local function hasHealFor(brawler, targetUuid, preparedSpells, distanceToTarget, bonusActionOnly)
    if M.Osi.GetHitpointsPercentage(targetUuid) >= 100 then
        return false
    end
    local companion = nil
    if M.Osi.IsPlayer(brawler.uuid) == 1 then
        companion = {targetDistanceToParty = 0, allowAoE = true}
    end
    local missingHp = M.Osi.GetMaxHitpoints(targetUuid) - M.Osi.GetHitpoints(targetUuid)
    return next(getWeightedSpells(brawler, targetUuid, preparedSpells, distanceToTarget, {"Healing"}, missingHp, bonusActionOnly, companion)) ~= nil
end

-- Attacking targets: prioritize close targets with less remaining HP
-- (Lowest weight = most desireable target)
local function getWeightedTargets(brawler, potentialTargets, bonusActionOnly, healingNeeded)
    local weightedTargets = {}
    local uuid = brawler.uuid
    local isHealer = M.Utils.isHealerArchetype(brawler.archetype)
    local isMelee = nil
    if State.Settings.TurnBasedSwarmMode then
        isMelee = M.Utils.isMeleeArchetype(brawler.archetype)
    end
    local isPlayerOrAlly = M.Utils.isPlayerOrAlly(uuid)
    local tactic = isPlayerOrAlly and State.Settings.CompanionTactics or "Offense"
    local anchorCharacterUuid
    if isPlayerOrAlly then
        if tactic == "Defense" then
            if State.Session.Players and State.Session.Players[uuid] and State.Session.Players[uuid].userId then
                local player = State.getPlayerByUserId(State.Session.Players[uuid].userId)
                if player then
                    anchorCharacterUuid = player.uuid
                end
            end
        elseif tactic == "Balanced" then
            anchorCharacterUuid = M.Osi.GetClosestAlivePlayer(uuid)
        end
        if anchorCharacterUuid == nil and (tactic == "Balanced" or tactic == "Defense") then
            anchorCharacterUuid = M.Osi.GetHostCharacter()
        end
    end
    local entity = Ext.Entity.Get(uuid)
    local preparedSpells = entity and entity.SpellBookPrepares and entity.SpellBookPrepares.PreparedSpells
    local canHealSelf = preparedSpells and M.State.hasDirectHeal(uuid, preparedSpells, false, bonusActionOnly)
    local canHealOthers = preparedSpells and M.State.hasDirectHeal(uuid, preparedSpells, true, bonusActionOnly)
    debugPrint(brawler.displayName, "has direct heal (self/others)?", canHealSelf, canHealOthers)
    -- downed players die in seconds in real time, so enemies only go for them when there's nobody else
    local skipDowned = not State.Settings.TurnBasedSwarmMode and not isPlayerOrAlly
    local downedTargets = {}
    for potentialTargetUuid, _ in pairs(potentialTargets) do
        if not M.Utils.isToT() or (Mods.ToT.PersistentVars.Scenario and potentialTargetUuid ~= Mods.ToT.PersistentVars.Scenario.CombatHelper) then
            debugPrint(brawler.displayName, "checking potential target", M.Utils.getDisplayName(potentialTargetUuid), potentialTargetUuid)
            local weightedTarget
            if (M.Utils.isAliveAndCanFight(potentialTargetUuid) or M.Utils.isDowned(potentialTargetUuid)) and (healingNeeded or M.Osi.IsAlly(uuid, potentialTargetUuid) == 0) then
                if uuid == potentialTargetUuid then
                    if canHealSelf and hasHealFor(brawler, uuid, preparedSpells, 0, bonusActionOnly) then
                        local targetHp = M.Osi.GetHitpoints(potentialTargetUuid)
                        local targetHpPct = M.Osi.GetHitpointsPercentage(potentialTargetUuid)
                        weightedTarget = getWeightedTarget(tactic, 0, targetHp, targetHpPct, true, isHealer, false, nil, nil, potentialTargetUuid, anchorCharacterUuid)
                    end
                else
                    local distanceToTarget = M.Osi.GetDistanceTo(uuid, potentialTargetUuid)
                    local canSeeTarget = M.Osi.CanSee(uuid, potentialTargetUuid) == 1
                    debugPrint(brawler.displayName, "distanceToTarget", distanceToTarget, canSeeTarget, State.Session.ActiveCombatGroups[brawler.combatGroupId], State.Session.IsAttackingOrBeingAttackedByPlayer[potentialTargetUuid], isHealer, isMelee)
                    local ableToTarget = true
                    local isHostile = M.Utils.isHostileTarget(uuid, potentialTargetUuid)
                    if not State.Settings.TurnBasedSwarmMode and (distanceToTarget > Constants.MAX_ENGAGEMENT_RANGE or (isHostile and not canSeeTarget)) then
                        ableToTarget = false
                    end
                    debugPrint(isHostile, ableToTarget, State.Session.ActiveCombatGroups[brawler.combatGroupId], State.Session.IsAttackingOrBeingAttackedByPlayer[potentialTargetUuid])
                    -- someone in camp or another area can still be in the same combat, nobody gets there from here
                    local tooFar = distanceToTarget > M.Movement.MAX_CHASE_DISTANCE
                    if not tooFar and (M.Utils.isToT() or ableToTarget or State.Session.ActiveCombatGroups[brawler.combatGroupId]) then
                        -- heals only open up friendly targets, never hostiles that failed the validity check
                        local canTarget
                        if isHostile then
                            canTarget = M.Utils.isValidHostileTarget(uuid, potentialTargetUuid)
                        else
                            canTarget = canHealOthers and M.Osi.IsAlly(uuid, potentialTargetUuid) == 1
                                and hasHealFor(brawler, potentialTargetUuid, preparedSpells, distanceToTarget, bonusActionOnly)
                        end
                        if canTarget then
                            local hasPathToTarget = nil
                            if isMelee and isHostile then
                                hasPathToTarget = M.Movement.findPathToTargetUuid(uuid, potentialTargetUuid)
                            end
                            debugPrint(brawler.displayName, "Is Hostile Target, Is Melee, has path to target?", isHostile, isMelee, hasPathToTarget, isPlayerOrAlly)
                            local targetHp = M.Osi.GetHitpoints(potentialTargetUuid)
                            local targetHpPct = M.Osi.GetHitpointsPercentage(potentialTargetUuid)
                            weightedTarget = getWeightedTarget(tactic, distanceToTarget, targetHp, targetHpPct, canSeeTarget, isHealer, isHostile, isMelee, hasPathToTarget, potentialTargetUuid, anchorCharacterUuid)
                            if not isPlayerOrAlly and brawler.combatGroupId ~= nil then
                                State.Session.ActiveCombatGroups[brawler.combatGroupId] = true
                            end
                            debugPrint(brawler.displayName, "weighted target", M.Utils.getDisplayName(potentialTargetUuid), weightedTarget)
                            if State.Settings.TurnBasedSwarmMode and weightedTarget ~= nil then
                                if M.Utils.isConcentrating(potentialTargetUuid) then
                                    weightedTarget = weightedTarget / Constants.AI_TARGET_CONCENTRATION_WEIGHT_FACTOR
                                end
                                if M.Osi.IsTagged(potentialTargetUuid, Constants.AI_UNPREFERRED_TARGET) == 1 then
                                    weightedTarget = weightedTarget * Constants.AI_UNPREFERRED_TARGET_WEIGHT_MULTIPLIER
                                end
                                if M.Osi.IsTagged(potentialTargetUuid, Constants.AI_PREFERRED_TARGET) == 1 then
                                    weightedTarget = weightedTarget * Constants.AI_PREFERRED_TARGET_WEIGHT_MULTIPLIER
                                end
                            end
                        end
                    end
                end
            end
            if weightedTarget ~= nil then
                weightedTargets[potentialTargetUuid] = weightedTarget
                if skipDowned and M.Utils.isDowned(potentialTargetUuid) then
                    downedTargets[potentialTargetUuid] = true
                end
            end
        end
    end
    if next(downedTargets) then
        for targetUuid, _ in pairs(weightedTargets) do
            if not downedTargets[targetUuid] then
                for downedUuid, _ in pairs(downedTargets) do
                    weightedTargets[downedUuid] = nil
                end
                break
            end
        end
    end
    debugDump(weightedTargets)
    return weightedTargets
end

local function decideOnTarget(weightedTargets)
    local targetUuid = nil
    local minWeight = nil
    if next(weightedTargets) ~= nil then
        for potentialTargetUuid, targetWeight in pairs(weightedTargets) do
            if minWeight == nil or targetWeight < minWeight then
                minWeight = targetWeight
                targetUuid = potentialTargetUuid
            end
        end
        if targetUuid then
            return targetUuid
        end
    end
    return nil
end

local function shouldRage(uuid, rage)
    -- out of charges it kept trying to rage and never got to attacking
    return rage and (State.Settings.HogwildMode or M.Resources.hasEnoughToCastSpell(uuid, rage))
        and checkConditions({caster = uuid, target = uuid}, M.Spells.getSpellByName(rage))
end

local function shouldUseAuras(uuid, auras)
    if auras and next(auras) then
        for _, aura in ipairs(auras) do
            if M.Pick.checkConditions({caster = uuid, target = uuid}, M.Spells.getSpellByName(aura)) then
                return true
            end
        end
    end
    return false
end

return {
    getResistanceWeight = getResistanceWeight,
    getHealingOrDamageAmountWeight = getHealingOrDamageAmountWeight,
    getSpellWeight = getSpellWeight,
    isNpcSpellUsable = isNpcSpellUsable,
    isCompanionSpellAvailable = isCompanionSpellAvailable,
    isEnemySpellAvailable = isEnemySpellAvailable,
    checkConditions = checkConditions,
    selectRandomSpell = selectRandomSpell,
    decideActionOnTarget = decideActionOnTarget,
    getWeightedTarget = getWeightedTarget,
    whoNeedsHealing = whoNeedsHealing,
    getWeightedTargets = getWeightedTargets,
    decideOnTarget = decideOnTarget,
    shouldRage = shouldRage,
    shouldUseAuras = shouldUseAuras,
}
