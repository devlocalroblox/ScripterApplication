-- Connected Discord-GitHub | Discord: o1et | Roblox: BlackCH40S

-- [ ServerScriptService/Game/Ball ]

--[[
	Rolling ball simulation - Part of a bigger incremental game
	
	- handles spawning & managing each players rolling ball
	- turns the ball into the actual player
	- keeps ball physics stable with bounds checks, resets, grounding, and spin control
	- gives other systems simple access to the players ball state
	
	Made for my personal project!
	
	Discord: o1et | Roblox: BlackCH40S | GitHub: devlocalroblox
]]

--!strict

-- fetch services
local PhysicsService = game:GetService("PhysicsService") -- for collision groups
local ReplicatedStorage = game:GetService("ReplicatedStorage") -- ball asset, remote, and shared modules
local ServerScriptService = game:GetService("ServerScriptService") -- contains playerdata
local Workspace = game:GetService("Workspace") -- map objects and stuff

-- modules
local Balance = require(ReplicatedStorage.Shared.Balance) -- stores config values. heres the fields for the ball:

--[[
	StartSpeed = 5,
	StartSize = 1,
	MaxSpeed = 80,
	MaxSize = 25,
	SpawnLift = 4,
	Physics = {
		Accel = 75,
		Drag = 4,
		Friction = 1.25,
		Density = 0.7,
		Elasticity = 0.05,
		RampTime = 0.35,
		Roll = 4,
		SpeedCap = 1.75,
		SpeedBonus = 10,
		AngularCap = 160,
		AngularDrag = 8,
		AngularStopSpeed = 1,
	},
]]

local PlayerData = require(ServerScriptService.Core.PlayerData) -- contains the players saved upgrades and stuff

-- ball only needs this stuff saved from the players profile
type Data = {
	Speed: number, -- controls the velocity cap
	Size: number, -- size of the ball
}

-- private state for each players ball
-- avoids searching workspace every frame and keeps all the yk physics tracking in one place
type Info = {
	Ball: BasePart,
	Character: Model,
	Connections: { RBXScriptConnection },
	LastPos: Vector3,
	LastSafe: Vector3,
	Grounded: boolean,
	SpawnUntil: number,
	OwnCheck: number,
}

-- public info for the other systems etc
type PublicInfo = {
	Ball: BasePart,
	Grounded: boolean,
	LastSafe: Vector3,
}

-- public module api
-- other scripts use these methods instead of touching the infos table directly
type Api = {
	spawn: (Player: Player, Character: Model) -> BasePart,
	remove: (Player: Player) -> (),
	resize: (Player: Player) -> (),
	step: (Player: Player, dt: number) -> number,
	get: (Player: Player) -> BasePart?,
	getInfo: (Player: Player) -> PublicInfo?,
	getSpeed: (Player: Player) -> number,
	isGrounded: (Player: Player) -> boolean,
	reset: (Player: Player) -> (),
}

-- just a config table; self explanatory
local Config = {
	GroundGrace = 2.5,
	
	SpikeLeeway = 1.5,
	SpikePad = 0.1,
	
	SpawnGrace = 1.25,
	
	ResetBelow = 80,
	ResetMargin = 12,
	ResetLift = 4,
	
	EdgePad = 2,
	EdgeResetPad = 1,
}

-- physics collission groups
-- prevents the character from blocking the ball and stuff
local Groups = {
	Ball = "Ball",
	Map = "Map",
	Hidden = "HiddenCharacter",
}

-- ground ray offsets
-- scaled by the ball radius
local GroundOffsets = {
	Vector3.zero,
	Vector3.new(0.45, 0, 0),
	Vector3.new(-0.45, 0, 0),
	Vector3.new(0, 0, 0.45),
	Vector3.new(0, 0, -0.45),
}

