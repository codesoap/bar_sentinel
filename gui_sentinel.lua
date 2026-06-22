function widget:GetInfo()
	return {
		name    = "Sentinel",
		desc    = "Instantly get notified about enemy advances",
		author  = "Richard Ulmer",
		date    = "Jun 2026",
		enabled = true
	}
end

-- FIXME: Don't ping abducted enemy units.

-- Spring functions:
local AreTeamsAllied      = Spring.AreTeamsAllied
local GetGameFrame        = Spring.GetGameFrame
local GetGroundHeight     = Spring.GetGroundHeight
local GetMyTeamID         = Spring.GetMyTeamID
local GetUnitBasePosition = Spring.GetUnitBasePosition
local GetUnitDefID        = Spring.GetUnitDefID
local GetUnitNeutral      = Spring.GetUnitNeutral
local GetUnitTeam         = Spring.GetUnitTeam
local GetUnitsInRectangle = Spring.GetUnitsInRectangle
local IsPosInLos          = Spring.IsPosInLos
local PlaySoundFile       = Spring.PlaySoundFile

-- lua functions:
local abs = math.abs
local floor = math.floor
local insert = table.insert
local min = math.min

-- gl functions:
local glBeginEnd = gl.BeginEnd
local glColor    = gl.Color
local glVertex   = gl.Vertex


local getCurrentMiniMapRotationOption = VFS.Include("luaui/Include/minimap_utils.lua").getCurrentMiniMapRotationOption
local ROTATION = VFS.Include("luaui/Include/minimap_utils.lua").ROTATION
local mapX = Game.mapX * 512
local mapY = Game.mapY * 512

local now = 0
local passedTime = 0
local passedTime2 = 0
local squareSize = 512
local mapWidthInSquares = Game.mapSizeX/squareSize
local mapHeightInSquares = Game.mapSizeZ/squareSize
local myTeamID = Spring.GetMyTeamID()

-- oldAge is the time in seconds to copy the influence map in history.
--
-- Larger values means less "twitchy". No more bad callouts when
-- advancing the frontline and then discovering enemies there.
--
-- Lower values means less obsolete callouts in areas you've abandoned.
local oldAge = 7

-- Reused tables to reduce garbage collection:
local influenceSquareMap = {}
local tmpInfluenceSquareMap = {}
local oldInfluenceSquareMaps = {}
local oldInfluenceSquareMapCount = 8
-- The amount of old maps (starting from the back) to consider;
-- 6 out of 8 means "between 14s-21s and 49-56s":
local oldInfluenceSquareMapsToConsider = 6

local NO_MANS_LAND = 2
local friendlySquares = {}
local enemySquares = {}
local recentPings = {}

-- Consider mixed squares as enemy territory, to detect dangers:
local mixedOccupationVal = -0.5

-- Ghost handling is mostly inspired by Chronographer, efrec, at
-- https://github.com/efrec/Beyond-All-Reason/blob/36f0815e893b2e6364a6a2f208d7af0b0315ffc5/luarules/gadgets/unit_ghosts_api.lua
local ghosts = {} -- Keys are unit IDs, vals positions as {x, y, z}.
local leavesGhost = {}
for unitDefID, unitDef in pairs(UnitDefs) do
	if unitDef.leavesGhost then
		leavesGhost[unitDefID] = true
	end
end

local function resetMaps()
	for squareZ = 0, mapHeightInSquares-1 do
		for squareX = 0, mapWidthInSquares-1 do
			influenceSquareMap[squareZ][squareX] = NO_MANS_LAND
			friendlySquares[squareZ][squareX] = false
			enemySquares[squareZ][squareX] = false
		end
	end
end

local function copyInfluenceMap(src, dst)
	for squareZ = 0, mapHeightInSquares-1 do
		for squareX = 0, mapWidthInSquares-1 do
			dst[squareZ][squareX] = src[squareZ][squareX]
		end
	end
end

local function sumSurroundings(map, x, z)
	return (map[z-1] and (map[z-1][x-1] == NO_MANS_LAND and 0 or map[z-1][x-1]) or 0) +
		(map[z-1   ] and (map[z-1][x  ] == NO_MANS_LAND and 0 or map[z-1][x  ]) or 0) +
		(map[z-1   ] and (map[z-1][x+1] == NO_MANS_LAND and 0 or map[z-1][x+1]) or 0) +
		(map[z     ] and (map[z  ][x-1] == NO_MANS_LAND and 0 or map[z  ][x-1]) or 0) +
		(map[z     ] and (map[z  ][x+1] == NO_MANS_LAND and 0 or map[z  ][x+1]) or 0) +
		(map[z+1   ] and (map[z+1][x-1] == NO_MANS_LAND and 0 or map[z+1][x-1]) or 0) +
		(map[z+1   ] and (map[z+1][x  ] == NO_MANS_LAND and 0 or map[z+1][x  ]) or 0) +
		(map[z+1   ] and (map[z+1][x+1] == NO_MANS_LAND and 0 or map[z+1][x+1]) or 0)
