--[[
	SmartAnimation (ModuleScript, works on server AND client)
	Put in ReplicatedStorage (e.g. ReplicatedStorage.Shared.Modules.SmartAnimation)

	One place to play, stop, pause, resume, blend and sequence animations on
	any rig. Tracks are loaded ONCE and cached per Animator, bad input never
	errors (it warns once and returns nil/false), and everything is cleaned up
	automatically when a character or rig is destroyed.

	A "target" can be a Player, a character Model, a Humanoid, an
	AnimationController or an Animator. An "animation" can be an Animation
	instance, an id string ("rbxassetid://123") or a plain number (123).

	---------------------------------------------------------------------------
	QUICK START

		local SmartAnimation = require(game.ReplicatedStorage.Shared.Modules.SmartAnimation)

		-- Play (returns the AnimationTrack, or nil if something was invalid)
		local track = SmartAnimation.Play(character, 1234567890, {
			FadeTime = 0.15,
			Speed = 1,
			Looped = false,
			Priority = Enum.AnimationPriority.Action,
		})

		SmartAnimation.Pause(character, 1234567890)
		SmartAnimation.Resume(character, 1234567890)
		SmartAnimation.Stop(character, 1234567890, 0.2)
		SmartAnimation.StopAll(character)

		-- Groups: only ONE animation per group plays, the old one fades out.
		-- Great for emotes, weapon actions, stances, etc. (acts as a crossfade)
		SmartAnimation.Play(character, SwingId, { Group = "Action" })
		SmartAnimation.Play(character, BlockId, { Group = "Action" }) -- swing fades out

		-- Animation markers + finish callback
		SmartAnimation.Play(character, SwingId, {
			Markers = { Hit = function(param) print("hit frame", param) end },
			OnFinished = function(track) print("done") end,
		})

		-- Yield until it ends (returns true if it ended, false if it timed out)
		local finished = SmartAnimation.PlayAndWait(character, EatId)

		-- Auto-stop a looping animation after 3 seconds
		SmartAnimation.Play(character, ChopId, { Looped = true, Duration = 3 })

		-- Chain animations one after another
		local seq = SmartAnimation.PlaySequence(character, { EquipId, SwingId, SheatheId })
		seq.Cancel()

		-- Preload before the player needs them (yields)
		SmartAnimation.Preload({ SwingId, BlockId, EatId })
	---------------------------------------------------------------------------

	PLAY OPTIONS
		FadeTime      seconds to fade in (and to fade others out). Default Config.DefaultFadeTime
		Weight        0+ , default 1
		Speed         default 1 (negative plays backwards)
		Looped        overrides the animation's own looped setting
		Priority      Enum.AnimationPriority override
		TimePosition  start the animation from this many seconds in
		Duration      auto-stop after this many seconds (real time)
		Group         string, only one track per group plays at once
		StopOthers    true = fade out every other animation this service is playing
		Restart       true = restart from the beginning if it is already playing
		Markers       { MarkerName = function(param) end }
		OnFinished    function(track), runs when the track has fully stopped
		Timeout       (PlayAndWait only) max seconds to wait

	NOTES
		* Play animations for the LOCAL player's character on the client, they
		  replicate to everyone. Play NPC / rig animations on the server.
		* If the animation is already playing, Play just updates speed/weight
		  instead of restarting it (use Restart = true to restart).
		* Pause freezes a track in place (speed 0) and remembers its speed.
]]

local ContentProvider = game:GetService("ContentProvider")

local SmartAnimation = {}

export type Target = Model | Humanoid | AnimationController | Animator | Player
export type AnimationRef = Animation | string | number
export type PlayOptions = {
	FadeTime: number?,
	Weight: number?,
	Speed: number?,
	Looped: boolean?,
	Priority: Enum.AnimationPriority?,
	TimePosition: number?,
	Duration: number?,
	Group: string?,
	StopOthers: boolean?,
	Restart: boolean?,
	Markers: { [string]: (string?) -> () }?,
	OnFinished: ((AnimationTrack) -> ())?,
	Timeout: number?,
}

--------------------------------------------------------------------------------
-- Config
--------------------------------------------------------------------------------

