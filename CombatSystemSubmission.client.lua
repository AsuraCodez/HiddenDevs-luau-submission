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
-- This is basically my small maid system. Instead of leaving connections and random instances everywhere
-- I put them in one table and clean them from one place when the character resets.
-- Makes it way less messy and stops old combat stuff from affecting the new character.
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
	-- Anything temporary gets stored here so I do not have to remember every connection manually.
	table.insert(self._maid, taskItem)
	return taskItem
end

function CombatRuntime:cleanup()
	-- Cleanup supports both connections and instances because this script creates both.
	-- Connections get disconnected and instances get destroyed if they are still in the game.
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
	-- Every hitbox gets a newer number.
	-- If another swing starts then the older hitbox can see it is outdated and stop running.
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
	-- Clamp keeps the bar safe even if stamina somehow goes below 0 or above max.
	local percent: number = math.clamp(currentStamina / maxStamina, 0, 1)

	-- Cancel the last bar tween first so fast clicks do not stack a bunch of tweens.
	-- Without this the ui can feel delayed because old tweens are still trying to finish.
	if runtime._staminaTween then
		runtime._staminaTween:Cancel()
	end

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
	-- I clone it instead of moving the original because the original in ReplicatedStorage should stay as the clean template.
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
			-- Tween the light down fast so the hit has a quick flash instead of just popping in and staying bright.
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
	-- CanQuery stays on because overlap checks need to be able to find parts inside it.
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
	-- Normal hit sound plays on the enemy.
	-- Crit sound plays from me so the last hit feels louder and heavier.
	local sound = (isCritical and criticalHitSound or hitSound):Clone()
	sound.Parent = isCritical and (getRootPart(character) or character) or targetPart
	sound:Play()
	sound.Ended:Once(function()
		sound:Destroy()
	end)
end

local function applyKnockback(targetHRP: BasePart, source: BasePart, force: number)
	-- Knockback is based on the direction from me to the target so enemies get pushed away naturally.
	-- If both parts are basically in the same spot, just use the attacker's look direction.
	local direction = targetHRP.Position - source.Position
	if direction.Magnitude < 0.001 then
		direction = source.CFrame.LookVector
	else
		direction = direction.Unit
	end

	-- I use LinearVelocity here because it gives a short push and is easy to clean up.
	-- Debris removes it after a tiny moment so the target does not keep flying forever.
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
	-- If the punch actually hits, this is where all the hit stuff happens.
	-- I keep the hit result in one function so sounds vfx knockback and server damage stay grouped together.
	spawnCombatVFX(targetPart)
	playHitSound(targetPart, isCritical)

	local knockbackForce = (comboIndex == 0 and FINISHER_KNOCKBACK) or NORMAL_KNOCKBACK
	local targetHRP = getRootPart(targetChar)
	if targetHRP then
		applyKnockback(targetHRP, source, knockbackForce)
	end

	--[[After the local effects play, I tell the server who got hit and how much damage this swing dealt.
	The client does the visuals fast so combat feels instant.
	But the server still has to check it for safety because the client should not be trusted by itself.]]
	combatRemote:FireServer(damage, targetChar, knockbackForce)
end