end

local function rescanMap()
	resetMaps()
	local allUnits = GetUnitsInRectangle(0, 0, Game.mapSizeX, Game.mapSizeZ)

	-- Remove ghosts that should be visible, but aren't:
	local unaccountedGhosts = {}
	for unitID, pos in pairs(ghosts) do
		if IsPosInLos(pos.x, pos.y, pos.z) then
			unaccountedGhosts[unitID] = true
		end
	end
	for i = 1, #allUnits do
		local unitID = allUnits[i]
		if unaccountedGhosts[unitID] then
			unaccountedGhosts[unitID] = false
		end
	end
	for unitID, remove in pairs(unaccountedGhosts) do
		if remove then
			ghosts[unitID] = nil
		end
	end

	-- Categorize squares by unit presence:
	for i = 1, #allUnits do
		local unitID = allUnits[i]
		-- Don't consider environmental units and walls:
	    if not GetUnitNeutral(unitID) then
			local x, _, z = GetUnitBasePosition(unitID)
			local squareX, squareZ = floor(x/squareSize), floor(z/squareSize)
		    local theirTeam = GetUnitTeam(unitID)
		    if AreTeamsAllied(myTeamID, theirTeam) then
		        local row = friendlySquares[squareZ]
		        if not row then
					row = {}
			        friendlySquares[squareZ] = row
		        end
		        row[squareX] = true
		    else
		        local row = enemySquares[squareZ]
		        if not row then
					row = {}
					enemySquares[squareZ] = row
		        end
		        row[squareX] = true
		    end
	    end
	end

	-- Also consider squares with ghosts as enemy squares:
	for _, pos in pairs(ghosts) do
		local squareX, squareZ = floor(pos.x/squareSize), floor(pos.z/squareSize)
        enemySquares[squareZ] = enemySquares[squareZ] or {}
        enemySquares[squareZ][squareX] = true
	end

	-- Build influence map:
	for squareZ = 0, mapHeightInSquares-1 do
		for squareX = 0, mapWidthInSquares-1 do
			local isFriendly = (friendlySquares[squareZ] and friendlySquares[squareZ][squareX]) or false
			local isEnemy = (enemySquares[squareZ] and enemySquares[squareZ][squareX]) or false
			if isFriendly and isEnemy then
				-- Tilted towards the enemy, so that it is detected as danger:
				influenceSquareMap[squareZ][squareX] = mixedOccupationVal
			elseif isFriendly then
				influenceSquareMap[squareZ][squareX] = 1
			elseif isEnemy then
				influenceSquareMap[squareZ][squareX] = -1
			end
		end
	end

	-- Flow outwards for 2 iterations:
	copyInfluenceMap(influenceSquareMap, tmpInfluenceSquareMap)
	for i = 1, 2 do
		for squareZ = 0, mapHeightInSquares-1 do
			for squareX = 0, mapWidthInSquares-1 do
				if influenceSquareMap[squareZ][squareX] == NO_MANS_LAND then
					local inf = 0.12 * sumSurroundings(influenceSquareMap, squareX, squareZ)
					if inf ~= 0 then
						tmpInfluenceSquareMap[squareZ][squareX] = inf
					end
				end
			end
		end
		copyInfluenceMap(tmpInfluenceSquareMap, influenceSquareMap)
	end
end

