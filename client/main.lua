local dui = require 'client.modules.dui'
local store = require 'client.modules.store'
local config = require 'client.modules.config'
local utils = require 'client.modules.utils'
local animation = require 'client.modules.animation'
local los = require 'client.modules.los'
local indicator = require 'client.modules.indicator'

config.maxInteractDistanceSq = config.maxInteractDistance * config.maxInteractDistance

---@type boolean
local drawLoopRunning = false

local GetEntityCoords = GetEntityCoords
local DrawSprite = DrawSprite
local GetScreenCoordFromWorldCoord = GetScreenCoordFromWorldCoord
local GetActualScreenResolution = GetActualScreenResolution
local getNearbyObjects = lib.getNearbyObjects
local getNearbyPlayers = lib.getNearbyPlayers
local getNearbyVehicles = lib.getNearbyVehicles
local getNearbyPeds = lib.getNearbyPeds
local GetOffsetFromEntityInWorldCoords = GetOffsetFromEntityInWorldCoords
local GetEntityBoneIndexByName = GetEntityBoneIndexByName
local GetEntityBonePosition_2 = GetEntityBonePosition_2
local GetModelDimensions = GetModelDimensions
local NetworkGetEntityIsNetworked = NetworkGetEntityIsNetworked
local NetworkGetNetworkIdFromEntity = NetworkGetNetworkIdFromEntity
local GetEntityModel = GetEntityModel

local runtimeTxds = {}

local function loadSprite(sprite)
    if not sprite then return end

    if sprite.file then
        local txd = runtimeTxds[sprite.dict]
        if not txd then
            txd = CreateRuntimeTxd(sprite.dict)
            runtimeTxds[sprite.dict] = txd
        end
        CreateRuntimeTextureFromImage(txd, sprite.txt, sprite.file)
        return
    end

    if sprite.dict then
        lib.requestStreamedTextureDict(sprite.dict)
    end
end

if config.CenterDot and config.CenterDot.enabled ~= false then
    loadSprite(config.CenterDot)
end

RegisterNUICallback('startHoldAnim', function(data, cb)
    local option = store.current.options?[data[1]]?[data[2]]

    cb('ok')

    if not option or not option.anim then
        return
    end

    animation.playAnim(option.anim, option.prop)
end)

RegisterNUICallback('endHoldAnim', function(data, cb)
    animation.stopAnim()
    cb('ok')
end)

local pressed = false
lib.addKeybind({
    name = 'interact_action',
    description = locale('interact'),
    defaultKey = config.defaultInteractKey or 'E',
    onPressed = function(self)
        if GetGameTimer() > store.cooldownEndTime then
            if not next(store.current) then return end
            pressed = true
            dui.sendMessage("interact")
        end
    end,
    onReleased = function(self)
        if not pressed then return end
        pressed = false
        dui.sendMessage("release")
    end,
})

dui.syncInteractKey()
SetTimeout(500, dui.syncInteractKey)

CreateThread(function()
    local wasPaused = false

    while true do
        local paused = IsPauseMenuActive()
        if wasPaused and not paused then
            dui.syncInteractKey()
        end
        wasPaused = paused
        Wait(400)
    end
end)


local hidePerKeybind = config.showKeyBindBehavior == "hold"
if config.useShowKeyBind then
    lib.addKeybind({
        name = 'sleepless_interact:toggle',
        description = 'show interactions',
        defaultKey = config.defaultShowKeyBind,
        onPressed = function(self)
            if config.showKeyBindBehavior == "toggle" then
                hidePerKeybind = not hidePerKeybind

                if hidePerKeybind then
                    table.wipe(store.nearby)
                    lib.notify({
                        title = locale('interact'),
                        description = locale('interact_disabled'),
                        type = 'warning'
                    })
                else
                    lib.notify({
                        title = locale('interact'),
                        description = locale('interact_enabled'),
                        type = 'success'
                    })
                end
            else
                hidePerKeybind = false
            end
        end,
        onReleased = function(self)
            if config.showKeyBindBehavior == "toggle" then return end
            hidePerKeybind = true
        end
    })
end

local modelCache, netIdCache = {}, {}

local canInteractCache = {}
local canInteractPending = {}

---@param option InteractOption
---@param entity number
---@param distance number
---@param coords vector3
---@return boolean|nil
local function getCanInteractCached(option, entity, distance, coords)
    local cacheKey = tostring(option) .. ':' .. tostring(entity or 0)
    local cached = canInteractCache[cacheKey]

    if not canInteractPending[cacheKey] then
        canInteractPending[cacheKey] = true
        CreateThread(function()
            local success, resp = pcall(option.canInteract, entity, distance, coords, option.name)
            canInteractCache[cacheKey] = {
                result = success and resp or false
            }
            canInteractPending[cacheKey] = nil
        end)
    end

    return cached and cached.result or false