-- The hitbox starts following the arm right away.
-- The actual hit check waits a bit so the punch lands with the animation instead of on click.
-- This makes the timing feel more fair because the damage happens when the swing visually connects.
local function connectHitboxEvents(hitbox: Part, source: BasePart, damage: number, duration: number, activationDelay: number, isCritical: boolean)
	local alreadyHit: {[Model]: boolean} = {}

	--[[I give each hitbox a number so old ones can tell when they are not the newest anymore.
	This matters if another swing starts or the player respawns.
	It also helps stop delayed heartbeat logic from an old swing from randomly hitting later.]]
	local nonce = runtime:nextNonce()

	--[[This makes the box ignore my own character and itself.
	Without this it could find my body parts instead of only checking enemies.
	MaxParts is also limited so the check does not scan more than it needs to.]]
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
			-- A newer hitbox exists now so this old one should stop doing checks.
			connection:Disconnect()
			return
		end

		-- Update the hitbox every frame so it keeps following the swing.
		hitbox.CFrame = source.CFrame * CFrame.new(0, 0, -HITBOX_FORWARD_OFFSET)

		local elapsed = os.clock() - startTime
		if elapsed < activationDelay then
			return
		end

		-- I used overlap checks here because they were more consistent than touched for this.
		-- Touched can miss quick hits or fire weirdly but this checks the box directly every frame.
		local parts = Workspace:GetPartBoundsInBox(hitbox.CFrame, hitbox.Size, overlapParams)
		for _, part in ipairs(parts) do
			local targetChar = part:FindFirstAncestorOfClass("Model")
			local targetHumanoid = targetChar and targetChar:FindFirstChildWhichIsA("Humanoid")
			local hasHitbox = targetChar and targetChar:FindFirstChild("hitbox")

			--[[I save the character after it gets hit once by this swing.
			That way one punch does not damage the same person again from another body part.]]
			if targetChar and targetHumanoid and targetHumanoid.Health > 0 and hasHitbox and not alreadyHit[targetChar] then
				alreadyHit[targetChar] = true
				handleValidHit(targetChar, part, source, damage, isCritical)
			end
		end

		if elapsed >= activationDelay + duration then
			-- Once the active frames are over the hitbox should stop checking completely.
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
	-- If the player waits too long, the combo goes back to the first index.
	-- I run this in the background so the combo can reset even when the player is not clicking.
	while true do
		if comboIndex > 0 and (os.clock() - lastAttackTime >= comboResetDelay) then
			comboIndex = 0
		end

		task.wait(0.1)
	end
end)

task.spawn(function()
	--[[Stamina waits a bit before coming back.
	That way I can not just spam hits and regen at the same time.
	It makes the player actually pace attacks instead of mashing forever.]]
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
		-- Small fade so the combo does not snap back too hard between animations.
		anim:Play(0.05, 1, 1)
	end

	return anim
end

local function playSwingSound()
	-- Clone the sound so repeated swings can overlap without cutting each other off.
	local swing = swingSound:Clone()
	swing.Parent = getRootPart(character) or character
	swing:Play()
	swing.Ended:Once(function()
		swing:Destroy()
	end)
end

local function applyCameraShake()
	-- a tiny camera shake on every hit, kept small so its not an inconvenience
	-- It just adds impact to the punch without making the camera annoying.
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
	-- Only the finisher gets this because zooming every punch would feel too much.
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
	-- All the checks for whether the player can attack go through here thats pretty much all it does.
	-- Keeping it in one function makes the input code cleaner and easier to change later.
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
	-- This picks the damage timing and recovery for the current combo step.
	-- Since comboIndex starts at 0 I add 1 when reading arrays.
	local damage = NORMAL_DAMAGE
	local isCritical = false
	local startup = HITBOX_STARTUP[comboIndex + 1] or HITBOX_STARTUP[#HITBOX_STARTUP]
	local recovery = ATTACK_RECOVERY[comboIndex + 1] or ATTACK_RECOVERY[#ATTACK_RECOVERY]

	-- Startup is when the hit turns on.
	--[[Recovery is how long the player has to wait before starting the next swing.
	comboIndex starts at 0, so 2 is the third heavy hit in the combo.
	That last hit gets more damage and stronger feedback so the combo has a real finisher.]]
	if comboIndex == 2 then
		damage = CRITICAL_DAMAGE
		isCritical = true
	end

	return damage, startup, recovery, isCritical
end

local function getAttackRecovery(animationTrack: AnimationTrack?, fallbackRecovery: number): number
	local recovery = fallbackRecovery

	-- This makes sure the next swing does not start before the current one's animation and sounds are done.
	-- I take the biggest time because recovery should respect the longest thing still playing.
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
	-- The hitbox has its own startup delay so creating it before the animation is fine.
	createHitbox(arm, damage, HITBOX_LIFETIME, startup, isCritical)
	local currentAnimation = playAttackAnimation(comboIndex)
	playSwingSound()
	applyCameraShake()

	-- This moves the combo to the next punch.
	-- After the third punch, % 3 sends it back to the first one.
	-- Modulo keeps it simple instead of writing extra if statements for the reset.
	comboIndex = (comboIndex + 1) % 3

	task.wait(getAttackRecovery(currentAnimation, recoveryFallback))

	attackCooldown = false
end)

updateStaminaUI()

-- Made by Aether :)
-- script handles stuff like stamina, combos, hitboxes, sounds, and camera effects.