-- main assets
local Assets = ReplicatedStorage:WaitForChild("Assets")
local BallAsset = Assets:WaitForChild("Ball") :: BasePart
local BallsRoot = Workspace:WaitForChild("Balls")
local Map = Workspace:WaitForChild("Map")
local Baseplate = Map:WaitForChild("Baseplate") :: BasePart

-- reycats stuff
-- raycasts only check the map, not players or objects.
-- this makes grounded checks consistent and yk prevents other people from counting as the ground
local RayParams = RaycastParams.new()
RayParams.FilterType = Enum.RaycastFilterType.Include
RayParams.FilterDescendantsInstances = { Map }
RayParams.IgnoreWater = true
RayParams.RespectCanCollide = true

-- active balls per player; this is the main storage for all the currently spawned balls n stuff
local Infos: { [Player]: Info } = {}
local Ball: Api = {} :: Api

-- helper to register a collision group
-- pcall used cause roblox throws if the group was already registered earlier
-- having this function makes the code look cleaner and more readable aswell
local function registerGroup(name: string)
	pcall(function()
		PhysicsService:RegisterCollisionGroup(name)
	end)
end

-- sets up how the ball collides with everything etc
-- ball only collides with the map, not other balls or characters
local function setupGroups()
	registerGroup(Groups.Ball)
	registerGroup(Groups.Map)
	registerGroup(Groups.Hidden)
	-- looks clean :thumbsup:
	
	PhysicsService:CollisionGroupSetCollidable(Groups.Ball, Groups.Ball, false)
	PhysicsService:CollisionGroupSetCollidable(Groups.Ball, Groups.Hidden, false)
	PhysicsService:CollisionGroupSetCollidable(Groups.Ball, "Default", false)
	PhysicsService:CollisionGroupSetCollidable(Groups.Ball, Groups.Map, true)
	PhysicsService:CollisionGroupSetCollidable(Groups.Hidden, Groups.Map, false)
	PhysicsService:CollisionGroupSetCollidable(Groups.Hidden, "Default", false)
end

-- puts a part into the collision group (group)
-- once again looks clean, also ignores anything that isnt a part (self explanatory tho)
local function setGroup(inst: Instance, group: string)
	if inst:IsA("BasePart") then
		inst.CollisionGroup = group
	end
end

-- makes every map part collide with the ball
local function setupMap()
	for _, inst in Map:GetDescendants() do
		setGroup(inst, Groups.Map)
	end
	
	-- setGroup for objects that come in later
	Map.DescendantAdded:Connect(function(inst)
		setGroup(inst, Groups.Map)
	end)
end

-- hides and disables one character obj
-- character still technically exists, but visually n physically it should dissapear
local function hide(inst: Instance)
	-- objects
	if inst:IsA("BasePart") then
		inst.Transparency = 1
		inst.CanCollide = false
		inst.CanTouch = false
		inst.CanQuery = false
		inst.CastShadow = false
		inst.CollisionGroup = Groups.Hidden
	
	-- decals or textures
	elseif inst:IsA("Decal") or inst:IsA("Texture") then
		inst.Transparency = 1
	
	-- particle emitters, trails, beam
	elseif inst:IsA("ParticleEmitter") or inst:IsA("Trail") or inst:IsA("Beam") then
		inst.Enabled = false
	end
end

-- hides the real character (player only uses the ball)
-- disables normal humanoid movement and makes the ball become the player body
local function hideCharacter(Character: Model): { RBXScriptConnection }
	for _, inst in Character:GetDescendants() do
		hide(inst)
	end

	local connections: { RBXScriptConnection } = {}
	
	-- keep anything added later hidden too
	table.insert(connections, Character.DescendantAdded:Connect(function(inst)
		hide(inst)
	end))
	
	local Humanoid = Character:FindFirstChildOfClass("Humanoid")
	
	-- fully disable normal character movement
	if Humanoid then
		Humanoid.WalkSpeed = 0 -- no walking
		Humanoid.JumpPower = 0 -- no jumping
		Humanoid.JumpHeight = 0 -- no jumpheight
		Humanoid.AutoRotate = false -- none of that
		Humanoid.PlatformStand = true -- yep
		Humanoid.DisplayDistanceType = Enum.HumanoidDisplayDistanceType.None -- and that
	end
	
	local Root = Character:FindFirstChild("HumanoidRootPart")
	
	-- anchor the root so the hidden character doesnt interfere w/ the ball (before this it was buggy)
	if Root and Root:IsA("BasePart") then
		Root.Anchored = true
		Root.CanCollide = false
		Root.CollisionGroup = Groups.Hidden
	end

	return connections