end

local MOVE_EPSILON_SQ = 0.0001
local SCAN_RADIUS_PADDING = 4.0

local function mapHasKeys(t)
    return t and next(t) ~= nil
end

---@param a table<string, InteractOption[]>|nil
---@param b table<string, InteractOption[]>|nil
---@return boolean
local function validOptionsChanged(a, b)
    if a == b then return false end
    if not a or not b then return true end

    local aCount = 0
    for category, opts in pairs(a) do
        aCount = aCount + 1
        local other = b[category]
        if not other or #other ~= #opts then return true end
        for i = 1, #opts do
            if opts[i] ~= other[i] then return true end
        end
    end

    local bCount = 0
    for _ in pairs(b) do
        bCount = bCount + 1
    end

    return aCount ~= bCount
end

---@param option InteractOption
---@return boolean
local function optionRequiresLookAt(option)
    if option.requireLookAt ~= nil then
        return option.requireLookAt == true
    end

    return config.requireLookAt ~= false
end

---@param validOpts table<string, InteractOption[]>|nil
---@return table<string, InteractOption[]>|nil
local function filterProximityOptions(validOpts)
    if not validOpts then return nil end

    local filtered = {}
    local total = 0

    for category, opts in pairs(validOpts) do
        local kept = {}

        for i = 1, #opts do
            local option = opts[i]
            if not optionRequiresLookAt(option) then
                kept[#kept + 1] = option
                total = total + 1
            end
        end

        if #kept > 0 then
            filtered[category] = kept
        end
    end

    if total == 0 then return nil end

    return filtered
end

---@param globalType string
---@param hasUntyped boolean
---@param hasNetEntities boolean
---@return boolean
local function needsEntityPool(globalType, hasUntyped, hasNetEntities)
    if store[globalType] and #store[globalType] > 0 then return true end
    if mapHasKeys(store.bones[globalType]) then return true end
    if mapHasKeys(store.offsets[globalType]) then return true end
    if globalType == 'players' then
        return hasNetEntities
    end
    return hasUntyped
end

local function cachedEntityInfo(entity)
    if modelCache[entity] then
        return modelCache[entity], netIdCache[entity]
    end

    local model = GetEntityModel(entity)
    local netId = NetworkGetEntityIsNetworked(entity) and NetworkGetNetworkIdFromEntity(entity) or nil
    modelCache[entity] = model
    netIdCache[entity] = netId
    return model, netId
end

local hideWhenEmptyKey = {
    global = {
        peds = 'globalPeds',
        vehicles = 'globalVehicles',
        objects = 'globalObjects',
        players = 'globalPlayers',
    },
    model = 'models',
    entity = 'entities',
    localEntity = 'localEntities',
    coords = 'coords',
}

---@param options table<string, InteractOption[]>
---@param globalType? string
---@return boolean
local function shouldHideWhenEmpty(options, globalType)
    local cfg = config.hideWhenEmpty

    for category, _options in pairs(options) do
        local typeDefault = false
        if cfg then
            local key = category == 'global' and hideWhenEmptyKey.global[globalType] or hideWhenEmptyKey[category]
            typeDefault = key and cfg[key] == true
        end

        for i = 1, #_options do
            local hide = _options[i].hideWhenEmpty
            if hide == nil then
                hide = typeDefault
            end
            if not hide then
                return false
            end
        end
    end

    return true
end

---@param options InteractOption[]
---@param entity number
---@param distance number
---@param coords vector3
---@param globalType? string
---@return nil | table<string, InteractOption[]>, number | nil, boolean | nil
local function filterValidOptions(options, entity, distance, coords, globalType)
    if not options then return nil end
    local validOptions = {}
    local totalValid = 0

    for category, _options in pairs(options) do
        local validCategoryOptions = {}

        for i = 1, #_options do
            local option = _options[i]
            local hide = false

            if not hide and not option.allowInVehicle and cache.vehicle then
                hide = true
            end


            if not hide then hide = distance > (option.distanceSq or 4.0) end

            if not hide and option.groups then hide = not utils.hasPlayerGotGroup(option.groups) end

            if not hide and option.items then hide = not utils.hasPlayerGotItems(option.items, option.anyItem) end

            if not hide and option.canInteract then
                local result = getCanInteractCached(option, entity, distance, coords)
                hide = not result
            end

            if not hide then
                validCategoryOptions[#validCategoryOptions + 1] = option
                totalValid = totalValid + 1
            end
        end

        if #validCategoryOptions > 0 then
            validOptions[category] = validCategoryOptions
        end
    end

    local hideCompletely = totalValid == 0 and shouldHideWhenEmpty(options, globalType)

    if totalValid == 0 then
        return nil, nil, hideCompletely
    end

    return validOptions, totalValid, hideCompletely
end

---@param entity number
---@param globalType string
---@param model number
---@param netId? number
---@return InteractOption[] | nil
local function getOptionsForEntity(entity, globalType, model, netId)
    if not entity then return nil end

    if IsPedAPlayer(entity) then
        return {
            global = store.players,
        }
    end

    local options = {
        global = (store[globalType] ~= nil and #store[globalType] > 0 and store[globalType]) or nil,
        model = (store.models[model] ~= nil and #store.models[model] > 0 and store.models[model]) or nil,
        entity = (netId and store.entities[netId] ~= nil and #store.entities[netId] > 0 and store.entities[netId]) or nil,
        localEntity = (store.localEntities[entity] ~= nil and #store.localEntities[entity] > 0 and store.localEntities[entity]) or
            nil,
    }

    return next(options) and options or nil
end

---@param entity number
---@param globalType string
---@param model number
---@param netId? number
---@return boolean
local function hasStoredBones(entity, globalType, model, netId)
    local bones = store.bones
    if bones[globalType] and next(bones[globalType]) then return true end
    if model and bones.models and bones.models[model] and next(bones.models[model]) then return true end
    if netId then
        return bones.entities and bones.entities[netId] and next(bones.entities[netId]) ~= nil
    end
    return bones.localEntities and bones.localEntities[entity] and next(bones.localEntities[entity]) ~= nil
end

---@param entity number
---@param globalType string
---@param model number
---@param netId? number
---@return boolean
local function hasStoredOffsets(entity, globalType, model, netId)
    local offsets = store.offsets
    if offsets[globalType] and next(offsets[globalType]) then return true end
    if model and offsets.models and offsets.models[model] and next(offsets.models[model]) then return true end
    if netId then
        return offsets.entities and offsets.entities[netId] and next(offsets.entities[netId]) ~= nil
    end
    return offsets.localEntities and offsets.localEntities[entity] and next(offsets.localEntities[entity]) ~= nil
end

---@param entity number
---@param globalType string
---@param model number
---@param netId? number
---@return table<string, InteractOption[]> | nil
local function getBoneOptionsForEntity(entity, globalType, model, netId)
    if not entity then return nil end
    local boneOptions = {}
    local hasOptions = false

    if store.bones[globalType] then
        for boneId, options in pairs(store.bones[globalType]) do
            if #options > 0 then
                boneOptions[boneId] = boneOptions[boneId] or {}
                boneOptions[boneId].global = options
                hasOptions = true
            end
        end
    end

    if store.bones.models and store.bones.models[model] then
        for boneId, options in pairs(store.bones.models[model]) do
            if #options > 0 then
                boneOptions[boneId] = boneOptions[boneId] or {}
                boneOptions[boneId].model = options
                hasOptions = true
            end
        end
    end

    if netId and store.bones.entities and store.bones.entities[netId] then
        for boneId, options in pairs(store.bones.entities[netId]) do
            if #options > 0 then
                boneOptions[boneId] = boneOptions[boneId] or {}
                boneOptions[boneId].entity = options
                hasOptions = true
            end
        end
    end

    if not netId and store.bones.localEntities and store.bones.localEntities[entity] then
        for boneId, options in pairs(store.bones.localEntities[entity]) do
            if #options > 0 then
                boneOptions[boneId] = boneOptions[boneId] or {}
                boneOptions[boneId].localEntity = options
                hasOptions = true
            end
        end
    end

    return hasOptions and boneOptions or nil
end

---@param entity number
---@param globalType string
---@param model number
---@param netId? number
---@return table<string, InteractOption[]> | nil
local function getOffsetOptionsForEntity(entity, globalType, model, netId)
    if not entity then return nil end
    local offsetOptions = {}
    local hasOptions = false

    if store.offsets[globalType] then
        for offsetStr, options in pairs(store.offsets[globalType]) do
            if #options > 0 then
                offsetOptions[offsetStr] = offsetOptions[offsetStr] or {}
                offsetOptions[offsetStr].global = options
                hasOptions = true
            end
        end
    end

    if store.offsets.models and store.offsets.models[model] then
        for offsetStr, options in pairs(store.offsets.models[model]) do
            if #options > 0 then
                offsetOptions[offsetStr] = offsetOptions[offsetStr] or {}
                offsetOptions[offsetStr].model = options
                hasOptions = true
            end
        end
    end

    if netId and store.offsets.entities and store.offsets.entities[netId] then
        for offsetStr, options in pairs(store.offsets.entities[netId]) do
            if #options > 0 then
                offsetOptions[offsetStr] = offsetOptions[offsetStr] or {}
                offsetOptions[offsetStr].entity = options
                hasOptions = true
            end
        end
    end

    if not netId and store.offsets.localEntities and store.offsets.localEntities[entity] then
        for offsetStr, options in pairs(store.offsets.localEntities[entity]) do
            if #options > 0 then
                offsetOptions[offsetStr] = offsetOptions[offsetStr] or {}
                offsetOptions[offsetStr].localEntity = options
                hasOptions = true
            end
        end
    end

    return hasOptions and offsetOptions or nil
end

---@param coords vector3
---@param aspectRatio number
---@return NearbyItem[]
local function checkNearbyEntities(coords, aspectRatio)
    table.wipe(modelCache)
    table.wipe(netIdCache)

    local valid = {}
    local num = 0
    local scanRadius = config.maxInteractDistance + SCAN_RADIUS_PADDING

    local function processEntities(entities, globalType)
        local dimCache = {}

        for i = 1, #entities do
            local ent = entities[i]
            local entity = ent.object or ent.ped or ent.vehicle
            if entity and entity ~= 0 then
                local model, netId = cachedEntityInfo(entity)
                local options = getOptionsForEntity(entity, globalType, model, netId)
                local boneOptions = hasStoredBones(entity, globalType, model, netId) and
                getBoneOptionsForEntity(entity, globalType, model, netId) or nil
                local offsetOptions = hasStoredOffsets(entity, globalType, model, netId) and
                getOffsetOptionsForEntity(entity, globalType, model, netId) or nil

                if options or boneOptions or offsetOptions then
                    local entCoords = GetEntityCoords(entity)

                    if options then
                        num = num + 1
                        valid[num] = {
                            entity = entity,
                            atm = los.isAtmModel(model),
                            coords = entCoords,
                            currentDistance = utils.getDistanceSquared(coords, entCoords),
                            currentScreenDistance = utils.getScreenDistanceSquared(entCoords, aspectRatio),
                            options = options,
                            globalType = globalType,
                        }
                    end

                    if boneOptions then
                        for boneId, _options in pairs(boneOptions) do
                            local boneIndex = GetEntityBoneIndexByName(entity, boneId)
                            if boneIndex ~= -1 then
                                local boneCoords = GetEntityBonePosition_2(entity, boneIndex)
                                num = num + 1
                                valid[num] = {
                                    entity = entity,
                                    atm = los.isAtmModel(model),
                                    bone = boneId,
                                    boneIndex = boneIndex,
                                    coords = boneCoords,
                                    currentDistance = utils.getDistanceSquared(coords, boneCoords),
                                    currentScreenDistance = utils.getScreenDistanceSquared(boneCoords, aspectRatio),
                                    options = _options,
                                    globalType = globalType,
                                }
                            end
                        end
                    end

                    if offsetOptions then
                        for offsetStr, _options in pairs(offsetOptions) do
                            local x, y, z, offsetType = utils.getCoordsAndTypeFromOffsetId(offsetStr)
                            if x and y and z and offsetType then
                                local offset = vec3(tonumber(x), tonumber(y), tonumber(z))
                                if offsetType == "offset" then
                                    local dims = dimCache[model]
                                    if not dims then
                                        local min, max = GetModelDimensions(model)
                                        dims = { min, max }
                                        dimCache[model] = dims
                                    end
                                    offset = (dims[2] - dims[1]) * offset + dims[1]
                                end
                                local worldPos = GetOffsetFromEntityInWorldCoords(entity, offset.x, offset.y, offset.z)
                                num = num + 1
                                valid[num] = {
                                    entity = entity,
                                    atm = los.isAtmModel(model),
                                    offset = offsetStr,
                                    localOffset = offset,
                                    coords = worldPos,
                                    currentDistance = utils.getDistanceSquared(coords, worldPos),
                                    currentScreenDistance = utils.getScreenDistanceSquared(worldPos, aspectRatio),
                                    options = _options,
                                    globalType = globalType,
                                }
                            end
                        end
                    end
                end
            end
        end
    end

    local hasModels = mapHasKeys(store.models) or mapHasKeys(store.bones.models) or mapHasKeys(store.offsets.models)
    local hasEntities = mapHasKeys(store.entities) or mapHasKeys(store.bones.entities) or
    mapHasKeys(store.offsets.entities)
    local hasLocalEntities = mapHasKeys(store.localEntities) or mapHasKeys(store.bones.localEntities) or
    mapHasKeys(store.offsets.localEntities)
    local hasUntyped = hasModels or hasEntities or hasLocalEntities
    local hasNetEntities = hasEntities or hasLocalEntities

    if needsEntityPool('objects', hasUntyped, hasNetEntities) then
        processEntities(getNearbyObjects(coords, scanRadius), 'objects')
    end
    if needsEntityPool('vehicles', hasUntyped, hasNetEntities) then
        processEntities(getNearbyVehicles(coords, scanRadius, true), 'vehicles')
    end
    if needsEntityPool('players', hasUntyped, hasNetEntities) then
        processEntities(getNearbyPlayers(coords, scanRadius, false), 'players')
    end
    if needsEntityPool('peds', hasUntyped, hasNetEntities) then
        processEntities(getNearbyPeds(coords, scanRadius), 'peds')
    end

    return valid
end

---@param coords vector3
---@param update NearbyItem[]
---@param aspectRatio number
---@return NearbyItem[]
local function checkNearbyCoords(coords, update, aspectRatio)
    for id, _coords in pairs(store.coordIds) do
        local distSq = utils.getDistanceSquared(coords, _coords)
        if distSq < config.maxInteractDistanceSq then
            update[#update + 1] = {
                coords = _coords,
                currentDistance = distSq,
                currentScreenDistance = utils.getScreenDistanceSquared(_coords, aspectRatio),
                coordId = id,
                options = { coords = store.coords[id] }
            }
        end
    end
    return update
end


local function shouldHideInteract()
    if IsNuiFocused() or store.hideInteract or (lib and lib.progressActive()) or hidePerKeybind or LocalPlayer.state.invOpen then
        return true
    end
    return false
end

local activeOptions = {}

local FADE_OUT_MS = 240
local INDICATOR_FADE_IN_MS = 200
local INDICATOR_FADE_OUT_MS = 160
local INDICATOR_ALPHA = 220
local promptVisible = false
local hideUntil = 0
local lastDrawCoords

local function easeOutCubic(t)
    local u = 1.0 - t
    return 1.0 - u * u * u
end

local function drawSpriteAtCoords(coords, dict, txt, width, height, rot, r, g, b, a, resX, resY, anchorX, anchorY)
    local ok, sx, sy = GetScreenCoordFromWorldCoord(coords.x, coords.y, coords.z)
    if not ok then return end
    sx = sx + width * (0.5 - (anchorX or 0.5))
    sy = sy + height * (0.5 - (anchorY or 0.5))
    DrawSprite(
        dict,
        txt,
        (math.floor(sx * resX) + 0.5) / resX,
        (math.floor(sy * resY) + 0.5) / resY,
        width,
        height,
        rot,
        r,
        g,
        b,
        a
    )
end

local function drawPromptAtCoords(coords, width, height, resX, resY)
    drawSpriteAtCoords(
        coords,
        dui.instance.dictName,
        dui.instance.txtName,
        width,
        height,
        0.0,
        255,
        255,
        255,
        255,
        resX,
        resY,
        dui.anchorX,
        dui.anchorY
    )
end

local function sampleIndicatorAlpha(st, now)
    local dur = st.to >= st.from and INDICATOR_FADE_IN_MS or INDICATOR_FADE_OUT_MS
    local t = dur > 0 and (now - st.start) / dur or 1.0
    if t >= 1.0 then return st.to end
    if t <= 0.0 then return st.from end
    return st.from + (st.to - st.from) * easeOutCubic(t)
end

local function setIndicatorTarget(st, now, target)
    local cur = sampleIndicatorAlpha(st, now)
    if st.to == target then return cur end
    st.from = cur
    st.to = target
    st.start = now
    return cur
end

local DrawLine = DrawLine
local DrawMarker = DrawMarker

local function drawDebugText(coords, text)
    SetDrawOrigin(coords.x, coords.y, coords.z + 0.15, 0)
    SetTextScale(0.28, 0.28)
    SetTextFont(4)
    SetTextColour(255, 255, 255, 230)
    SetTextOutline()
    SetTextCentre(true)
    BeginTextCommandDisplayText('STRING')
    AddTextComponentSubstringPlayerName(text)
    EndTextCommandDisplayText(0.0, 0.0)
    ClearDrawOrigin()
end

local function drawInteractDebug(entries, count)
    for i = 1, count do
        local data = entries[i]
        if not data then goto continue end
        local coords = data.coords
        local dbg = data.item and data.item.debugLos

        if coords then
            DrawMarker(28, coords.x, coords.y, coords.z, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.05, 0.05, 0.05, 255, 210, 40,
                180, false, false, 2, false, nil, nil, false)
        end

        if dbg and dbg.origin and dbg.target then
            local r, g, b = 220, 50, 50
            if dbg.clear then
                r, g, b = 50, 200, 80
            end

            DrawLine(dbg.origin.x, dbg.origin.y, dbg.origin.z, dbg.target.x, dbg.target.y, dbg.target.z, r, g, b, 220)
            DrawMarker(28, dbg.target.x, dbg.target.y, dbg.target.z, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.07, 0.07, 0.07, 70,
                150, 255, 200, false, false, 2, false, nil, nil, false)

            if not dbg.clear and dbg.hit then
                DrawLine(dbg.origin.x, dbg.origin.y, dbg.origin.z, dbg.hit.x, dbg.hit.y, dbg.hit.z, 255, 40, 40, 255)
                DrawMarker(28, dbg.hit.x, dbg.hit.y, dbg.hit.z, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.045, 0.045, 0.045, 255,
                    30, 30, 220, false, false, 2, false, nil, nil, false)
            end

            local label = 'LOS clear'
            if not dbg.clear then
                if dbg.reason == 'native' and dbg.gap then
                    local kind = dbg.hitEntity == 0 and 'world' or ('ent %s'):format(dbg.hitEntity)
                    label = ('native %s %.2fm'):format(kind, dbg.gap)
                elseif dbg.reason == 'shell' and dbg.gap then
                    label = ('shell %.2fm'):format(dbg.gap)
                elseif dbg.reason == 'wall' then
                    label = 'inner wall'
                else
                    label = 'LOS blocked'
                end
            end
            drawDebugText(dbg.target, label)
        end
        ::continue::
    end
end

local function setPromptVisible(show)
    if show then
        if promptVisible then return end
        promptVisible = true
        hideUntil = 0
        dui.sendMessage('visible', true)
        return
    end

    if not promptVisible then return end
    promptVisible = false
    hideUntil = GetGameTimer() + FADE_OUT_MS
    dui.sendMessage('visible', false)
end

local function drawLoop()
    if drawLoopRunning then return end
    drawLoopRunning = true

    local centerDot = config.CenterDot
    if centerDot and centerDot.enabled ~= false and not centerDot.file then
        lib.requestStreamedTextureDict(centerDot.dict)
    end

    local lastClosestItem, lastValidOptions = nil, nil
    local nearbyData = {}
    local playerCoords
    local aspectRatio = GetAspectRatio(true)
    local screenW, screenH = GetActualScreenResolution()
    local indicatorFade = {}
    local maxDistSq = config.maxInteractDistanceSq
    local maxIndicators = config.maxIndicators or 8

    local entityStartCoords = {}
    local movingEntity = {}

    CreateThread(function()
        while drawLoopRunning do
            if shouldHideInteract() then
                table.wipe(store.nearby)
                break
            end

            playerCoords = GetEntityCoords(cache.ped)
            aspectRatio = GetAspectRatio(true)
            screenW, screenH = GetActualScreenResolution()
            local losOrigin = vec3(playerCoords.x, playerCoords.y, playerCoords.z + 0.6)
            nearbyData = {}
            for i = 1, #store.nearby do
                local item = store.nearby[i]

                local coords = utils.getDrawCoordsForInteract(item)

                if coords then
                    if item.entity then
                        local start = entityStartCoords[item.entity]
                        if not start then
                            entityStartCoords[item.entity] = coords
                        elseif not movingEntity[item.entity] then
                            local dx = coords.x - start.x
                            local dy = coords.y - start.y
                            local dz = coords.z - start.z
                            if dx * dx + dy * dy + dz * dz > MOVE_EPSILON_SQ then
                                movingEntity[item.entity] = true
                            end
                        end
                    end

                    local distanceSq = utils.getDistanceSquared(playerCoords, coords)
                    local screenDistSq = utils.getScreenDistanceSquared(coords, aspectRatio)
                    item.currentScreenDistance = screenDistSq

                    local validOpts, validCount, hideCompletely
                    if distanceSq > maxDistSq or screenDistSq == math.huge then
                        hideCompletely = true
                    elseif not los.hasClear(item, coords, losOrigin) then
                        hideCompletely = true
                    else
                        validOpts, validCount, hideCompletely = filterValidOptions(item.options, item.entity, distanceSq,
                            coords, item.globalType)
                    end

                    nearbyData[i] = {
                        item = item,
                        coords = coords,
                        hideCompletely = hideCompletely,
                        distance = distanceSq,
                        validOpts = validOpts,
                        validCount = validCount
                    }
                end
            end
            table.sort(store.nearby, function(a, b)
                return a.currentScreenDistance < b.currentScreenDistance
            end)
            Wait(150)
        end
    end)

    local lookRadius = config.lookRadius or 0.08
    local lookRadiusSq = lookRadius * lookRadius

    while #store.nearby > 0 or GetGameTimer() < hideUntil or promptVisible or next(indicatorFade) do
        Wait(0)
        local foundValid = false
        local inRange = false
        local indicatorsDrawn = 0
        local now = GetGameTimer()
        local seenIndicators = {}
        local indicatorNear = config.indicatorScale or 0.02
        local indicatorFar = indicatorNear * 0.72
        local maxDist = config.maxInteractDistance

        local function drawIndicator(st)
            if not indicator.active then return end
            local alpha = sampleIndicatorAlpha(st, now)
            if alpha <= 0.01 then return end
            local a = math.floor(INDICATOR_ALPHA * alpha + 0.5)
            drawSpriteAtCoords(
                st.coords,
                indicator.dict,
                indicator.txt,
                st.scale,
                st.scale * aspectRatio,
                0.0,
                255,
                255,
                255,
                a,
                screenW,
                screenH
            )
        end

        local frameItems = {}
        local frameCount = 0
        local aimedData, aimedCoords
        local nearData, nearOpts, nearCoords

        for i = 1, #store.nearby do
            local data = nearbyData[i]

            if data and data.coords and not data.hideCompletely then
                local item = data.item
                local coords = (item.entity and not movingEntity[item.entity] and data.coords) or
                    utils.getDrawCoordsForInteract(item)
                local screenDistSq = utils.getScreenDistanceSquared(coords, aspectRatio)

                frameCount = frameCount + 1
                frameItems[frameCount] = {
                    data = data,
                    item = item,
                    coords = coords,
                    screenDistSq = screenDistSq,
                }

                if data.validOpts and data.validCount > 0 and screenDistSq < math.huge then
                    inRange = true
                    if screenDistSq <= lookRadiusSq then
                        if not aimedData then
                            aimedData = data
                            aimedCoords = coords
                        end
                    elseif not aimedData and not nearData then
                        local opts = filterProximityOptions(data.validOpts)
                        if opts then
                            nearData = data
                            nearOpts = opts
                            nearCoords = coords
                        end
                    end
                end
            end
        end

        local promptData = aimedData or nearData
        local promptOpts = aimedData and aimedData.validOpts or nearOpts
        local promptCoords = aimedData and aimedCoords or nearCoords

        if promptData and promptOpts then
            foundValid = true
            local item = promptData.item
            local newClosestId = item.bone or item.offset or item.entity or item.coordId

            if lastClosestItem ~= newClosestId or validOptionsChanged(promptOpts, lastValidOptions) then
                local newOptions = {}
                local resetIndex = lastClosestItem ~= newClosestId

                dui.sendMessage('setOptions', { options = promptOpts, resetIndex = resetIndex })

                for _, opts in pairs(promptOpts) do
                    for j = 1, #opts do
                        local opt = opts[j]
                        newOptions[opt] = true
                        if not activeOptions[opt] then
                            activeOptions[opt] = true
                            local resp = (opt.onActive or opt.whileActive) and utils.getResponse(opt)

                            if opt.onActive then
                                pcall(opt.onActive, resp)
                            end

                            if opt.whileActive then
                                CreateThread(function()
                                    while activeOptions[opt] do
                                        pcall(opt.whileActive, resp)
                                        Wait(0)
                                    end
                                end)
                            end
                        end
                    end
                end

                if lastValidOptions then
                    for _, opts in pairs(lastValidOptions) do
                        for j = 1, #opts do
                            local opt = opts[j]

                            if opt.onInactive and not newOptions[opt] and activeOptions[opt] then
                                pcall(opt.onInactive, utils.getResponse(opt))
                                activeOptions[opt] = nil
                            end
                        end
                    end
                end
            end

            lastClosestItem = newClosestId
            lastValidOptions = promptOpts

            store.current = {
                options = promptOpts,
                entity = item.entity,
                distance = promptData.distance,
                coords = promptCoords,
                index = 1,
            }

            lastDrawCoords = promptCoords
            setPromptVisible(true)
            local duiScale = config.duiScale or 0.12
            local drawH = duiScale
            local drawW = duiScale * ((dui.width or 1) / (dui.height or 1)) * (screenH / screenW)
            drawPromptAtCoords(promptCoords, drawW, drawH, screenW, screenH)
        end

        for i = 1, frameCount do
            local entry = frameItems[i]
            local data = entry.data

            if data ~= promptData and indicator.active and indicatorsDrawn < maxIndicators and data.distance < maxDistSq and entry.screenDistSq < math.huge then
                indicatorsDrawn = indicatorsDrawn + 1
                local distT = maxDist > 0 and math.min(math.sqrt(data.distance) / maxDist, 1.0) or 0.0
                local scale = indicatorNear + (indicatorFar - indicatorNear) * distT
                local item = entry.item
                local id = item.bone or item.offset or item.entity or item.coordId
                seenIndicators[id] = true
                local st = indicatorFade[id]
                if not st then
                    st = { from = 0.0, to = 1.0, start = now, coords = entry.coords, scale = scale }
                    indicatorFade[id] = st
                else
                    setIndicatorTarget(st, now, 1.0)
                    st.coords = entry.coords
                    st.scale = scale
                end
                drawIndicator(st)
            end
        end

        for id, st in pairs(indicatorFade) do
            if not seenIndicators[id] then
                setIndicatorTarget(st, now, 0.0)
                if sampleIndicatorAlpha(st, now) <= 0.01 then
                    indicatorFade[id] = nil
                else
                    drawIndicator(st)
                end
            end
        end

        if config.debug then
            drawInteractDebug(nearbyData, #store.nearby)
        end

        if inRange then
            local dot = config.CenterDot
            if dot and dot.enabled ~= false then
                local color = dot.color or { 255, 255, 255, 255 }
                local scale = dot.scale or 0.003
                DrawSprite(dot.dict, dot.txt, dot.x or 0.5, dot.y or 0.5, scale, scale * aspectRatio, 0.0, color[1],
                    color[2], color[3], color[4] or 255)
            end
        end

        if not foundValid then
            setPromptVisible(false)
            if lastDrawCoords and GetGameTimer() < hideUntil then
                local duiScale = config.duiScale or 0.12
                local drawH = duiScale
                local drawW = duiScale * ((dui.width or 1) / (dui.height or 1)) * (screenH / screenW)
                drawPromptAtCoords(lastDrawCoords, drawW, drawH, screenW, screenH)
            end

            if next(store.current) then
                for _, opts in pairs(store.current.options) do
                    for j = 1, #opts do
                        local opt = opts[j]

                        if opt.onInactive and activeOptions[opt] then
                            pcall(opt.onInactive, utils.getResponse(opt))
                            activeOptions[opt] = nil
                        end
                    end
                end
                store.current = {}
                lastClosestItem = nil
            end
        end
    end

    if centerDot and centerDot.enabled ~= false and not centerDot.file then
        SetStreamedTextureDictAsNoLongerNeeded(centerDot.dict)
    end

    drawLoopRunning = false
end

RegisterCommand('interact_debug', function()
    config.debug = not config.debug
    lib.notify({
        title = 'sleepless_interact',
        description = config.debug and 'Debug on. /interact_los prints debugLos' or 'Debug off',
        type = 'inform',
    })
end, false)

RegisterCommand('interact_los', function()
    if not config.debug then
        lib.notify({
            title = 'sleepless_interact',
            description = 'Turn debug on with /interact_debug',
            type = 'inform',
        })
        return
    end

    los.dump(store.nearby)
    lib.notify({
        title = 'sleepless_interact',
        description = 'debugLos printed to F8',
        type = 'inform',
    })
end, false)

local function BuilderLoop()
    while true do
        if shouldHideInteract() then
            table.wipe(store.nearby)
        else
            local coords = GetEntityCoords(cache.ped)
            local aspectRatio = GetAspectRatio(true)
            local update = checkNearbyEntities(coords, aspectRatio)
            update = checkNearbyCoords(coords, update, aspectRatio)

            store.nearby = update

            table.sort(store.nearby, function(a, b)
                return a.currentScreenDistance < b.currentScreenDistance
            end)

            if #store.nearby > 0 and not drawLoopRunning then
                CreateThread(drawLoop)
            end
        end
        Wait(1000)
    end
end

RegisterNUICallback('select', function(data, cb)
    local currentTime = GetGameTimer()
    if store.current.options and currentTime > (store.cooldownEndTime or 0) then
        local option = store.current.options?[data[1]]?[data[2]]
        if option and los.hasClear({ entity = store.current.entity, coordId = store.current.coordsId }, store.current.coords) then
            if optionRequiresLookAt(option) then
                local coords = store.current.coords
                local lookRadius = config.lookRadius or 0.08
                if not coords or utils.getScreenDistanceSquared(coords) > lookRadius * lookRadius then
                    cb(1)
                    return
                end
            end

            if option.canInteract then
                local success, resp = pcall(option.canInteract, store.current.entity, store.current.distance,
                    store.current.coords, option.name)
                if not success or not resp then
                    cb(1)
                    return
                end
            end

            if option.onSelect then
                option.onSelect(option.qtarget and store.current.entity or utils.getResponse(option))
            elseif option.export then
                exports[option.resource][option.export](nil, utils.getResponse(option))
            elseif option.event then
                TriggerEvent(option.event, utils.getResponse(option))
            elseif option.serverEvent then
                TriggerServerEvent(option.serverEvent, utils.getResponse(option, true))
            elseif option.command then
                ExecuteCommand(option.command)
            end

            local cooldown = option.cooldown or 1500
            store.cooldownEndTime = currentTime + cooldown
            if cooldown > 0 then
                dui.sendMessage('setCooldown', true)
                Wait(cooldown)
                dui.sendMessage('setCooldown', false)
            end
        end
    end
    cb(1)
end)

CreateThread(BuilderLoop)
