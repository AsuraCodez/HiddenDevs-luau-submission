--!strict

-- services
local UserInputService: UserInputService = game:GetService("UserInputService")
local Debris: Debris = game:GetService("Debris")
local TweenService: TweenService = game:GetService("TweenService")
local ReplicatedStorage: ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players: Players = game:GetService("Players")
local Workspace: Workspace = game:GetService("Workspace")
local RunService: RunService = game:GetService("RunService")

-- assets / remotes
local combatRemote: RemoteEvent = ReplicatedStorage.Remotes:WaitForChild("combatRemote")
local animationsFolder: Folder = ReplicatedStorage:WaitForChild("Animations")
local soundsFolder: Folder = ReplicatedStorage:WaitForChild("Sounds")
local vfxTemplate: Model? = ReplicatedStorage:WaitForChild("VFX"):FindFirstChild("CombatVfx")

-- local player refs
local player: Player = Players.LocalPlayer
local character: Model = player.Character or player.CharacterAdded:Wait()
local humanoid: Humanoid = character:WaitForChild("Humanoid")
local animator: Animator = humanoid:WaitForChild("Animator")

-- animations
local m1Anim: AnimationTrack = animator:LoadAnimation(animationsFolder:WaitForChild("m1"))
local m2Anim: AnimationTrack = animator:LoadAnimation(animationsFolder:WaitForChild("m2"))
local m3Anim: AnimationTrack = animator:LoadAnimation(animationsFolder:WaitForChild("m3"))

-- sounds
local swingSound: Sound = soundsFolder:WaitForChild("Swing")
local hitSound: Sound = soundsFolder:WaitForChild("Hit")
local criticalHitSound: Sound = soundsFolder:WaitForChild("criticalHit")

-- stamina
local maxStamina: number = 100
local currentStamina: number = maxStamina
local staminaRegenRate: number = 10
local staminaDrain: number = 5

-- stamina ui
local staminaGui: ScreenGui = player:WaitForChild("PlayerGui"):WaitForChild("StaminaGui")
local staminaFrame: Frame = staminaGui:WaitForChild("StaminaFrame")
local staminaBar: Frame = staminaFrame:WaitForChild("StaminaBar")
local percentageLabel: TextLabel = staminaFrame:WaitForChild("Percentage")

-- combo state
local attackCooldown: boolean = false
local comboIndex: number = 0
local comboResetDelay: number = 1.5
local lastAttackTime: number = 0

local HITBOX_SIZE = Vector3.new(4, 5, 4)
local HITBOX_FORWARD_OFFSET = 2.5
local HITBOX_LIFETIME = 0.2
local HITBOX_STARTUP = {0.28, 0.3, 0.2}
local ATTACK_RECOVERY = {0.72, 0.76, 0.95}
local NORMAL_DAMAGE = 15
local CRITICAL_DAMAGE = 30
local NORMAL_KNOCKBACK = 50
local FINISHER_KNOCKBACK = 100
local CAMERA_DEFAULT_FOV = 80
local CAMERA_CRIT_FOV = 70
local REGEN_DELAY = 1.75

-- I keep temp stuff in here so it can all be cleaned up on respawn.
-- That stops old hitbox connections and bar tweens from carrying over to the new character.
type CombatRuntime = {
	_maid: {RBXScriptConnection | Instance},
	_hitboxNonce: number,
	_staminaTween: Tween?,
	add: (self: CombatRuntime, taskItem: RBXScriptConnection | Instance) -> RBXScriptConnection | Instance,
	cleanup: (self: CombatRuntime) -> (),
	nextNonce: (self: CombatRuntime) -> number,
}

local CombatRuntime = {}
CombatRuntime.__index = CombatRuntime

function CombatRuntime.new(): CombatRuntime
	return setmetatable({
		_maid = {},
		_hitboxNonce = 0,
		_staminaTween = nil,
	}, CombatRuntime) :: any
end

function CombatRuntime:add(taskItem: RBXScriptConnection | Instance): RBXScriptConnection | Instance
	table.insert(self._maid, taskItem)
	return taskItem
end

function CombatRuntime:cleanup()
	for _, taskItem in ipairs(self._maid) do
		if typeof(taskItem) == "RBXScriptConnection" then
			if taskItem.Connected then
				taskItem:Disconnect()
			end
		elseif taskItem.Parent ~= nil then
			taskItem:Destroy()
		end
	end

	table.clear(self._maid)

	if self._staminaTween then
		self._staminaTween:Cancel()
		self._staminaTween = nil
	end
end