end

-- cleans up stored char connections
-- prevents old respawn listeners from staying alive after the player gets a new character n stuff
local function disconnect(info: Info)
	for _, connection in info.Connections do
		connection:Disconnect()
	end
end

-- checks if the ball is still inside the baseplate area
local function inBounds(pos: Vector3): boolean
	local localPos = Baseplate.CFrame:PointToObjectSpace(pos)
	
	local half = Baseplate.Size / 2

	if math.abs(localPos.X) > half.X + Config.ResetMargin then
		return false
	end

	if math.abs(localPos.Z) > half.Z + Config.ResetMargin then
		return false
	end

	return pos.Y > Baseplate.Position.Y - Config.ResetBelow
end

-- checks if the ball is still over the baseplate itself
-- stricter than inBounds cuz it resets the ball before it gets stuck on the edge (once again past bug)
local function overBaseplate(pos: Vector3): boolean
	local localPos = Baseplate.CFrame:PointToObjectSpace(pos)
	
	local half = Baseplate.Size / 2
	local edge = Config.EdgeResetPad

	if math.abs(localPos.X) > half.X - edge then
		return false
	end

	return math.abs(localPos.Z) <= half.Z - edge
end

-- converts a world position in a position on top of the baseplate
-- radius included so larger upgraded balls dont get placed into the ground
local function safeCenter(pos: Vector3, radius: number): Vector3
	local localPos = Baseplate.CFrame:PointToObjectSpace(pos)

	local half = Baseplate.Size / 2
	local edge = radius + Config.EdgePad
	local edgeX = math.min(edge, half.X - 0.1)
	local edgeZ = math.min(edge, half.Z - 0.1)

	local x = math.clamp(localPos.X, -half.X + edgeX, half.X - edgeX)
	local z = math.clamp(localPos.Z, -half.Z + edgeZ, half.Z - edgeZ)
	local y = half.Y + radius

	return Baseplate.CFrame:PointToWorldSpace(Vector3.new(x, y, z))
end

-- checks a few points under the ball for the ground
-- this makes grounding more reliable for larger balls
-- (before this there would be false airtime near edges n stuff)
local function grounded(ball: BasePart): boolean
	local radius = ball.Size.Y / 2
	local distance = radius + Config.GroundGrace
	local down = Vector3.new(0, -distance, 0)

	for _, offset in GroundOffsets do
		local scaledOffset = Vector3.new(offset.X * radius, 0, offset.Z * radius)
		local hit = Workspace:Raycast(ball.Position + scaledOffset, down, RayParams)

		if hit then
			return true
		end
	end

	return false
end

-- makes sure the player keeps network ownership of their ball
-- player owns ball physics for smoother rolling but server still validates everything fs
local function own(Player: Player, info: Info, dt: number)
	info.OwnCheck += dt

	if info.OwnCheck < 2 then
		return
	end

	info.OwnCheck = 0

	if info.Ball:GetNetworkOwner() ~= Player then
		info.Ball:SetNetworkOwner(Player)
	end
end

