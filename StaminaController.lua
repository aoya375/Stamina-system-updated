--!strict
--[[
	StaminaController.lua
	Modular client-side stamina and movement controller for Roblox Studio (Luau).

	Core Features:
	- Continuous sprint drainage scaled by DeltaTime.
	- Jump stamina cost that prevents jumping when exhausted or lacking stamina.
	- Adaptive regeneration: recovers stamina faster while the character is idle.
	- Built-in keyboard (LeftShift) and mobile touch button support via ContextActionService.
	- Temporary or persistent modifier system (e.g., encumbrance, potions, status zones).
	- Lifecycle and connection cleanup to prevent memory leaks across respawns.
]]

local ContextActionService = game:GetService("ContextActionService")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

export type StaminaConfig = {
	MaxStamina: number,
	DrainRate: number,
	JumpCost: number,
	RegenRate: number,
	IdleRegenMultiplier: number,
	RegenDelay: number,
	WalkSpeed: number,
	SprintSpeed: number,
	DefaultJumpPower: number,
	ExhaustedThreshold: number,
	MinMoveMagnitude: number,
	SprintKey: Enum.KeyCode,
	CreateMobileButton: boolean,
	AllowSprintWhileSwimming: boolean,
	AllowSprintWhileClimbing: boolean,
}

export type StaminaModifier = {
	Id: string,
	DrainMultiplier: number?,
	RegenMultiplier: number?,
	SpeedOverride: number?,
	ExpiresAt: number?,
}

local SPRINT_ACTION_NAME = "StaminaController_SprintAction"

local StaminaController = {}
StaminaController.__index = StaminaController

-- Default configuration values tuned for action and survival gameplay in Roblox.
local DEFAULT_CONFIG: StaminaConfig = {
	MaxStamina = 100,
	DrainRate = 20,
	JumpCost = 14,
	RegenRate = 15,
	IdleRegenMultiplier = 1.45,
	RegenDelay = 1.2,
	WalkSpeed = 16,
	SprintSpeed = 26,
	DefaultJumpPower = 50,
	ExhaustedThreshold = 20,
	MinMoveMagnitude = 0.05,
	SprintKey = Enum.KeyCode.LeftShift,
	CreateMobileButton = true,
	AllowSprintWhileSwimming = false,
	AllowSprintWhileClimbing = true,
}

-- Validates and clamps user-provided configuration values to prevent invalid simulation states.
local function sanitizeConfig(rawConfig: { [string]: any }?): StaminaConfig
	local config = table.clone(DEFAULT_CONFIG)
	if type(rawConfig) ~= "table" then
		return config
	end

	for key, value in pairs(rawConfig) do
		local defaultValue = (config :: any)[key]
		if defaultValue ~= nil and type(value) == type(defaultValue) then
			(config :: any)[key] = value
		end
	end

	config.MaxStamina = math.max(1, config.MaxStamina)
	config.DrainRate = math.max(0, config.DrainRate)
	config.JumpCost = math.max(0, config.JumpCost)
	config.RegenRate = math.max(0, config.RegenRate)
	config.IdleRegenMultiplier = math.max(1, config.IdleRegenMultiplier)
	config.RegenDelay = math.max(0, config.RegenDelay)
	config.WalkSpeed = math.max(0, config.WalkSpeed)
	config.SprintSpeed = math.max(config.WalkSpeed, config.SprintSpeed)
	config.DefaultJumpPower = math.max(0, config.DefaultJumpPower)
	config.ExhaustedThreshold = math.clamp(config.ExhaustedThreshold, 0, config.MaxStamina)
	config.MinMoveMagnitude = math.clamp(config.MinMoveMagnitude, 0, 1)

	return config
end

-- Retrieves the LocalPlayer's active Humanoid only if the character exists and is alive.
local function getActiveHumanoid(): Humanoid?
	local player = Players.LocalPlayer
	if not player then
		return nil
	end

	local character = player.Character
	if not character then
		return nil
	end

	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if not humanoid or humanoid.Health <= 0 then
		return nil
	end

	return humanoid
end