function CombatRuntime:nextNonce(): number
	self._hitboxNonce += 1
	return self._hitboxNonce
end

local runtime = CombatRuntime.new()

local function getRootPart(model: Model): BasePart?
	return model:FindFirstChild("HumanoidRootPart") :: BasePart?
end

-- When the player respawns, these old references are useless.
-- I refresh everything here so the combat code keeps using the current character.
local function refreshCharacterReferences(newCharacter: Model)
	character = newCharacter
	humanoid = character:WaitForChild("Humanoid")
	animator = humanoid:WaitForChild("Animator")

	m1Anim = animator:LoadAnimation(animationsFolder:WaitForChild("m1"))
	m2Anim = animator:LoadAnimation(animationsFolder:WaitForChild("m2"))
	m3Anim = animator:LoadAnimation(animationsFolder:WaitForChild("m3"))
end

local function onCharacterAdded(newCharacter: Model)
	-- Clear old temp state first, then hook the script back into the new character.
	runtime:cleanup()
	refreshCharacterReferences(newCharacter)

	currentStamina = maxStamina
	attackCooldown = false
	comboIndex = 0
	lastAttackTime = 0

	staminaGui.Enabled = true
	staminaFrame.Visible = true
end

if player.Character then
	onCharacterAdded(player.Character)
end

player.CharacterAdded:Connect(onCharacterAdded)

