--[[
	Boot.lua
	Last module in the chain. Restores settings, loads the timing and effect
	databases, hooks every animator currently in the world, and says hello.

	Order matters here and nowhere else in the codebase: the saved settings come
	back first, because where the databases are loaded from depends on one of
	them.
]]

return function(ctx)
	local Store, FS, Input, Hooks = ctx.Store, ctx.FS, ctx.Input, ctx.Hooks
	local Effects = ctx.Effects
	local notify, LocalPlayer = ctx.notify, ctx.LocalPlayer
	local refreshTimingList = ctx.refreshTimingList

	ctx.SaveManager:LoadAutoloadConfig()

	Store.init()

	if not FS.available then
		notify("No filesystem access - timings will not persist this session", 6)
	end

	if not Input.available then
		notify("No input backend found - parry cannot fire", 6)
	end

	----------------------------------------------------------------------------
	-- Databases
	--
	-- Master first, yours on top. Master is compiled into this file, so it costs
	-- no request and no file on disk; timings/<GameId>/default.json is layered
	-- over it and wins every collision. That ordering is the whole design: a
	-- master update reaches you without touching your tuning, and your tuning
	-- survives a master update.
	--
	-- Under init.lua there is no baked master, so it is pulled over HTTP first and
	-- your file goes on top of that instead. Same two layers either way.
	----------------------------------------------------------------------------

	if ctx.MASTER_TIMINGS then
		Store.loadMaster()
	else
		local fetched, err = Store.fetch()
		if not fetched then
			notify("No master timings for this place (" .. tostring(err) .. ")", 5)
		end
	end

	local master = Store.count()
	local mine, err = Store.loadCustom()

	if err then
		-- Never overwrite a file we could not read. Whatever is in there is the
		-- only copy of that tuning, and a bad parse is not a reason to bin it.
		Store.readOnly = true
		notify("Your timing file is unreadable - not writing over it this session", 8)
	end

	Store.dirty = false

	if master + mine == 0 then
		notify("No timings for this place yet - log an attack and one gets made", 5)
	else
		notify(string.format("%d timings (%d master, %d yours)", Store.count(), master, mine), 4)
	end

	if FS.isFile(Effects.path()) then
		Effects.load()
	elseif Effects.fetch() then
		Effects.save()
	end

	refreshTimingList()
	ctx.refreshEffectList()

	-- Attach only when something wants the workspace firehose; the Effects tab
	-- toggles re-evaluate this whenever either flag changes.
	if ctx.Toggles.LogEffects.Value or ctx.Toggles.EffectReact.Value then
		Effects.attach()
	end

	Hooks.sweep()

	-- Re-sweep on respawn, since a new character means a new animator tree.
	LocalPlayer.CharacterAdded:Connect(function()
		task.wait(1)
		Hooks.sweep()
	end)

	notify(string.format("Fleur v%s loaded for place %d", ctx.VERSION, game.PlaceId), 4)

	-- Says which folders are actually being listened to. A game that keeps
	-- players and mobs in separate folders is the normal case, and silently
	-- watching only one of them looks exactly like the script being broken.
	notify("Watching: " .. Hooks.sources(), 5)

	return true
end