SmartAnimation.Config = {
	DefaultFadeTime = 0.1,
	MaxCachedTracksPerAnimator = 48, -- least recently used idle tracks get unloaded
	DefaultWaitTimeout = 30, -- PlayAndWait gives up after this many seconds
	Warnings = true,
}

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------

local warned = {}
local function warnOnce(key: string, message: string)
	if not SmartAnimation.Config.Warnings or warned[key] then
		return
	end
	warned[key] = true
	warn("[SmartAnimation] " .. message)
end

local function isNumber(value): boolean
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function numberOr(value, default: number): number
	if isNumber(value) then
		return value
	end
	return default
end

local function fadeOr(value): number
	return math.max(numberOr(value, SmartAnimation.Config.DefaultFadeTime), 0)
end

-- Turns an Animation / number / string into a normalised id string
local function normalizeId(animation): string?
	local raw
	local kind = typeof(animation)

	if kind == "Instance" then
		if not animation:IsA("Animation") then
			warnOnce("notanim", "Expected an Animation instance, got " .. animation.ClassName)
			return nil
		end
		raw = animation.AnimationId
	elseif kind == "number" then
		if not isNumber(animation) then
			return nil
		end
		raw = string.format("%.0f", animation)
	elseif kind == "string" then
		raw = animation
	else
		warnOnce("badtype" .. kind, "Animation must be an Animation, string or number, got " .. kind)
		return nil
	end

	if raw == "" or raw == "0" then
		warnOnce("emptyid", "Animation has an empty AnimationId")
		return nil
	end
	if string.match(raw, "^%d+$") then
		return "rbxassetid://" .. raw
	end
	return raw
end

-- One shared, unparented Animation instance per id
local animationInstances: { [string]: Animation } = {}
local function getAnimationInstance(id: string): Animation
	local animation = animationInstances[id]
	if not animation then
		animation = Instance.new("Animation")
		animation.AnimationId = id
		animationInstances[id] = animation
	end
	return animation
end

-- Turns any supported target into its Animator
local function resolveAnimator(target, create: boolean): Animator?
	if typeof(target) ~= "Instance" then
		return nil
	end
	if target:IsA("Animator") then
		return target
	end
	if target:IsA("Player") then
		target = target.Character
		if not target then
			return nil
		end
	end
	if target:IsA("Model") then
		local rig = target:FindFirstChildOfClass("Humanoid") or target:FindFirstChildOfClass("AnimationController")
		if not rig then
			return nil
		end
		target = rig
	end
	if target:IsA("Humanoid") or target:IsA("AnimationController") then
		local animator = target:FindFirstChildOfClass("Animator")
		if not animator and create and target:IsDescendantOf(game) then
			animator = Instance.new("Animator")
			animator.Parent = target
		end
		return animator
	end
	return nil
end

--------------------------------------------------------------------------------
-- Per-animator state
--------------------------------------------------------------------------------

local states = {}

local function clearSessionConnections(entry)
	for _, connection in entry.Conns do
		connection:Disconnect()
	end
	table.clear(entry.Conns)
end

local function destroyEntry(entry)
	clearSessionConnections(entry)
	for _, connection in entry.Permanent do
		connection:Disconnect()
	end
	table.clear(entry.Permanent)
	entry.DurationToken += 1
	pcall(function()
		entry.Track:Stop(0)
		entry.Track:Destroy()
	end)
end

local function removeEntry(state, id: string)
	local entry = state.Tracks[id]
	if not entry then
		return
	end
	state.Tracks[id] = nil
	state.Count -= 1
	if entry.Group and state.Groups[entry.Group] == entry then
		state.Groups[entry.Group] = nil
	end
	destroyEntry(entry)
end

local function cleanupState(animator: Animator)
	local state = states[animator]
	if not state then
		return
	end
	states[animator] = nil
	for _, connection in state.Connections do
		connection:Disconnect()
	end
	for _, entry in state.Tracks do
		destroyEntry(entry)
	end
	table.clear(state.Tracks)
	table.clear(state.Groups)
	state.Count = 0
end

local function getState(animator: Animator)
	local state = states[animator]
	if state then
		return state
	end

	state = {
		Animator = animator,
		Tracks = {}, -- [id] = entry
		Groups = {}, -- [groupName] = entry
		Count = 0,
		Connections = {},
	}
	states[animator] = state

	table.insert(
		state.Connections,
		animator.Destroying:Connect(function()
			cleanupState(animator)
		end)
	)
	table.insert(
		state.Connections,
		animator.AncestryChanged:Connect(function()
			if not animator:IsDescendantOf(game) then
				cleanupState(animator)
			end
		end)
	)

	return state