local function updateStaminaUI()
	local percent: number = math.clamp(currentStamina / maxStamina, 0, 1)

	if runtime._staminaTween then
		runtime._staminaTween:Cancel()
	end

	-- Cancel the last bar tween first so fast clicks do not stack a bunch of tweens.
	runtime._staminaTween = TweenService:Create(
		staminaBar,
		TweenInfo.new(0.2, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
		{Size = UDim2.new(percent, 0, 1, 0)}
	)

	runtime._staminaTween:Play()
	percentageLabel.Text = string.format("%d%%", math.floor(percent * 100 + 0.5))
end

local function getSwingArm(index: number): BasePart
	-- The combo swaps arms on hit 2, then goes back to the right arm for the finisher.
	if index == 1 then
		return character:WaitForChild("Left Arm") :: BasePart
	end

	return character:WaitForChild("Right Arm") :: BasePart
end

local function spawnCombatVFX(targetPart: BasePart)
	if not vfxTemplate then
		return
	end

	-- I only spawn this on a real hit so the effect shows up at the contact point.
	local vfxClone = vfxTemplate:Clone()

	if vfxClone:IsA("Model") then
		vfxClone:PivotTo(targetPart.CFrame)
	else
		(vfxClone :: any).CFrame = targetPart.CFrame
	end

	vfxClone.Parent = Workspace

	for _, descendant in ipairs(vfxClone:GetDescendants()) do
		if descendant:IsA("ParticleEmitter") then
			descendant:Emit(18)
		elseif descendant:IsA("Beam") then
			descendant.Enabled = true
		elseif descendant:IsA("PointLight") then
			local flash = TweenService:Create(
				descendant,
				TweenInfo.new(0.18, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
				{Brightness = descendant.Brightness * 0.35}
			)
			flash:Play()
		end
	end

	Debris:AddItem(vfxClone, 1)
end

local function createBaseHitbox(source: BasePart): Part
	-- This box is only here for hit checks.
	-- It stays invisible and does not interfere with physics.
	local hitbox = Instance.new("Part")
	hitbox.Name = "ClientHitbox"
	hitbox.Size = HITBOX_SIZE
	hitbox.Transparency = 1
	hitbox.CanCollide = false
	hitbox.CanTouch = false
	hitbox.CanQuery = true
	hitbox.Anchored = true
	hitbox.Massless = true
	hitbox.Color = Color3.fromRGB(255, 3, 3)

	-- Put the box in front of the hand instead of in the middle of the character.
	hitbox.CFrame = source.CFrame * CFrame.new(0, 0, -HITBOX_FORWARD_OFFSET)
	hitbox.Parent = Workspace

	return hitbox
end

local function playHitSound(targetPart: BasePart, isCritical: boolean)
	-- Normal hit sound comes from the target.
	-- Crit sound so the last hit feels heavier.
	local sound = (isCritical and criticalHitSound or hitSound):Clone()
	sound.Parent = isCritical and (getRootPart(character) or character) or targetPart
	sound:Play()
	sound.Ended:Once(function()
		sound:Destroy()
	end)
end

local function applyKnockback(targetHRP: BasePart, source: BasePart, force: number)
	-- If both parts are basically in the same spot, just use the attacker's look direction.
	local direction = targetHRP.Position - source.Position
	if direction.Magnitude < 0.001 then
		direction = source.CFrame.LookVector
	else
		direction = direction.Unit
	end

	-- I use LinearVelocity here because it gives a short push and is easy to clean up.
	local linearVelocity = Instance.new("LinearVelocity")
	local attachment = Instance.new("Attachment")
	attachment.Parent = targetHRP

	linearVelocity.Attachment0 = attachment
	linearVelocity.MaxForce = math.huge
	linearVelocity.RelativeTo = Enum.ActuatorRelativeTo.World
	linearVelocity.VectorVelocity = (direction * force) + Vector3.new(0, force * 0.18, 0)
	linearVelocity.Parent = targetHRP

	Debris:AddItem(linearVelocity, 0.18)
	Debris:AddItem(attachment, 0.18)
end

local function handleValidHit(targetChar: Model, targetPart: BasePart, source: BasePart, damage: number, isCritical: boolean)
	-- One landed hit handles all the local feedback from one place.
	spawnCombatVFX(targetPart)
	playHitSound(targetPart, isCritical)

	local knockbackForce = (comboIndex == 0 and FINISHER_KNOCKBACK) or NORMAL_KNOCKBACK
	local targetHRP = getRootPart(targetChar)
	if targetHRP then
		applyKnockback(targetHRP, source, knockbackForce)
	end

	-- The client asks for damage here so the hit feels instant.
	-- The server should still be the one that fully validates it.
	combatRemote:FireServer(damage, targetChar, knockbackForce)
end

-- The hitbox starts following the arm right away.
-- The actual hit check waits a bit so the punch lands with the animation instead of on click.
local function connectHitboxEvents(hitbox: Part, source: BasePart, damage: number, duration: number, activationDelay: number, isCritical: boolean)
	local alreadyHit: {[Model]: boolean} = {}
	local nonce = runtime:nextNonce()

	-- Ignore the local player and the hitbox part itself.
	local overlapParams = OverlapParams.new()
	overlapParams.FilterType = Enum.RaycastFilterType.Exclude
	overlapParams.FilterDescendantsInstances = {character, hitbox}
	overlapParams.MaxParts = 20

	local startTime = os.clock()
	local connection: RBXScriptConnection

	connection = RunService.Heartbeat:Connect(function()
		if hitbox.Parent == nil then
			connection:Disconnect()
			return
		end

		if nonce ~= runtime._hitboxNonce then
			connection:Disconnect()
			return
		end

		-- Update the hitbox every frame so it keeps following the swing.
		hitbox.CFrame = source.CFrame * CFrame.new(0, 0, -HITBOX_FORWARD_OFFSET)

		local elapsed = os.clock() - startTime
		if elapsed < activationDelay then
			return
		end

		-- I used overlap checks here because they were more consistent than Touched for this.
		local parts = Workspace:GetPartBoundsInBox(hitbox.CFrame, hitbox.Size, overlapParams)
		for _, part in ipairs(parts) do
			local targetChar = part:FindFirstAncestorOfClass("Model")
			local targetHumanoid = targetChar and targetChar:FindFirstChildWhichIsA("Humanoid")
			local hasHitbox = targetChar and targetChar:FindFirstChild("hitbox")

			-- Stops one swing from hitting the same target more than once.
			if targetChar and targetHumanoid and targetHumanoid.Health > 0 and hasHitbox and not alreadyHit[targetChar] then
				alreadyHit[targetChar] = true
				handleValidHit(targetChar, part, source, damage, isCritical)
			end
		end

		if elapsed >= activationDelay + duration then
			connection:Disconnect()
		end
	end)

	runtime:add(connection)
end

local function createHitbox(source: BasePart, damage: number, duration: number, activationDelay: number, isCritical: boolean)
	local hitbox = createBaseHitbox(source)
	connectHitboxEvents(hitbox, source, damage, duration, activationDelay, isCritical)
	-- Remove the hitbox after its startup and active time are over.
	Debris:AddItem(hitbox, activationDelay + duration)
end

task.spawn(function()
	-- If the player waits too long, the combo goes back to the first hit.
	while true do
		if comboIndex > 0 and (os.clock() - lastAttackTime >= comboResetDelay) then
			comboIndex = 0
		end

		task.wait(0.1)
	end
end)

task.spawn(function()
	-- Stamina does not start coming back right away after an attack.
	while true do
		local timeSinceLastAttack = os.clock() - lastAttackTime

		if currentStamina < maxStamina and timeSinceLastAttack >= REGEN_DELAY then
			currentStamina = math.min(currentStamina + 1, maxStamina)
			updateStaminaUI()
			task.wait(1 / staminaRegenRate)
		else
			task.wait(0.1)
		end
	end
end)

local function playAttackAnimation(index: number)
	local anims = {m1Anim, m2Anim, m3Anim}
	local anim = anims[index + 1]
	if anim then
		-- Small fade so the combo does not snap too hard between animations.
		anim:Play(0.05, 1, 1)
	end

	return anim
end

local function playSwingSound()
	local swing = swingSound:Clone()
	swing.Parent = getRootPart(character) or character
	swing:Play()
	swing.Ended:Once(function()
		swing:Destroy()
	end)
end

local function applyCameraShake()
	-- Kept this small since it happens on every swing.
	local camBump = TweenService:Create(
		humanoid,
		TweenInfo.new(0.05, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
		{CameraOffset = Vector3.new(0, 0, -0.5)}
	)
	camBump:Play()

	task.delay(0.05, function()
		local resetCam = TweenService:Create(
			humanoid,
			TweenInfo.new(0.075, Enum.EasingStyle.Quad, Enum.EasingDirection.In),
			{CameraOffset = Vector3.zero}
		)
		resetCam:Play()
	end)
end

local function applyCameraZoom()
	local camera = Workspace.CurrentCamera
	if not camera then
		return
	end

	-- The last hit gets a stronger camera cue so it stands out more.
	local camZoom = TweenService:Create(
		camera,
		TweenInfo.new(0.3, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
		{FieldOfView = CAMERA_CRIT_FOV}
	)
	camZoom:Play()

	task.delay(0.3, function()
		local resetZoom = TweenService:Create(
			camera,
			TweenInfo.new(0.3, Enum.EasingStyle.Quad, Enum.EasingDirection.In),
			{FieldOfView = CAMERA_DEFAULT_FOV}
		)
		resetZoom:Play()
	end)
end

local function canAttack(input: InputObject, gameProcessed: boolean): boolean
	-- All the checks for whether the player can attack go through here.
	if gameProcessed then
		return false
	end

	if input.UserInputType ~= Enum.UserInputType.MouseButton1 then
		return false
	end

	if attackCooldown then
		return false
	end

	if currentStamina < staminaDrain then
		return false
	end

	if humanoid.Health <= 0 then
		return false
	end

	return true
end

local function getAttackData()
	local damage = NORMAL_DAMAGE
	local isCritical = false
	local startup = HITBOX_STARTUP[comboIndex + 1] or HITBOX_STARTUP[#HITBOX_STARTUP]
	local recovery = ATTACK_RECOVERY[comboIndex + 1] or ATTACK_RECOVERY[#ATTACK_RECOVERY]

	-- Startup is when the hit turns on.
	-- Recovery is how long the player has to wait before starting the next swing.
	if comboIndex == 2 then
		damage = CRITICAL_DAMAGE
		isCritical = true
	end

	return damage, startup, recovery, isCritical
end

local function getAttackRecovery(animationTrack: AnimationTrack?, fallbackRecovery: number): number
	local recovery = fallbackRecovery

	-- This makes sure the next swing does not start before the current one looks and sounds done.
	if animationTrack and animationTrack.Length > 0 then
		recovery = math.max(recovery, animationTrack.Length)
	end

	if swingSound.TimeLength > 0 then
		recovery = math.max(recovery, swingSound.TimeLength * 0.9)
	end

	return recovery
end

UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessed: boolean)
	if not canAttack(input, gameProcessed) then
		return
	end

	-- Spend stamina right away and lock the combo until this swing finishes.
	attackCooldown = true
	lastAttackTime = os.clock()

	currentStamina -= staminaDrain
	updateStaminaUI()

	local arm = getSwingArm(comboIndex)
	local damage, startup, recoveryFallback, isCritical = getAttackData()

	if isCritical then
		applyCameraZoom()
	end

	-- Set up the hit timing first, then play the swing, then wait out recovery.
	createHitbox(arm, damage, HITBOX_LIFETIME, startup, isCritical)
	local currentAnimation = playAttackAnimation(comboIndex)
	playSwingSound()
	applyCameraShake()

	comboIndex = (comboIndex + 1) % 3

	task.wait(getAttackRecovery(currentAnimation, recoveryFallback))

	attackCooldown = false
end)

updateStaminaUI()

-- Made by Aether :)
-- This script fought back a few times, but it lost.