-- Creates a new isolated instance of StaminaController.
function StaminaController.new(customConfig: { [string]: any }?)
	local config = sanitizeConfig(customConfig)

	local self = setmetatable({}, StaminaController)
	self.Config = config
	self.Stamina = config.MaxStamina
	self.IsSprinting = false
	self.IsExhausted = false
	self.SprintInputHeld = false
	self.LastDrainTime = 0
	self.IsRunning = false
	self.Connections = {} :: { RBXScriptConnection }
	self.CharacterConnections = {} :: { RBXScriptConnection }
	self.Modifiers = {} :: { [string]: StaminaModifier }
	self.OnStaminaChanged = Instance.new("BindableEvent")
	self.OnExhaustedStateChanged = Instance.new("BindableEvent")

	return self
end

-- Fires the primary stamina signal so UI bars and visual effects can update in real time.
function StaminaController:EmitStaminaChanged()
	self.OnStaminaChanged:Fire(
		self.Stamina,
		self.Config.MaxStamina,
		self.IsExhausted,
		self.IsSprinting
	)
end

-- Updates the exhaustion flag and notifies listeners only when an actual state transition occurs.
function StaminaController:SetExhaustedState(exhausted: boolean)
	if self.IsExhausted == exhausted then
		return
	end

	self.IsExhausted = exhausted
	self.OnExhaustedStateChanged:Fire(exhausted)
end