end

local function evictIfNeeded(state)
	if state.Count < SmartAnimation.Config.MaxCachedTracksPerAnimator then
		return
	end
	local oldestId, oldestTime = nil, math.huge
	for id, entry in state.Tracks do
		if not entry.Track.IsPlaying and entry.LastUsed < oldestTime then
			oldestId, oldestTime = id, entry.LastUsed
		end
	end
	if oldestId then
		removeEntry(state, oldestId)
	end
end

local function onEnded(entry)
	-- If it was restarted before the old Ended event arrived, leave the new play alone
	if entry.Track.IsPlaying then
		return
	end

	clearSessionConnections(entry)
	entry.Paused = false

	local state = entry.State
	if entry.Group and state.Groups[entry.Group] == entry then
		state.Groups[entry.Group] = nil
	end
	entry.Group = nil

	local callback = entry.OnFinished
	entry.OnFinished = nil
	if callback then
		task.spawn(callback, entry.Track)
	end
end

local function getEntry(state, id: string, create: boolean)
	local entry = state.Tracks[id]
	if entry then
		entry.LastUsed = os.clock()
		return entry
	end
	if not create then
		return nil
	end

	evictIfNeeded(state)

	local ok, track = pcall(function()
		return state.Animator:LoadAnimation(getAnimationInstance(id))
	end)
	if not ok or not track then
		warnOnce("load" .. id, "Could not load animation " .. id)
		return nil
	end

	entry = {
		Id = id,
		Track = track,
		State = state,
		LastUsed = os.clock(),
		Paused = false,
		PausedSpeed = 1,
		DurationToken = 0,
		Group = nil,
		OnFinished = nil,
		Conns = {}, -- per-play connections (markers)
		Permanent = {}, -- live as long as the track does
	}
	table.insert(
		entry.Permanent,
		track.Ended:Connect(function()
			onEnded(entry)
		end)
	)

	state.Tracks[id] = entry
	state.Count += 1
	return entry
end

-- Finds (and optionally creates) the cache entry for target + animation
local function findEntry(target, animation, create: boolean)
	local animator = resolveAnimator(target, create)
	if not animator then
		return nil, nil
	end
	local id = normalizeId(animation)
	if not id then
		return nil, nil
	end

	local state = states[animator]
	if not state then
		if not create then
			return nil, nil
		end
		state = getState(animator)
	end
	return getEntry(state, id, create), state
end

local function stateFor(target)
	local animator = resolveAnimator(target, false)
	return animator and states[animator] or nil
end

local function stopEntry(entry, fadeTime: number)
	entry.DurationToken += 1
	entry.Track:Stop(fadeTime)
end

local function scheduleDuration(entry, duration: number, fadeTime: number)
	entry.DurationToken += 1
	local token = entry.DurationToken
	task.delay(duration, function()
		if entry.DurationToken == token and entry.Track.IsPlaying then
			entry.Track:Stop(fadeTime)
		end
	end)
end

local function setTimePosition(track: AnimationTrack, position: number)
	if track.Length > 0 then
		track.TimePosition = math.clamp(position, 0, track.Length)
		return
	end
	-- The animation hasn't finished loading yet, wait for its length
	task.spawn(function()
		local deadline = os.clock() + 5
		while track.Length <= 0 and os.clock() < deadline do
			task.wait()
		end
		if track.IsPlaying and track.Length > 0 then
			track.TimePosition = math.clamp(position, 0, track.Length)
		end
	end)
end

-- Yields until the track ends. Returns true if it ended, false on timeout.
local function waitForEnd(track: AnimationTrack, timeout: number): boolean
	local thread = coroutine.running()
	local resolved = false
	local connection

	local function finish(completed: boolean)
		if resolved then
			return
		end
		resolved = true
		connection:Disconnect()
		task.spawn(thread, completed)
	end

	connection = track.Ended:Connect(function()
		finish(true)
	end)
	task.delay(timeout, finish, false)

	return coroutine.yield()
end

--------------------------------------------------------------------------------
-- Loading
--------------------------------------------------------------------------------