-- Reports whether the given cell and all surrounding cells where
-- friendly in old influence square maps.
local function previouslyVeryFriendly(x, z)
	for i = 0, oldInfluenceSquareMapsToConsider-1 do
		local m = oldInfluenceSquareMaps[oldInfluenceSquareMapCount-i]
		local wasFriendly = (m[z][x] > 0 and m[z][x] ~= NO_MANS_LAND) and
			(not m[z-1] or not m[z-1][x-1] or (m[z-1][x-1] > 0 and m[z-1][x-1] ~= NO_MANS_LAND)) and
			(not m[z-1] or not m[z-1][x  ] or (m[z-1][x  ] > 0 and m[z-1][x  ] ~= NO_MANS_LAND)) and
			(not m[z-1] or not m[z-1][x+1] or (m[z-1][x+1] > 0 and m[z-1][x+1] ~= NO_MANS_LAND)) and
			(not m[z  ] or not m[z  ][x-1] or (m[z  ][x-1] > 0 and m[z  ][x-1] ~= NO_MANS_LAND)) and
			(not m[z  ] or not m[z  ][x+1] or (m[z  ][x+1] > 0 and m[z  ][x+1] ~= NO_MANS_LAND)) and
			(not m[z+1] or not m[z+1][x-1] or (m[z+1][x-1] > 0 and m[z+1][x-1] ~= NO_MANS_LAND)) and
			(not m[z+1] or not m[z+1][x  ] or (m[z+1][x  ] > 0 and m[z+1][x  ] ~= NO_MANS_LAND)) and
			(not m[z+1] or not m[z+1][x+1] or (m[z+1][x+1] > 0 and m[z+1][x+1] ~= NO_MANS_LAND))
		if not wasFriendly then return false end
	end
	return true
end

local function nearRecentPing(squareX, squareZ)
	for i, ping in ipairs(recentPings) do
		if abs(squareX - ping.x) + abs(squareZ - ping.z) <= 5 then
			return true
		end
	end
	return false
end

local function removeOldPings()
	local tmp = {}
	for i, ping in ipairs(recentPings) do
		if now - ping.time < 25 then
			insert(tmp, ping)
		end
	end
	recentPings = tmp
end

function widget:Update()
	local newNow = GetGameFrame() / 30
	local dt = newNow - now
	now = newNow

	passedTime = passedTime + dt
	if passedTime > 0.5 then
		passedTime = passedTime - 0.5
		myTeamID = GetMyTeamID()
		rescanMap()
		for squareZ = 0, mapHeightInSquares-1 do
			for squareX = 0, mapWidthInSquares-1 do
				local val = influenceSquareMap[squareZ][squareX]
				if val <= mixedOccupationVal and
					previouslyVeryFriendly(squareX, squareZ) and
					not nearRecentPing(squareX, squareZ) then
					insert(recentPings, {time=now, x=squareX, z=squareZ})
					PlaySoundFile("chat", 1, 'ui')
				end
			end
		end
	end

	passedTime2 = passedTime2 + dt
	if passedTime2 > oldAge then
		passedTime2 = passedTime2 - oldAge
		for i = oldInfluenceSquareMapCount, 2, -1 do
			copyInfluenceMap(oldInfluenceSquareMaps[i-1], oldInfluenceSquareMaps[i])
		end
		copyInfluenceMap(influenceSquareMap, oldInfluenceSquareMaps[1])
		removeOldPings()
	end
end

function widget:UnitLeftLos(unitID)
	local unitDefID = GetUnitDefID(unitID) -- The 4. param of UnitLeftLos seems to be buggy.
	-- Ignore walls (they are neutral):
	if leavesGhost[unitDefID] and not GetUnitNeutral(unitID) then
		local x, y, z = GetUnitBasePosition(unitID)
		ghosts[unitID] = {x=x, y=y, z=z}
	end
end

function widget:UnitDestroyed(unitID)
	if ghosts[unitID] then
		ghosts[unitID] = nil
	end
end

-- Uncomment these two functions for debugging:
 
-- local function highlightSquare(squareX, squareZ, val, alert)
-- 	if val == NO_MANS_LAND or val == 0 then
-- 		return
-- 	end
-- 	local x = squareX * squareSize
-- 	local z = squareZ * squareSize
-- 	gl.DepthTest(false)
-- 	gl.Blending(GL.SRC_ALPHA, GL.ONE_MINUS_SRC_ALPHA)
-- 	if alert then
-- 		glColor(0, 1, 1, 0.5)
-- 	elseif val > 0 then
-- 		glColor(0, 0, 1, 0.5*val)
-- 	else
-- 		glColor(1, 0, 0, -0.5*val)
-- 	end
-- 	glBeginEnd(GL.QUADS, function()
-- 		glVertex(x,            GetGroundHeight(           x, z           ), z)
-- 		glVertex(x+squareSize, GetGroundHeight(x+squareSize, z           ), z)
-- 		glVertex(x+squareSize, GetGroundHeight(x+squareSize, z+squareSize), z+squareSize)
-- 		glVertex(x,            GetGroundHeight(           x, z+squareSize), z+squareSize)
-- 	end)
-- end

