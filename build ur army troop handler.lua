local plrs = game:GetService("Players")
local SS = game:GetService("ServerStorage")
local RepStorage = game:GetService("ReplicatedStorage")
local pathService = game:GetService("PathfindingService")
local RunService = game:GetService("RunService")

-- folders that hold the modules anims and remotes
local modules = RepStorage:WaitForChild("Modules")
local anims_folder = RepStorage:WaitForChild("Animations")
local Remotes = RepStorage:WaitForChild("Remotes")

local serverMods = SS:WaitForChild("Modules")
local overheads = SS:WaitForChild("Overheads")

-- data and helpers shared with the client
local TroopsData = require(modules.TroopsData)
local Types = require(modules.Types)
local lvlHelper = require(modules.LevelsHelper)
local signals = require(modules.SignalsHub)

-- modules only the server can use
local flagHandler = require(serverMods.FlagHandler)
local troop_fx = require(serverMods.TroopFx)
-- spawned so the zone setup doesnt block the rest of the script
task.spawn(flagHandler.SetupZones, flagHandler)

-- states troops dont need since they only make them trip or get stuck
local badStates = {
	Enum.HumanoidStateType.Climbing,
	Enum.HumanoidStateType.Swimming,
	Enum.HumanoidStateType.FallingDown,
	Enum.HumanoidStateType.Ragdoll,
	Enum.HumanoidStateType.GettingUp,
	Enum.HumanoidStateType.Seated,
	Enum.HumanoidStateType.Flying,
	Enum.HumanoidStateType.PlatformStanding,
	Enum.HumanoidStateType.StrafingNoPhysics,
	Enum.HumanoidStateType.Jumping
}

local TroopsByModel = setmetatable({}, { __mode = "k" })