-- Loads (and caches) a track without playing it. Returns the AnimationTrack.
function SmartAnimation.Load(target: Target, animation: AnimationRef): AnimationTrack?
	local animator = resolveAnimator(target, true)
	if not animator or not animator:IsDescendantOf(game) then
		return nil
	end
	local entry = findEntry(animator, animation, true)
	return entry and entry.Track or nil
end

-- Returns the cached track if it exists. Never loads anything.
function SmartAnimation.GetTrack(target: Target, animation: AnimationRef): AnimationTrack?
	local entry = findEntry(target, animation, false)
	return entry and entry.Track or nil
end

-- Downloads animation assets ahead of time so the first Play isn't delayed. Yields.
function SmartAnimation.Preload(animations: { AnimationRef })
	local instances = {}
	for _, animation in animations do
		local id = normalizeId(animation)
		if id then
			table.insert(instances, getAnimationInstance(id))
		end
	end
	if #instances == 0 then
		return
	end
	local ok = pcall(function()
		ContentProvider:PreloadAsync(instances)
	end)
	if not ok then
		warnOnce("preload", "PreloadAsync failed")
	end
end

-- Unloads one cached track (stops it first).
function SmartAnimation.Unload(target: Target, animation: AnimationRef): boolean
	local entry, state = findEntry(target, animation, false)
	if not entry then
		return false
	end
	removeEntry(state, entry.Id)
	return true
end

-- Stops and unloads everything cached for a target.
function SmartAnimation.Cleanup(target: Target)
	local animator = resolveAnimator(target, false)
	if animator then
		cleanupState(animator)
	end
end

--------------------------------------------------------------------------------
-- Playing
--------------------------------------------------------------------------------

function SmartAnimation.Play(target: Target, animation: AnimationRef, options: PlayOptions?): AnimationTrack?
	options = options or {}

	local animator = resolveAnimator(target, true)
	if not animator then
		warnOnce("noanimator", "Could not find an Animator for the given target")
		return nil
	end
	if not animator:IsDescendantOf(game) then
		return nil
	end

	local id = normalizeId(animation)
	if not id then
		return nil
	end

	local state = getState(animator)
	local entry = getEntry(state, id, true)
	if not entry then
		return nil
	end

	local track = entry.Track
	local fadeTime = fadeOr(options.FadeTime)

	-- Stop whatever should make room for this animation
	if options.StopOthers then
		for _, other in state.Tracks do
			if other ~= entry and other.Track.IsPlaying then
				stopEntry(other, fadeTime)
			end
		end
	elseif options.Group then
		local current = state.Groups[options.Group]
		if current and current ~= entry and current.Track.IsPlaying then
			stopEntry(current, fadeTime)
		end
	end

	-- Already playing: update it instead of restarting (unless asked to)
	if track.IsPlaying then
		if options.Restart then
			track:Stop(0)
		else
			if isNumber(options.Speed) then
				if entry.Paused then
					entry.PausedSpeed = options.Speed
				else
					track:AdjustSpeed(options.Speed)
				end
			end
			if isNumber(options.Weight) then
				track:AdjustWeight(math.max(options.Weight, 0), fadeTime)
			end
			if options.Group then
				entry.Group = options.Group
				state.Groups[options.Group] = entry
			end
			if options.OnFinished then
				entry.OnFinished = options.OnFinished
			end
			if isNumber(options.Duration) then
				scheduleDuration(entry, math.max(options.Duration, 0), fadeTime)
			end
			return track
		end
	end

	-- Fresh play
	if options.Priority then
		track.Priority = options.Priority
	end
	if options.Looped ~= nil then
		track.Looped = options.Looped
	end

	clearSessionConnections(entry)
	entry.Paused = false
	entry.OnFinished = options.OnFinished
	entry.DurationToken += 1

	if options.Group then
		entry.Group = options.Group
		state.Groups[options.Group] = entry
	else
		entry.Group = nil
	end

	if options.Markers then
		for markerName, callback in options.Markers do
			if type(callback) == "function" then
				table.insert(entry.Conns, track:GetMarkerReachedSignal(markerName):Connect(callback))
			end
		end
	end

	local weight = math.max(numberOr(options.Weight, 1), 0)
	local speed = numberOr(options.Speed, 1)
	track:Play(fadeTime, weight, speed)

	if isNumber(options.TimePosition) then
		setTimePosition(track, math.max(options.TimePosition, 0))
	end
	if isNumber(options.Duration) then
		scheduleDuration(entry, math.max(options.Duration, 0), fadeTime)
	end

	return track
