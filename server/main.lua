local MAX_DOOR_INDEX = 7
local MAX_DISTANCE = 25.0

---@param netId number
---@param door number
RegisterNetEvent('ox_target:toggleEntityDoor', function(netId, door)
	if GetInvokingResource() then return end
	if type(netId) ~= 'number' or type(door) ~= 'number' then return end

	netId = math.floor(netId)
	door = math.floor(door)

	if netId < 1 or door < 0 or door > MAX_DOOR_INDEX then return end

	local entity = NetworkGetEntityFromNetworkId(netId)
	if entity == 0 or not DoesEntityExist(entity) or GetEntityType(entity) ~= 2 then return end
	if GetEntityRoutingBucket(entity) ~= GetPlayerRoutingBucket(source) then return end

	local ped = GetPlayerPed(source)
	if ped == 0 then return end
	if #(GetEntityCoords(ped) - GetEntityCoords(entity)) > MAX_DISTANCE then return end

	local owner = NetworkGetEntityOwner(entity)
	TriggerClientEvent('ox_target:toggleEntityDoor', owner, netId, door)
end)