local Troop: Types.TroopClass = {} do
	Troop.__index = Troop

	-- settings for walking and stuck checks
	local wpRadius = 3.5 -- how close in studs counts as reached
	local wp_timeout = 3 -- max secs to spend on one waypoint
	local STUCK_TIME = 0.6
	local stuckEps = 0.1
	local stuck_check = 1
	local stuckDist = 1.5
	local maxWalkTime = 25 -- secs of walking before it counts as stuck
	local walk_tick = 0.15

	-- default r6 idle and walk anims
	local idleId = "rbxassetid://180435571"
	local WalkId = "rbxassetid://180426354"

	-- creates a new troop for the player and spawns it right away
	function Troop.new(plr, troopName, lvl, spawn_cf)
		local self = setmetatable({}, Troop)
		local info = TroopsData[troopName]

		-- basic info about the troop and its owner
		self.Player = plr
		self.Name = troopName
		self.Level = lvl
		self.SpawnCFrame = spawn_cf

		-- flags that track what the troop is doing right now
		self.Alive = false
		self.Unequipped = false
		self.moving = false
		self.Destroyed = false
		self.LastHitBy = nil
		self.LastHitTime = 0
		self.State = "Idle"

		-- scan cooldown so it doesnt search for enemies every tick
		self.last_scan = 0
		self.scanCD = 0.25
		self.flagRunId = 0

		self.isChasing = false
		self.chase_thread = nil
		self.conns = {}
		self.WalkToken = 0

		-- dmg and hp scale with level and the rest stays the same
		self.Stats = {
			Damage = lvlHelper:CalculateLevelDamage(info.TroopData.Damage, self.Level),
			Health = lvlHelper:CalculateLevelHealth(info.TroopData.Health, self.Level),
			WalkSpeed = info.TroopData.WalkSpeed,
			RespawnTime = info.TroopData.RespawnTime,
			AttackSpeed = info.TroopData.AttackSpeed,
			Range = info.TroopData.Range
		}

		-- the flag zone in the middle where every troop runs to
		self.midZone = workspace.Map.Center.Zone
		self.atkVfx = info.TroopData.AttackVfx
		self.atkSfx = info.TroopData.AttackSfx

		self:SpawnModel()
		return self
	end

	-- loads the idle walk and attack tracks on the animator
	function Troop:load_anims()
		local animtr = self.animator

		local idle = Instance.new("Animation")
		idle.AnimationId = idleId
		self.idleTrack = animtr:LoadAnimation(idle)
		self.idleTrack.Looped = true

		local walk = Instance.new("Animation")
		walk.AnimationId = WalkId
		self.walk_track = animtr:LoadAnimation(walk)
		self.walk_track.Looped = true

		-- attack anim needs the exact same name as the troop
		local atk = anims_folder:FindFirstChild(self.Name)
		assert(atk, "Missing attack animation for troop: " .. self.Name)

		self.AtkTrack = animtr:LoadAnimation(atk)
		self.AtkTrack.Looped = false -- plays once per hit
	end

	function Troop:playIdle()
		if self.State == "Attack" then return end
		if self.walk_track and self.walk_track.IsPlaying then
			self.walk_track:Stop(0.1)
		end
		if self.idleTrack and not self.idleTrack.IsPlaying then
			self.idleTrack:Play(0.15)
		end
	end

	function Troop:playWalk()
		if self.State == "Attack" then return end

		-- turn off the align or it fights with autorotate while walking
		if self.faceAlign then
			self.faceAlign.Enabled = false
		end

		if self.idleTrack and self.idleTrack.IsPlaying then
			self.idleTrack:Stop(0.1)
		end
		if self.walk_track and not self.walk_track.IsPlaying then
			self.walk_track:Play(0.15)
		end
	end

	-- puts the name level and owner picture above the head
	function Troop:makeOverhead()
		local template = overheads:FindFirstChild("TroopOverHead")
		if not template or not self.Model then return end

		local head = self.Model:FindFirstChild("Head")
		if not head then return end

		local gui = template:Clone()
		gui.Parent = head

		local name_lbl = gui:FindFirstChild("TextLabel", true)
		local img = gui:FindFirstChild("ImageLabel", true)

		if name_lbl then
			name_lbl.Text = ` {self.Name} [Lv.{self.Level}] `
		end

		if img then
			task.spawn(function()
				local Success, Result = pcall(
					plrs.GetUserThumbnailAsync,
					plrs,
					self.Player.UserId,
					Enum.ThumbnailType.HeadShot,
					Enum.ThumbnailSize.Size420x420
				)

				if Success then
					img.Image = Result
				else
					warn(`Failed to load thumbnail for {self.Player.Name}: {Result}`)
				end
			end)
		end
	end

	function Troop:CreateModel()
		self.Model = SS.Troops[self.Name].CharacterModel:Clone()
		self.Model.PrimaryPart = self.Model:WaitForChild("Torso")

		self.Model:SetAttribute("Troop", true)
		self.Model:SetAttribute("Owner", self.Player.Name)
		self.Model:SetAttribute("LastHitUserId", 0)
		self.Model:SetAttribute("LastHitTime", 0)

		self.Model:PivotTo(self.SpawnCFrame)
		self.Model.Parent = workspace.Map.SpawnedTroops

		self.Model.PrimaryPart = self.Model:WaitForChild("HumanoidRootPart")

		self.lastAttacker = nil
		TroopsByModel[self.Model] = self
	end

	function Troop:SetupPhysics()
		local RootPart = self.Model.PrimaryPart

		local FacingAttachment = Instance.new("Attachment")
		FacingAttachment.Name = "FacingAttachment"
		FacingAttachment.Parent = RootPart

		local FacingAlign = Instance.new("AlignOrientation")
		FacingAlign.Name = "FacingAlign"
		FacingAlign.Attachment0 = FacingAttachment
		FacingAlign.RigidityEnabled = false
		FacingAlign.Mode = Enum.OrientationAlignmentMode.OneAttachment
		FacingAlign.Responsiveness = 25
		FacingAlign.MaxTorque = math.huge
		FacingAlign.Parent = RootPart

		self.faceAlign = FacingAlign

		for Index, Part in self.Model:GetDescendants() do
			if not Part:IsA("BasePart") then continue end

			Part.Anchored = false
			Part.CollisionGroup = "Players"
			if Part.Parent ~= self.Model then
				Part.CanCollide = false
				Part.CanTouch = false
				Part.Massless = true
			end
			Part:SetNetworkOwner(nil)
		end
	end

	function Troop:SetupHumanoid()
		self.Humanoid = self.Model:FindFirstChildOfClass("Humanoid")
		self.animator = self.Humanoid:FindFirstChildOfClass("Animator") or Instance.new("Animator", self.Humanoid)
		self.Humanoid.BreakJointsOnDeath = false
		self.Humanoid.RequiresNeck = false
		for Index, State in badStates do
			self.Humanoid:SetStateEnabled(State, false)
		end

		self.Humanoid.WalkSpeed = self.Stats.WalkSpeed
		self.Humanoid.MaxHealth = self.Stats.Health
		self.Humanoid.Health = self.Stats.Health
		self.Humanoid.AutoRotate = true
	end

	function Troop:ConnectEvents()
		local OldHealth = self.Humanoid.Health
		local HealthConnection
		HealthConnection = self.Humanoid.HealthChanged:Connect(function(Health)
			if not self.Alive then
				HealthConnection:Disconnect()
				return
			end

			if Health < OldHealth then
				self:flashDmg()

				local Attacker = self.lastAttacker
				if Attacker and Attacker.Parent and Attacker.PrimaryPart and self.State ~= "Attack" then
					local Distance = (Attacker.PrimaryPart.Position - self.Model.PrimaryPart.Position).Magnitude
					if Distance > self.Stats.Range then
						self:ChaseEnemy(Attacker)
					end
				end
			end
			OldHealth = Health
		end)

		table.insert(self.conns, HealthConnection)

		local DeathConnection
		DeathConnection = self.Humanoid.Died:Connect(function()
			DeathConnection:Disconnect()
			self:give_kill()
			self:OnDeath()
		end)

		table.insert(self.conns, DeathConnection)
	end

	function Troop:SpawnModel()
		if self.Unequipped then return end

		self:CreateModel()
		self:SetupPhysics()
		flagHandler.Zone:trackItem(self.Model)
		self:SetupHumanoid()

		self:load_anims()
		self:playIdle()
		self:makeOverhead()

		self:ConnectEvents()
		self.Alive = true
		self.State = "GoFlag"

		self:goToFlag()
	end

	-- turns the troop towards the enemy and is only used while attacking
	function Troop:lookAtTarget(enemy)
		if not self.Model or not self.Model.PrimaryPart then return end
		if not enemy or not enemy.PrimaryPart then return end
		if not self.faceAlign then return end

		local hrp = self.Model.HumanoidRootPart
		local look = (enemy.PrimaryPart.Position - hrp.Position)
		look = Vector3.new(look.X, 0, look.Z) -- remove the height so the troop doesnt tilt up or down

		if look.Magnitude > 0.01 then
			self.faceAlign.CFrame = CFrame.lookAt(Vector3.zero, look)
		end
	end

	-- runs after an enemy until its close enough to attack
	function Troop:ChaseEnemy(enemy)
		if self.isChasing or self.State == "Attack" then return end
		if not enemy or not enemy.PrimaryPart then return end

		self.moving = false
		self:stop_path()

		self.isChasing = true
		self.State = "Chase"

		self.chase_thread = task.spawn(function()
			while self.Alive and enemy and enemy.Parent and enemy.PrimaryPart and self.State == "Chase" and not self.Destroyed do
				local d = (enemy.PrimaryPart.Position - self.Model.PrimaryPart.Position).Magnitude

				-- enemy is close enough so stop chasing and attack
				if d <= self.Stats.Range then
					self.isChasing = false
					self:StartAttack(enemy, enemy:FindFirstChildOfClass("Humanoid"))
					if self.State == "Chase" then
						self.State = "GoFlag"
					end
					return
				end

				self:MoveTo(enemy.PrimaryPart.Position)
				task.wait(0.25)
			end

			-- enemy died or got lost so go back to the flag
			self.isChasing = false
			if self.State ~= "Attack" then
				self.State = "GoFlag"
			end
		end)
	end

	-- cancels the current walk and stops the troop on the spot
	function Troop:stop_path()
		self.moving = false
		self.WalkToken += 1
		if not self.Humanoid then return end
		if not self.Model or not self.Model.PrimaryPart then return end

		-- moveto on the current position makes it stop right away
		self.Humanoid:Move(Vector3.zero, true)
		self.Humanoid:MoveTo(self.Model.PrimaryPart.Position)
	end

	-- stops the troop and sets speed to 0 so it cant slide while attacking
	function Troop:holdPos()
		self:stop_path()
		if self.Humanoid then
			self.Humanoid.WalkSpeed = 0
		end
	end

	-- gives the normal walk speed back after the attack
	function Troop:release_pos()
		if self.Humanoid then
			self.Humanoid.WalkSpeed = self.Stats.WalkSpeed
		end
	end

	-- shows the death effect to all players based on the troop rarity
	function Troop:killFx()
		if not self.Model then return end

		local piv = self.Model:GetPivot()
		local info = TroopsData[self.Name]
		local rarity = info and info.Rarity or "Common"

		Remotes.KillEffect:FireAllClients(piv.Position, rarity, self.Name)
	end

	-- attacks the enemy until one of them dies or gets out of range
	function Troop:StartAttack(enemy, enemyHum)
		if self.is_attacking then return end
		if self.State == "Attack" then return end
		if not self.Model or not self.Model.PrimaryPart then return end
		if not enemy or not enemy.PrimaryPart or not enemyHum then return end

		self.is_attacking = true
		self.State = "Attack"

		self:holdPos()

		-- stop the walk and idle anims or the attack one blends weird
		if self.walk_track and self.walk_track.IsPlaying then self.walk_track:Stop(0.1) end
		if self.idleTrack and self.idleTrack.IsPlaying then self.idleTrack:Stop(0.1) end

		task.spawn(function()
			self.Humanoid.AutoRotate = false
			if self.faceAlign then
				self.faceAlign.Enabled = true
			end
			-- main attack loop and every run is one hit
			while self.Alive and enemyHum.Health > 0 do
				if not self.Model or not self.Model.PrimaryPart then break end
				if not enemy or not enemy.PrimaryPart then break end

				-- enemy moved out of range so stop attacking
				if (enemy.PrimaryPart.Position - self.Model.PrimaryPart.Position).Magnitude > self.Stats.Range then
					break
				end

				self:lookAtTarget(enemy)

				-- only play the anim again if the last one finished
				if self.AtkTrack and not self.AtkTrack.IsPlaying then
					self.AtkTrack:Play(0)
				end

				-- ranged troops shoot a vfx and melee ones just swing
				if self.atkVfx then
					troop_fx:Shot(self.Name, self.Model, enemy)
				else
					troop_fx:Swing(self.Name, self.Model)
				end

				local Victim = TroopsByModel[enemy]
				if Victim then
					Victim.lastAttacker = self.Model
				end

				-- save who hit last so the kill goes to the right player
				local mdl = enemyHum.Parent
				if mdl then
					mdl:SetAttribute("LastHitUserId", self.Player.UserId)
					mdl:SetAttribute("LastHitTime", os.clock())
				end

				signals.AddCash:Fire(self.Player, 5) -- owner gets 5 cash per hit
				enemyHum:TakeDamage(self.Stats.Damage)

				task.wait(self.Stats.AttackSpeed) -- wait for the attack cooldown
			end

			if not self.Humanoid then
				self.is_attacking = false
				return
			end
			-- attack is over so reset the speed rotation and anims
			self:release_pos()
			self.Humanoid.AutoRotate = true
			if self.faceAlign then
				self.faceAlign.Enabled = false
			end
			if self.AtkTrack then self.AtkTrack:Stop(0.1) end

			self.State = "GoFlag"
			self.is_attacking = false
			self:playIdle()
		end)
	end

	-- looks for an enemy and returns true if an attack started
	function Troop:scan_enemy(): boolean
		if os.clock() - self.last_scan < self.scanCD then return false end
		self.last_scan = os.clock()
		local enemy, enemyHum = self:findEnemy()
		if enemy then
			self.moving = false
			self:StartAttack(enemy, enemyHum)
			return true
		end
		return false
	end

	-- checks if the troop is still alive and not in a fight
	function Troop:canWalk(): boolean
		return self.Alive and self.State ~= "Attack" and self.Model ~= nil and self.Model.PrimaryPart ~= nil
	end

	-- walks in a straight line without pathfinding because its cheaper
	function Troop:walkStraight(goal: Vector3): string
		local Token = self.WalkToken
		local hrp = self.Model.PrimaryPart
		local t0 = os.clock()
		local lastCheck = os.clock()
		local last_pos = hrp.Position

		self.Humanoid:MoveTo(goal)

		while true do
			if Token ~= self.WalkToken or not self:canWalk() then return "Interrupted" end

			-- only check the flat distance and ignore the height
			local diff = goal - hrp.Position
			if Vector3.new(diff.X, 0, diff.Z).Magnitude <= wpRadius then
				return "Reached"
			end

			if self:scan_enemy() then return "Interrupted" end

			-- if it barely moved since the last check then its stuck
			if os.clock() - lastCheck >= stuck_check then
				if (hrp.Position - last_pos).Magnitude < stuckDist then
					return "Stuck"
				end
				lastCheck = os.clock()
				last_pos = hrp.Position
				self.Humanoid:MoveTo(goal) -- moveto stops working after 8 secs so call it again
			end

			if os.clock() - t0 > maxWalkTime then
				return "Stuck"
			end

			task.wait(walk_tick)
		end
	end

	-- backup with real pathfinding for when the straight walk gets stuck
	function Troop:walk_path(goal: Vector3)
		local Token = self.WalkToken
		local hrp = self.Model.PrimaryPart
		local path = pathService:CreatePath({AgentRadius = 2, AgentHeight = 5, AgentCanJump = false})
		-- pcall because computing the path can error sometimes
		local ok = pcall(function()
			path:ComputeAsync(hrp.Position, goal)
		end)
		if not ok or path.Status ~= Enum.PathStatus.Success then return end

		for _, wp in path:GetWaypoints() do
			if Token ~= self.WalkToken or not self:canWalk() then return end

			self.Humanoid:MoveTo(wp.Position)
			local t0 = os.clock()

			while Token == self.WalkToken and self:canWalk() do
				local diff = wp.Position - hrp.Position
				if Vector3.new(diff.X, 0, diff.Z).Magnitude <= wpRadius then break end
				if os.clock() - t0 > wp_timeout then break end -- took too long so skip to the next waypoint
				if self:scan_enemy() then return end
				task.wait(walk_tick)
			end
		end
	end

	-- tries the straight walk first then pathfinding and waits until its done
	function Troop:MoveTo(goal)
		if self.State == "Attack" then return end
		if self.moving then return end
		if not self.Model or not self.Model.PrimaryPart then return end

		self.moving = true
		self:playWalk()

		local Token = self.WalkToken
		local res = self:walkStraight(goal)
		if res == "Stuck" and Token == self.WalkToken and self:canWalk() then
			self:walk_path(goal)
		end
		if Token ~= self.WalkToken then return end

		self.moving = false
		if self.State ~= "Attack" then
			self:playIdle()
		end
	end

	-- returns the first enemy found in range and not the closest one
	function Troop:findEnemy()
		if not self.Model or not self.Model.PrimaryPart then return end
		local myPos = self.Model.PrimaryPart.Position

		for _, other in workspace.Map.SpawnedTroops:GetChildren() do
			-- skip this same model and troops from the same owner
			if other ~= self.Model
				and other:GetAttribute("Troop")
				and other:GetAttribute("Owner") ~= self.Player.Name
				and other.PrimaryPart
			then
				local hum = other:FindFirstChildOfClass("Humanoid")
				if hum and hum.Health > 0 then
					if (other.PrimaryPart.Position - myPos).Magnitude <= self.Stats.Range then
						return other, hum
					end
				end
			end
		end
	end

	-- main loop that keeps sending the troop to the flag when there is no fight
	function Troop:goToFlag()
		-- changing the id stops the old loop if there was one
		self.flagRunId += 1
		local runId = self.flagRunId

		task.spawn(function()
			while self.Alive and self.flagRunId == runId do
				if self.State == "Attack" or self.State == "Chase" then
					task.wait(0.1) -- busy fighting or chasing so check again in a bit
					continue
				end

				-- pick a random spot in the zone so troops dont stack on each other
				local half = self.midZone.Size / 2
				local spot = self.midZone.Position + Vector3.new(
					math.random(-half.X, half.X),
					0,
					math.random(-half.Z, half.Z)
				)

				self:MoveTo(spot)

				task.wait(0.35) -- small wait so it doesnt spam new walks
			end
		end)
	end

	-- plays the hit effect on the model when it takes dmg
	function Troop:flashDmg()
		if not self.Model then return end
		troop_fx:Hit(self.Model)
	end

	-- disconnects all the events so nothing leaks after death
	function Troop:clearConns()
		for _, c in next, self.conns do
			if c.Connected then
				c:Disconnect()
			end
		end
		table.clear(self.conns)
	end

	-- gives the kill to the last player that did dmg
	function Troop:give_kill()
		if not self.Model then return end

		local uid = self.Model:GetAttribute("LastHitUserId")
		local hit_at = self.Model:GetAttribute("LastHitTime")

		if not uid or uid == 0 then return end
		if (os.clock() - hit_at) > 2 then return end -- last hit was over 2 secs ago so it doesnt count

		local killer = plrs:GetPlayerByUserId(uid)
		if killer then
			signals.AddKill:Fire(killer)
		end
	end

	-- removes the model and respawns the troop after the respawn time
	function Troop:OnDeath()
		if not self.Alive then return end
		self.Alive = false
		self.moving = false
		self.State = "Dead"

		if self.Model then
			flagHandler.Zone:untrackItem(self.Model)
			self:killFx()
			self.Model:Destroy()
			self.Model = nil
		end

		self:clearConns()

		if self.Unequipped then return end

		task.delay(self.Stats.RespawnTime, function()
			-- player could of unequipped it while the timer was running
			if not self.Unequipped then
				self:SpawnModel()
			end
		end)
	end

	-- player took the troop off so remove it and dont respawn
	function Troop:Unequip()
		self.Unequipped = true
		self.Alive = false
		self.moving = false

		if self.Model then
			if flagHandler.Zone then
				flagHandler.Zone:untrackItem(self.Model)
			end
			self.Model:Destroy()
			self.Model = nil
		end

		self:clearConns()
	end
end

return Troop