end

-- Plays and yields until the animation fully ends.
-- Returns (completed, track): completed is false if it timed out or couldn't play.
-- Looping animations need a Duration or Timeout.
function SmartAnimation.PlayAndWait(
	target: Target,
	animation: AnimationRef,
	options: PlayOptions?
): (boolean, AnimationTrack?)
	options = options and table.clone(options) or {}

	local track = SmartAnimation.Play(target, animation, options)
	if not track then
		return false, nil
	end

	if track.Looped and not isNumber(options.Duration) and not isNumber(options.Timeout) then
		warnOnce("loopwait", "PlayAndWait on a looped animation needs a Duration or Timeout, not waiting")
		return false, track
	end

	local timeout = numberOr(options.Timeout, SmartAnimation.Config.DefaultWaitTimeout)
	if isNumber(options.Duration) and not isNumber(options.Timeout) then
		timeout = options.Duration + fadeOr(options.FadeTime) + 1
	end

	return waitForEnd(track, timeout), track
end

-- Plays a list of animations one after another.
-- Each step is an AnimationRef or { Animation = ref, Options = {...} }.
-- Returns a handle: handle.Cancel(), handle.IsRunning
-- options.OnComplete(cancelled: boolean) runs when the sequence is over.
function SmartAnimation.PlaySequence(target: Target, steps: { any }, options: PlayOptions?)
	local baseOptions = options and table.clone(options) or {}
	local onComplete = baseOptions.OnComplete
	baseOptions.OnComplete = nil

	local handle = {
		IsRunning = true,
		_cancelled = false,
		_current = nil,
	}

	function handle.Cancel()
		if not handle.IsRunning then
			return
		end
		handle._cancelled = true
		local current = handle._current
		if current and current.IsPlaying then
			current:Stop(fadeOr(baseOptions.FadeTime))
		end
	end

	task.spawn(function()
		for _, step in steps do
			if handle._cancelled then
				break
			end

			local animation = step
			local stepOptions = table.clone(baseOptions)
			if typeof(step) == "table" then
				animation = step.Animation
				if step.Options then
					for key, value in step.Options do
						stepOptions[key] = value
					end
				end
			end

			local track = SmartAnimation.Play(target, animation, stepOptions)
			if not track then
				break
			end
			handle._current = track

			local timeout = numberOr(stepOptions.Timeout, SmartAnimation.Config.DefaultWaitTimeout)
			if isNumber(stepOptions.Duration) then
				timeout = stepOptions.Duration + fadeOr(stepOptions.FadeTime) + 1
			end
			if track.Looped and not isNumber(stepOptions.Duration) then
				warnOnce("loopseq", "A looped step in PlaySequence needs a Duration, skipping the wait")
				continue
			end

			waitForEnd(track, timeout)
		end

		handle._current = nil
		handle.IsRunning = false
		if onComplete then
			task.spawn(onComplete, handle._cancelled)
		end
	end)

	return handle
end

--------------------------------------------------------------------------------
-- Stopping
--------------------------------------------------------------------------------

function SmartAnimation.Stop(target: Target, animation: AnimationRef, fadeTime: number?): boolean
	local entry = findEntry(target, animation, false)
	if not entry or not entry.Track.IsPlaying then
		return false
	end
	stopEntry(entry, fadeOr(fadeTime))
	return true
end

-- Stops every animation this service is playing on the target. Returns how many.
function SmartAnimation.StopAll(target: Target, fadeTime: number?): number
	local state = stateFor(target)
	if not state then
		return 0
	end
	local fade = fadeOr(fadeTime)
	local count = 0
	for _, entry in state.Tracks do
		if entry.Track.IsPlaying then
			stopEntry(entry, fade)
			count += 1
		end
	end
	return count
end

function SmartAnimation.StopGroup(target: Target, group: string, fadeTime: number?): boolean
	local state = stateFor(target)
	local entry = state and state.Groups[group]
	if not entry or not entry.Track.IsPlaying then
		return false
	end
	stopEntry(entry, fadeOr(fadeTime))
	return true
