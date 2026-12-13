# SmartAnimation

A single Luau module for playing, stopping, pausing, blending and sequencing animations on any Roblox rig. Works on both the server and the client.

Instead of calling `Animator:LoadAnimation` and managing tracks by hand, you call one function with a character and an animation id. Tracks are loaded once, cached per Animator, and cleaned up automatically when the rig is destroyed.

## Features

- **Play, stop, pause and resume** any animation, individually or all at once
- **Flexible input**: pass a Player, character Model, Humanoid, AnimationController or Animator, and an Animation instance, an id string or a plain number
- **Track caching**: each animation is loaded once per Animator and reused, with least-recently-used unloading of idle tracks
- **Animation groups**: only one animation per group plays at a time, and the old one fades out (a built-in crossfade)
- **Markers and callbacks**: connect to animation markers and run code when an animation finishes
- **Waiting and chaining**: `PlayAndWait` yields until an animation ends, and `PlaySequence` plays a list one after another with a cancel handle
- **Auto-stop**: give any animation a `Duration` and it stops itself
- **Safe by default**: bad ids, wrong types, missing Animators and failed loads warn once and return `nil` or `false` instead of erroring
- **Automatic cleanup**: tracks, connections and timers are released when a character or rig is destroyed, so respawns don't leak

## Installation

1. Create a **ModuleScript** named `SmartAnimation` in `ReplicatedStorage` (for example `ReplicatedStorage.Shared.Modules`).
2. Paste in the contents of `SmartAnimation.lua`.
3. Require it from a Script or LocalScript:

```lua
local SmartAnimation = require(game.ReplicatedStorage.Shared.Modules.SmartAnimation)
```

## Usage

```lua
-- Play (returns the AnimationTrack, or nil if something was invalid)
local track = SmartAnimation.Play(character, 1234567890, {
	FadeTime = 0.15,
	Speed = 1,
	Priority = Enum.AnimationPriority.Action,
})

SmartAnimation.Pause(character, 1234567890)
SmartAnimation.Resume(character, 1234567890)
SmartAnimation.Stop(character, 1234567890, 0.2)
SmartAnimation.StopAll(character)
```

### Groups

Only one animation per group plays at once. Starting a new one fades the old one out.

```lua
SmartAnimation.Play(character, SwingId, { Group = "Action" })
SmartAnimation.Play(character, BlockId, { Group = "Action" }) -- swing fades out
```

### Markers and callbacks

```lua
SmartAnimation.Play(character, SwingId, {
	Markers = { Hit = function(param) print("hit frame", param) end },
	OnFinished = function(track) print("done") end,
})
```

### Waiting and sequences

```lua
-- Yields until the animation ends (true = ended, false = timed out)
local finished = SmartAnimation.PlayAndWait(character, EatId)

-- Auto-stop a looping animation after 3 seconds
SmartAnimation.Play(character, ChopId, { Looped = true, Duration = 3 })

-- Chain animations one after another
local sequence = SmartAnimation.PlaySequence(character, { EquipId, SwingId, SheatheId })
sequence.Cancel()
```

### Preloading

```lua
SmartAnimation.Preload({ SwingId, BlockId, EatId }) -- yields until downloaded
```

## Play options

| Option | Description |
| --- | --- |
| `FadeTime` | Seconds to fade in, and to fade other animations out. Defaults to `Config.DefaultFadeTime` |
| `Weight` | Track weight, 0 or higher (default 1) |
| `Speed` | Playback speed (default 1, negative plays backwards) |
| `Looped` | Overrides the animation's own looped setting |
| `Priority` | `Enum.AnimationPriority` override |
| `TimePosition` | Start this many seconds into the animation |
| `Duration` | Auto-stop after this many seconds |
| `Group` | Only one track per group plays at once |
| `StopOthers` | Fade out every other animation this service is playing |
| `Restart` | Restart from the beginning if it is already playing |
| `Markers` | `{ MarkerName = function(param) end }` |
| `OnFinished` | `function(track)` called when the track has fully stopped |
| `Timeout` | `PlayAndWait` only: maximum seconds to wait |

If an animation is already playing, `Play` updates its speed and weight instead of restarting it, unless `Restart = true`.

## API

| Function | Description |
| --- | --- |
| `Play(target, animation, options?)` | Plays an animation and returns its `AnimationTrack` |
| `PlayAndWait(target, animation, options?)` | Plays and yields until it ends. Returns `completed, track` |
| `PlaySequence(target, steps, options?)` | Plays a list in order. Returns a handle with `Cancel()` and `IsRunning` |
| `Stop(target, animation, fadeTime?)` | Stops one animation |
| `StopAll(target, fadeTime?)` | Stops everything the service is playing on the target |
| `StopGroup(target, group, fadeTime?)` | Stops the animation playing in a group |
| `Pause` / `Resume` | Freezes or resumes one animation, remembering its speed |
| `PauseAll` / `ResumeAll` | Pauses or resumes every playing animation |
| `SetSpeed` / `SetWeight` / `SetTimePosition` | Adjusts a playing animation |
| `IsPlaying` / `IsPaused` | Checks playback state |
| `GetLength` | Length in seconds (0 until the animation has loaded) |
| `GetPlaying(target)` | Lists everything currently playing |
| `GetGroupTrack(target, group)` | The track currently playing in a group |
| `Load` / `GetTrack` / `Unload` / `Cleanup` | Manual control of the track cache |
| `Preload(animations)` | Downloads animation assets ahead of time |

## Configuration

```lua
SmartAnimation.Config = {
	DefaultFadeTime = 0.1,
	MaxCachedTracksPerAnimator = 48, -- idle tracks beyond this are unloaded
	DefaultWaitTimeout = 30,         -- PlayAndWait gives up after this long
	Warnings = true,                 -- set false to silence warnings
}
```

## Notes

- Play animations for the **local player's character on the client**. They replicate to everyone. Play **NPC and rig animations on the server**.
- Pausing freezes a track in place (speed 0) and restores its speed on resume.
- `PlaySequence` waits for each animation to fully finish before starting the next, so there can be a small gap between steps.

## License

Add your license here.