-- Registers or overwrites a stamina modifier identified by a unique string ID.
function StaminaController:SetModifier(modifier: StaminaModifier)
	assert(type(modifier.Id) == "string" and #modifier.Id > 0, "StaminaModifier requires a valid non-empty Id.")

	self.Modifiers[modifier.Id] = {
		Id = modifier.Id,
		DrainMultiplier = modifier.DrainMultiplier,
		RegenMultiplier = modifier.RegenMultiplier,
		SpeedOverride = modifier.SpeedOverride,
		ExpiresAt = modifier.ExpiresAt,
	}
end

-- Manually removes an active modifier by its ID.
function StaminaController:RemoveModifier(modifierId: string)
	self.Modifiers[modifierId] = nil
end

-- Automatically removes expired modifiers using monotonic os.clock() timestamps.
function StaminaController:PruneExpiredModifiers(now: number)
	for id, modifier in pairs(self.Modifiers) do
		if modifier.ExpiresAt ~= nil and now >= modifier.ExpiresAt then
			self.Modifiers[id] = nil
		end
	end
end

-- Aggregates drain multipliers, regeneration multipliers, and the lowest active speed override.
function StaminaController:GetEffectiveMultipliers(): (number, number, number?)
	local drainMult = 1
	local regenMult = 1
	local speedOverride: number? = nil

	for _, modifier in pairs(self.Modifiers) do
		if modifier.DrainMultiplier ~= nil then
			drainMult *= math.max(0, modifier.DrainMultiplier)
		end
		if modifier.RegenMultiplier ~= nil then
			regenMult *= math.max(0, modifier.RegenMultiplier)
		end
		if modifier.SpeedOverride ~= nil then
			local clampedSpeed = math.max(0, modifier.SpeedOverride)
			speedOverride = if speedOverride ~= nil then math.min(speedOverride, clampedSpeed) else clampedSpeed
		end
	end

	return drainMult, regenMult, speedOverride
end

-- Checks whether the Humanoid's current physical state allows sprinting.
function StaminaController:IsStateAllowedToSprint(humanoid: Humanoid): boolean
	local state = humanoid:GetState()

	if state == Enum.HumanoidStateType.Swimming and not self.Config.AllowSprintWhileSwimming then
		return false
	end

	if state == Enum.HumanoidStateType.Climbing and not self.Config.AllowSprintWhileClimbing then
		return false
	end

	if state == Enum.HumanoidStateType.Seated or state == Enum.HumanoidStateType.Dead then
		return false
	end

	return true
end

-- Evaluates whether all conditions to start or maintain sprinting are currently met.
function StaminaController:CanSprint(humanoid: Humanoid?): boolean
	local activeHumanoid = humanoid or getActiveHumanoid()
	if not activeHumanoid then
		return false
	end

	if self.IsExhausted or self.Stamina <= 0 then
		return false
	end

	if activeHumanoid.MoveDirection.Magnitude <= self.Config.MinMoveMagnitude then
		return false
	end

	if not self:IsStateAllowedToSprint(activeHumanoid) then
		return false
	end

	return true
end

-- Synchronizes Humanoid WalkSpeed and jump capability with the current stamina state.
function StaminaController:ApplyHumanoidMovement(humanoid: Humanoid?)
	local activeHumanoid = humanoid or getActiveHumanoid()
	if not activeHumanoid then
		return
	end

	local _, _, speedOverride = self:GetEffectiveMultipliers()
	if speedOverride ~= nil then
		activeHumanoid.WalkSpeed = speedOverride
	elseif self.IsSprinting then
		activeHumanoid.WalkSpeed = self.Config.SprintSpeed
	else
		activeHumanoid.WalkSpeed = self.Config.WalkSpeed
	end

	-- Prevents jumping when jump stamina cost is enabled and the player lacks sufficient stamina.
	if self.Config.JumpCost > 0 then
		local canJump = not self.IsExhausted and self.Stamina >= self.Config.JumpCost
		if activeHumanoid.UseJumpPower then
			activeHumanoid.JumpPower = if canJump then self.Config.DefaultJumpPower else 0
		else
			activeHumanoid.JumpHeight = if canJump then 7.2 else 0
		end
	end
end

-- Consumes an instant amount of stamina (used for jumps, dodges, or active abilities).
function StaminaController:ConsumeStamina(amount: number): boolean
	if amount <= 0 then
		return true
	end

	if self.IsExhausted or self.Stamina < amount then
		return false
	end

	self.Stamina = math.max(0, self.Stamina - amount)
	self.LastDrainTime = os.clock()

	if self.Stamina <= 0 then
		self.IsSprinting = false
		self:SetExhaustedState(true)
	end

	self:ApplyHumanoidMovement()
	self:EmitStaminaChanged()
	return true
end

-- Directly restores stamina and clears exhaustion once the recovery threshold is reached.
function StaminaController:AddStamina(amount: number)
	if amount <= 0 then
		return
	end

	local previous = self.Stamina
	self.Stamina = math.min(self.Config.MaxStamina, self.Stamina + amount)

	if self.IsExhausted and self.Stamina >= self.Config.ExhaustedThreshold then
		self:SetExhaustedState(false)
	end

	if self.Stamina ~= previous then
		self:ApplyHumanoidMovement()
		self:EmitStaminaChanged()
	end
end

-- Returns normalized stamina progress between 0 and 1 for UI progress bars.
function StaminaController:GetStaminaRatio(): number
	return self.Stamina / self.Config.MaxStamina
end

-- Advances the stamina state machine every simulation frame via RunService.Heartbeat.
function StaminaController:Update(dt: number)
	if dt <= 0 then
		return
	end

	local now = os.clock()
	self:PruneExpiredModifiers(now)

	local humanoid = getActiveHumanoid()
	if not humanoid then
		self.IsSprinting = false
		return
	end

	local drainMult, regenMult = self:GetEffectiveMultipliers()
	local wantsSprint = self.SprintInputHeld
	local canSprintNow = wantsSprint and self:CanSprint(humanoid)

	if canSprintNow then
		-- Active sprinting: drain stamina proportionally to elapsed frame time.
		self.IsSprinting = true
		self.LastDrainTime = now

		local previous = self.Stamina
		local drainAmount = self.Config.DrainRate * drainMult * dt
		self.Stamina = math.max(0, self.Stamina - drainAmount)

		-- Trigger exhaustion once stamina reaches zero to prevent sprint spamming.
		if self.Stamina <= 0 then
			self.IsSprinting = false
			self:SetExhaustedState(true)
		end

		self:ApplyHumanoidMovement(humanoid)

		if self.Stamina ~= previous then
			self:EmitStaminaChanged()
		end
	else
		local stateChanged = false
		if self.IsSprinting then
			self.IsSprinting = false
			stateChanged = true
		end

		-- Regenerate stamina only after the configured delay since the last stamina expenditure.
		local elapsedSinceDrain = now - self.LastDrainTime
		if elapsedSinceDrain >= self.Config.RegenDelay and self.Stamina < self.Config.MaxStamina then
			local isIdle = humanoid.MoveDirection.Magnitude <= self.Config.MinMoveMagnitude
			local idleBonus = if isIdle then self.Config.IdleRegenMultiplier else 1
			local regenAmount = self.Config.RegenRate * regenMult * idleBonus * dt

			local previous = self.Stamina
			self.Stamina = math.min(self.Config.MaxStamina, self.Stamina + regenAmount)

			if self.IsExhausted and self.Stamina >= self.Config.ExhaustedThreshold then
				self:SetExhaustedState(false)
			end

			if self.Stamina ~= previous then
				stateChanged = true
			end
		end

		self:ApplyHumanoidMovement(humanoid)

		if stateChanged then
			self:EmitStaminaChanged()
		end
	end
end

-- Disconnects event listeners bound exclusively to the previous character model.
function StaminaController:ClearCharacterConnections()
	for _, conn in ipairs(self.CharacterConnections) do
		conn:Disconnect()
	end
	table.clear(self.CharacterConnections)
end

-- Sets up listeners on a newly spawned character to reset stamina and track jumping/death events.
function StaminaController:OnCharacterAdded(character: Model)
	self:ClearCharacterConnections()

	self.Stamina = self.Config.MaxStamina
	self.IsSprinting = false
	self.SprintInputHeld = false
	self:SetExhaustedState(false)

	local humanoid = character:WaitForChild("Humanoid", 5) :: Humanoid?
	if not humanoid then
		return
	end

	self:ApplyHumanoidMovement(humanoid)
	self:EmitStaminaChanged()

	-- Deduct jump stamina cost whenever the Humanoid initiates a jump.
	local jumpingConn = humanoid.Jumping:Connect(function(active: boolean)
		if active and self.Config.JumpCost > 0 then
			self:ConsumeStamina(self.Config.JumpCost)
		end
	end)
	table.insert(self.CharacterConnections, jumpingConn)

	-- Immediately clear movement flags upon character death.
	local diedConn = humanoid.Died:Connect(function()
		self.IsSprinting = false
		self.SprintInputHeld = false
		self:EmitStaminaChanged()
	end)
	table.insert(self.CharacterConnections, diedConn)
end

-- Binds the sprint key and optional mobile touch button through ContextActionService.
function StaminaController:BindInput()
	ContextActionService:BindAction(
		SPRINT_ACTION_NAME,
		function(_actionName: string, inputState: Enum.UserInputState, _inputObject: InputObject)
			if inputState == Enum.UserInputState.Begin then
				self.SprintInputHeld = true
			elseif inputState == Enum.UserInputState.End or inputState == Enum.UserInputState.Cancel then
				self.SprintInputHeld = false
			end
			return Enum.ContextActionResult.Pass
		end,
		self.Config.CreateMobileButton,
		self.Config.SprintKey
	)

	if self.Config.CreateMobileButton then
		ContextActionService:SetTitle(SPRINT_ACTION_NAME, "Sprint")
	end
end

-- Unbinds the sprint input action from ContextActionService.
function StaminaController:UnbindInput()
	ContextActionService:UnbindAction(SPRINT_ACTION_NAME)
end

-- Starts the main update loop, input bindings, and character lifecycle listeners.
function StaminaController:Start()
	if self.IsRunning then
		self:Stop()
	end

	self.IsRunning = true
	self:BindInput()

	local heartbeatConn = RunService.Heartbeat:Connect(function(dt: number)
		self:Update(dt)
	end)
	table.insert(self.Connections, heartbeatConn)

	local player = Players.LocalPlayer
	if player then
		if player.Character then
			task.defer(function()
				if self.IsRunning and player.Character then
					self:OnCharacterAdded(player.Character)
				end
			end)
		end

		local charAddedConn = player.CharacterAdded:Connect(function(character: Model)
			self:OnCharacterAdded(character)
		end)
		table.insert(self.Connections, charAddedConn)
	end
end

-- Stops the controller, disconnects active signals, and restores default movement values.
function StaminaController:Stop()
	self.IsRunning = false
	self:UnbindInput()
	self:ClearCharacterConnections()

	for _, conn in ipairs(self.Connections) do
		conn:Disconnect()
	end
	table.clear(self.Connections)

	self.IsSprinting = false
	self.SprintInputHeld = false

	local humanoid = getActiveHumanoid()
	if humanoid then
		humanoid.WalkSpeed = self.Config.WalkSpeed
		if humanoid.UseJumpPower then
			humanoid.JumpPower = self.Config.DefaultJumpPower
		end
	end
end

-- Completely destroys the controller and cleans up all BindableEvents from memory.
function StaminaController:Destroy()
	self:Stop()
	table.clear(self.Modifiers)
	self.OnStaminaChanged:Destroy()
	self.OnExhaustedStateChanged:Destroy()
end

return StaminaController