end

--------------------------------------------------------------------------------
-- Pause / resume / adjust
--------------------------------------------------------------------------------

function SmartAnimation.Pause(target: Target, animation: AnimationRef): boolean
	local entry = findEntry(target, animation, false)
	if not entry or not entry.Track.IsPlaying or entry.Paused then
		return false
	end
	entry.PausedSpeed = entry.Track.Speed
	entry.Paused = true
	entry.Track:AdjustSpeed(0)
	return true
end

function SmartAnimation.Resume(target: Target, animation: AnimationRef): boolean
	local entry = findEntry(target, animation, false)
	if not entry or not entry.Paused then
		return false
	end
	entry.Paused = false
	if entry.Track.IsPlaying then
		entry.Track:AdjustSpeed(entry.PausedSpeed)
	end
	return true
end

function SmartAnimation.PauseAll(target: Target): number
	local state = stateFor(target)
	if not state then
		return 0
	end
	local count = 0
	for _, entry in state.Tracks do
		if entry.Track.IsPlaying and not entry.Paused then
			entry.PausedSpeed = entry.Track.Speed
			entry.Paused = true
			entry.Track:AdjustSpeed(0)
			count += 1
		end
	end
	return count
end

function SmartAnimation.ResumeAll(target: Target): number
	local state = stateFor(target)
	if not state then
		return 0
	end
	local count = 0
	for _, entry in state.Tracks do
		if entry.Paused then
			entry.Paused = false
			if entry.Track.IsPlaying then
				entry.Track:AdjustSpeed(entry.PausedSpeed)
			end
			count += 1
		end
	end
	return count
end

-- Changes playback speed. If the track is paused, the new speed applies on resume.
function SmartAnimation.SetSpeed(target: Target, animation: AnimationRef, speed: number): boolean
	if not isNumber(speed) then
		return false
	end
	local entry = findEntry(target, animation, false)
	if not entry then
		return false
	end
	if entry.Paused then
		entry.PausedSpeed = speed
	else
		entry.Track:AdjustSpeed(speed)
	end
	return true
end

function SmartAnimation.SetWeight(target: Target, animation: AnimationRef, weight: number, fadeTime: number?): boolean
	if not isNumber(weight) then
		return false
	end
	local entry = findEntry(target, animation, false)
	if not entry then
		return false
	end
	entry.Track:AdjustWeight(math.max(weight, 0), fadeOr(fadeTime))
	return true
end

function SmartAnimation.SetTimePosition(target: Target, animation: AnimationRef, position: number): boolean
	if not isNumber(position) then
		return false
	end
	local entry = findEntry(target, animation, false)
	if not entry or not entry.Track.IsPlaying then
		return false
	end
	setTimePosition(entry.Track, math.max(position, 0))
	return true
end

--------------------------------------------------------------------------------
-- Queries
--------------------------------------------------------------------------------

function SmartAnimation.IsPlaying(target: Target, animation: AnimationRef): boolean
	local entry = findEntry(target, animation, false)
	return entry ~= nil and entry.Track.IsPlaying
end

function SmartAnimation.IsPaused(target: Target, animation: AnimationRef): boolean
	local entry = findEntry(target, animation, false)
	return entry ~= nil and entry.Paused and entry.Track.IsPlaying
end

-- Length in seconds (0 until the animation has loaded)
function SmartAnimation.GetLength(target: Target, animation: AnimationRef): number
	local entry = findEntry(target, animation, false)
	return entry and entry.Track.Length or 0
end

-- Returns a list of { Id, Track, Group, Paused } for everything currently playing.
function SmartAnimation.GetPlaying(target: Target)
	local result = {}
	local state = stateFor(target)
	if state then
		for id, entry in state.Tracks do
			if entry.Track.IsPlaying then
				table.insert(result, {
					Id = id,
					Track = entry.Track,
					Group = entry.Group,
					Paused = entry.Paused,
				})
			end
		end
	end
	return result
end

-- The track currently playing in a group, if any.
function SmartAnimation.GetGroupTrack(target: Target, group: string): AnimationTrack?
	local state = stateFor(target)
	local entry = state and state.Groups[group]
	if entry and entry.Track.IsPlaying then
		return entry.Track
	end
	return nil
end

return SmartAnimation