-- prevents against the uncontrollable spinning bug
-- if you hit off a wall or stuff the spinning is controlled by yk capping it and slowing it
local function steadySpin(ball: BasePart, speedCap: number, dt: number)
	local angular = ball.AssemblyAngularVelocity
	local radius = ball.Size.Y / 2
	
	local cap = math.min(Balance.Physics.AngularCap, speedCap / radius * 2)

	if angular.Magnitude > cap then
		ball.AssemblyAngularVelocity = angular.Unit * cap
		angular = ball.AssemblyAngularVelocity
	end

	local velocity = ball.AssemblyLinearVelocity
	
	local flatVelocity = Vector3.new(velocity.X, 0, velocity.Z)

	if flatVelocity.Magnitude > Balance.Physics.AngularStopSpeed then
		return
	end

	local slow = math.min(Balance.Physics.AngularDrag * dt, 1)
	
	ball.AssemblyAngularVelocity = angular * (1 - slow)
end

-- resets the ball by putting it at the last safe position
local function resetInfo(info: Info)
	local ball = info.Ball
	local radius = ball.Size.Y / 2
	local safe = info.LastSafe

	if not inBounds(safe) then
		safe = safeCenter(Baseplate.Position, radius)
		info.LastSafe = safe
	end

	local pos = safe + Vector3.new(0, Config.ResetLift, 0)
	
	-- velocity cleared first so the ball doesnt keep falling or spinning after being moved back
	ball.AssemblyLinearVelocity = Vector3.zero
	ball.AssemblyAngularVelocity = Vector3.zero
	ball.CFrame = CFrame.new(pos)
 
	info.LastPos = pos
	info.SpawnUntil = os.clock() + Config.SpawnGrace
end

-- rejects weird distance jumps from physics spikes etc
local function rejectSpike(delta: number, cap: number, dt: number): boolean
	local maxDelta = cap * dt * Config.SpikeLeeway + Config.SpikePad

	return delta > maxDelta
end

-- sets up the shared physics rules once the module loads
-- after this, spawned balls can rely on the collision groups already being ready n what not
setupGroups()
setupMap()

-- spawns the ball and hides the plr's character
-- this is called when a character loads
function Ball.spawn(Player: Player, Character: Model): BasePart
	Ball.remove(Player) -- removes any old ball first (no duplicates)

	local connections = hideCharacter(Character)
	local data = PlayerData.get(Player) :: Data
	local Root = Character:WaitForChild("HumanoidRootPart") :: BasePart
	local ball = BallAsset:Clone() :: BasePart
	local size = data.Size
	local safe = safeCenter(Root.Position, size / 2)
	local start = safe + Vector3.new(0, Balance.SpawnLift, 0)

	ball.Name = Player.Name
	ball.Size = Vector3.new(size, size, size)
	ball.CFrame = CFrame.new(start)
	ball.Anchored = false
	ball.CanCollide = true
	ball.Massless = false
	ball.CollisionGroup = Groups.Ball
	ball.CustomPhysicalProperties = PhysicalProperties.new(Balance.Physics.Density, Balance.Physics.Friction, Balance.Physics.Elasticity, 1, 1)
	ball:SetAttribute("OwnerUserId", Player.UserId)
	ball.Parent = BallsRoot
	ball:SetNetworkOwner(Player)
	
	-- store everything needed for yk future stepping,resizing, resetting, cleanup etc
	Infos[Player] = {
		Ball = ball,
		Character = Character,
		Connections = connections,
		LastPos = start,
		LastSafe = safe,
		Grounded = false,
		SpawnUntil = os.clock() + Config.SpawnGrace,
		OwnCheck = 0,
	}

	return ball
end

-- Removes a player's ball and cleans up the character listeners connected to it
-- used before respawning a ball and when the player leaves
function Ball.remove(Player: Player)
	local info = Infos[Player]
	
	if not info then
		return
	end

	disconnect(info)
	info.Ball:Destroy()
	Infos[Player] = nil
end