-- function widget:DrawWorld()
-- 	for squareZ = 0, mapHeightInSquares-1 do
-- 		for squareX = 0, mapWidthInSquares-1 do
-- 			local val = influenceSquareMap[squareZ][squareX]
-- 			local alert = false
-- 			if val < mixedOccupationVal and previouslyVeryFriendly(squareX, squareZ) then
-- 				alert = true
-- 			end
-- 			highlightSquare(squareX, squareZ, val, alert)
-- 		end
-- 	end
-- end

function highlightSquareInMinimap(sx, sy, x, z)
	local currRot = getCurrentMiniMapRotationOption()
	local sxOverMapX = sx / mapX
	local syOverMapY = sy / mapY
	local sxOverMapY = sx / mapY
	local syOverMapX = sy / mapX

	local srcX, srcZ = (x+0.5)*squareSize, (z+0.5)*squareSize
	local x, y -- x and y of center of triangle.
	local r -- r is inner triangle "radius".
	if currRot == ROTATION.DEG_0 then
		x = srcX * sxOverMapX
		y = sy - srcZ * syOverMapY
		r = 0.6 * squareSize * min(sxOverMapX, syOverMapY)
	elseif currRot == ROTATION.DEG_90 then
		x = srcZ * sxOverMapY
		y = srcX * syOverMapX
		r = 0.6 * squareSize * min(sxOverMapY, syOverMapX)
	elseif currRot == ROTATION.DEG_180 then
		x = sx - srcX * sxOverMapX
		y = srcZ * syOverMapY
		r = 0.6 * squareSize * min(sxOverMapX, syOverMapY)
	elseif currRot == ROTATION.DEG_270 then
		x = sx - srcZ * sxOverMapY
		y = sy - srcX * syOverMapX
		r = 0.6 * squareSize * min(sxOverMapY, syOverMapX)
	end

	local bigR = r * 1.3
	glColor(1, 1, 1, 1)
	glBeginEnd(GL.TRIANGLES, function()
		glVertex(x            , y+bigR)    -- x = r * cos(3*pi/6), y = r * sin(3*pi/6)
		glVertex(x-bigR*0.866, y-bigR*0.5) -- x = r * cos(7*pi/6), y = r * sin(7*pi/6)
		glVertex(x+bigR*0.866, y-bigR*0.5) -- x = r * cos(11*pi/6), y = r sin(11*pi/6)
	end)
	glColor(0.9, 0.2, 0, 1)
	glBeginEnd(GL.TRIANGLES, function()
		glVertex(x            , y+r) -- x = r * cos(3*pi/6), y = r * sin(3*pi/6)
		glVertex(x-r*0.866, y-r*0.5) -- x = r * cos(7*pi/6), y = r * sin(7*pi/6)
		glVertex(x+r*0.866, y-r*0.5) -- x = r * cos(11*pi/6), y = r sin(11*pi/6)
	end)
	glColor(1, 1, 1, 1)
	gl.Text("!", x, y+0.1*r, r*1.2, "cv")
end

function widget:DrawInMiniMap(sx, sy)
	for i, ping in ipairs(recentPings) do
		if now - ping.time < 10 then
			highlightSquareInMinimap(sx, sy, ping.x, ping.z)
		end
	end
end

function widget:Initialize()
	for i = 1, oldInfluenceSquareMapCount do
		oldInfluenceSquareMaps[i] = {}
	end
	for squareZ = 0, mapHeightInSquares-1 do
		influenceSquareMap[squareZ] = {}
		tmpInfluenceSquareMap[squareZ] = {}
		for i = 1, oldInfluenceSquareMapCount do
			oldInfluenceSquareMaps[i][squareZ] = {}
		end
		friendlySquares[squareZ] = {}
		enemySquares[squareZ] = {}
		for squareX = 0, mapWidthInSquares-1 do
			influenceSquareMap[squareZ][squareX] = NO_MANS_LAND
			tmpInfluenceSquareMap[squareZ][squareX] = NO_MANS_LAND
			for i = 1, oldInfluenceSquareMapCount do
				oldInfluenceSquareMaps[i][squareZ][squareX] = NO_MANS_LAND
			end
			friendlySquares[squareZ][squareX] = false
			enemySquares[squareZ][squareX] = false
		end
	end
	now = GetGameFrame() / 30
	WG['sentinel'] = {}
end
function widget:Shutdown() WG['sentinel'] = nil end