-- updates the ball size after upgrading it
function Ball.resize(Player: Player)
	local info = Infos[Player]
	if not info then
		return
	end

	local data = PlayerData.get(Player) :: Data
	local ball = info.Ball
	local oldSize = ball.Size.Y
	local newSize = data.Size

	ball.Size = Vector3.new(newSize, newSize, newSize)
	
	-- the cframe is lifted by half the size different so growth happens upward
	ball.CFrame = ball.CFrame + Vector3.new(0, (newSize - oldSize) / 2, 0)
end

-- runs one server update for a players ball
-- client owns physics for smooth movement, but this decides what movement actually counts
function Ball.step(Player: Player, dt: number): number
	local info = Infos[Player]
	
	if not info then
		return 0
	end

	local data = PlayerData.get(Player) :: Data
	local ball = info.Ball
	local velocity = ball.AssemblyLinearVelocity
	local flatVelocity = Vector3.new(velocity.X, 0, velocity.Z)
	local cap = data.Speed * Balance.Physics.SpeedCap + Balance.Physics.SpeedBonus

	own(Player, info, dt)
	
	-- clamp horizontal speed while keeping the vert velocity
	-- this keeps falling/bouncing natural without letting the player go past their upgrade limit
	if flatVelocity.Magnitude > cap then
		local kept = flatVelocity.Unit * cap
		ball.AssemblyLinearVelocity = Vector3.new(kept.X, velocity.Y, kept.Z)
	end

	steadySpin(ball, cap, dt)
	
	-- if the ball leaves the place just reset it
	if not inBounds(ball.Position) then
		resetInfo(info)
		return 0
	end

	info.Grounded = grounded(ball)
	
	-- reset the ballonce it leaves the safe baseplate area (so on the edge area where it used to be bugged)
	if not overBaseplate(ball.Position) then
		resetInfo(info)
		return 0
	end

	local pos = ball.Position
	local delta = Vector3.new(pos.X - info.LastPos.X, 0, pos.Z - info.LastPos.Z).Magnitude

	info.LastPos = pos
	
	-- ignore distance for a bit after spawning/resetting
	-- this is so lift or tp doesnt count as movement when you first spawn in
	if os.clock() < info.SpawnUntil then
		return 0
	end
	
	-- only grounded rolling earns progress (so you dont get anything if ur somehow flying or something)
	if not info.Grounded then
		return 0
	end

	if rejectSpike(delta, cap, dt) then
		return 0
	end
	
	-- save a clamped safe point after the valid ground movement
	-- future resets use this instead of just blindly returning to the exact current pos n stuff
	info.LastSafe = safeCenter(pos, ball.Size.Y / 2)
	
	-- return earned distance
	return delta
end

-- public function to fetch the players ball
-- i dont use it rn, but its useful for systems that only need the physical part and stuff
function Ball.get(Player: Player): BasePart?
	local info = Infos[Player]

	if info then
		return info.Ball
	end

	return nil
end

-- returns info about the players ball (basically a safe snapshot)
-- once again dont use it, but other scripts get useful info without changing the full private info table
function Ball.getInfo(Player: Player): PublicInfo?
	local info = Infos[Player]

	if not info then
		return nil
	end

	return {
		Ball = info.Ball,
		Grounded = info.Grounded,
		LastSafe = info.LastSafe,
	}
end

-- gets the players current speed (stat)
-- keeps speed access going thru playerdata
function Ball.getSpeed(Player: Player): number
	local data = PlayerData.get(Player) :: Data

	return data.Speed
end

-- tells other systems if the players rolling on the ground
-- i dont use this rn but its gonna come in clutch later for things like boosts, trails, etc
function Ball.isGrounded(Player: Player): boolean
	local info = Infos[Player]

	return info ~= nil and info.Grounded
end

-- manually resets the players ball using the same reset path as the server step
-- keeping reset logic shared avoids yk different systems teleporting the ball differently
function Ball.reset(Player: Player)
	local info = Infos[Player]
	if not info then
		return
	end

	resetInfo(info)
end

return Ball
