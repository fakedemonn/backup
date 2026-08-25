--[[
	features/Store.lua
	The timing database.

	Two layers, and only one of them is ever a file.

	The MASTER database is compiled into the script by build.js from
	timings/<PlaceId>/default.json and lives in ctx.MASTER_TIMINGS. It is read
	into memory on startup and never written anywhere - no timings folder, no
	per-place file, nothing for KeyForge to leave sitting in plaintext next to an
	encrypted script.

	YOUR database is AutoParry/timings/<GameId>/default.json, and it holds only
	the entries you made or changed yourself. Startup loads master, then layers
	your file on top, so a master update reaches you without touching your tuning
	and your tuning survives a master update. Store.custom is the set of ids that
	belong to you; that is what decides what gets written.

	Every save APPENDS into that one file: it is read, this session's entries are
	merged in by id, and the result is written back. Nothing is timestamped and
	nothing accumulates - a timing edited fifty times is one entry that has been
	rewritten fifty times, not fifty files. Ids the file already has that this
	session never touched are left exactly as they were, so two characters logging
	different moves in the same game do not overwrite each other.

	Keyed on GameId rather than PlaceId: a lobby and its real map are two PlaceIds
	under one GameId, and an animation timed in one is the same animation in the
	other.
]]

return function(ctx)
	local FS, Util, HttpService = ctx.FS, ctx.Util, ctx.HttpService

	local Store = {
		timings = {},
		-- Ids that came from you rather than from the baked master. Only these
		-- are written to CustomTimings.json.
		custom = {},
		-- Ids deleted this session. The append merge drops these from the file, so a
		-- delete is not undone by the copy already sitting on disk.
		removed = {},
		dirty = false,
		-- Latched by Boot when the file exists but will not parse. Blocks writing
		-- so a bad parse cannot cost you the file.
		readOnly = false,
	}

	---Folder holding this game's timing file.
	---@param gameKey string? defaults to the game you are in
	function Store.folder(gameKey)
		return ctx.TIMINGS_FOLDER .. "/" .. (gameKey or ctx.GAME_KEY)
	end

	---Path of the one timing file this script writes.
	---@param gameKey string? defaults to the game you are in
	function Store.path(gameKey)
		return Store.folder(gameKey) .. "/default.json"
	end

	---Ensure the folder holding it exists.
	function Store.init()
		FS.makeTree(Store.folder())
	end

	---Build a fresh timing from an observed animation track.
	---@param animationId string
	---@param trackLength number
	---@param entityName string
	---@return table
	function Store.template(animationId, trackLength, entityName)
		local length = (trackLength and trackLength > 0) and trackLength or 1.0
		return {
			id = animationId,
			name = entityName or "Unnamed",
			-- Where in the animation the hit lands, in milliseconds. 60% of the
			-- animation is a workable first guess for most swing animations; the
			-- editor exists so you can dial it in from there.
			delay = Util.round(length * 1000 * 0.6, 0),
			length = Util.round(length, 3),
			minDistance = 0,
			maxDistance = 85,
			holdTime = 120,
			enabled = false,
			-- Set true for attacks whose animation stops before the hit lands, so
			-- the fire-time "is it still playing" check is skipped.
			ignoreEnd = false,
			note = "",

			-- Hitbox gate, measured in the attacker's local space, so a wide
			-- horizontal sweep and a narrow forward thrust do not have to share
			-- one distance number.
			hitbox = { X = 11, Y = 10, Z = 30.5 },
			-- Hitbox size offset: studs added to every axis before the check.
			hso = 3,
			-- Block / Sphere / Cylinder. All three are real gates, not just
			-- different drawings; see Engine.inHitbox.
			shape = "Block",
			-- Push the volume out in front of the attacker so its back face lands
			-- on their root. Off keeps the old behaviour, where the volume
			-- straddles them and half of it covers their back.
			faceForward = false,
			-- Extra nudge along their look vector, in studs. Negative pulls back.
			forwardOffset = 0,
			-- Sit the volume on the rig's feet instead of on their root, which is
			-- chest height on a humanoid.
			groundAlign = false,

			-- Multi-hit attacks: parry this many times, this far apart, in seconds.
			repeatCount = 1,
			repeatDelay = 0.35,

			-- Dodge instead of parrying this attack. For moves a parry does
			-- nothing about, where rolling out is the only real answer.
			dodge = false,
			-- Dash key for this one timing. "Default" uses the global Dash Key,
			-- which is what almost every timing wants.
			dodgeKey = "Default",
			-- None / Forward / Backward / Left / Right. Held alongside the parry
			-- key when parrying, and used as the dash direction when dodging.
			dodgeDir = "None",
		}
	end

	---Fill in fields a config saved by an older build will not have.
	---Runs on every load so upgrading never means rebuilding a database by hand.
	---@param timing table
	---@return table
	function Store.normalise(timing)
		local blank = Store.template(timing.id or "", timing.length or 1, timing.name)

		for key, value in pairs(blank) do
			if timing[key] == nil then
				timing[key] = value
			end
		end

		-- Hitbox is nested, so a shallow fill leaves half of it missing.
		if type(timing.hitbox) ~= "table" then
			timing.hitbox = blank.hitbox
		else
			for _, axis in ipairs({ "X", "Y", "Z" }) do
				if type(timing.hitbox[axis]) ~= "number" then
					timing.hitbox[axis] = blank.hitbox[axis]
				end
			end
		end

		return timing
	end

	---Look up a timing.
	function Store.get(animationId)
		return Store.timings[animationId]
	end

	---Mark a timing as yours and queue a write.
	---Called by every edit path. A master entry you touch becomes yours from that
	---point on, which is exactly what you want: your version of it now outlives
	---any master update.
	---@param timing table
	function Store.touch(timing)
		if not timing or not timing.id then
			return
		end
		Store.timings[timing.id] = timing
		Store.custom[timing.id] = true
		-- Re-creating something deleted earlier this session: drop the tombstone or
		-- the merge would delete it back out again on the way to disk.
		Store.removed[timing.id] = nil
		Store.dirty = true
		Store.autosave()
	end

	---Insert a timing and write it to your file right away.
	---The second argument used to be an opt-in. It is ignored now - a timing that
	---exists in memory but not on disk is a timing you lose to a crash, and there
	---was never a good reason to want that.
	---@param timing table
	function Store.create(timing)
		Store.touch(timing)
		return timing
	end

	---Remove a timing.
	---A master entry can be deleted for this session, but it comes back on the
	---next launch - the baked database is read-only by design. Deleting one of
	---yours is permanent, because the write drops it from the file.
	function Store.remove(animationId)
		Store.timings[animationId] = nil
		Store.custom[animationId] = nil
		-- Tombstone, because the append merge reads the file back in: without this
		-- the copy on disk would be carried through and the delete undone.
		Store.removed[animationId] = true
		Store.dirty = true
		Store.autosave()
	end

	---Forget a tombstone, so re-creating an id you deleted works.
	---@param animationId string
	function Store.revive(animationId)
		Store.removed[animationId] = nil
	end

	---Merge this session's timings into a payload read off disk.
	---
	---Only what is yours. Master entries are already in the script, so writing them
	---back out would be a second copy to keep in sync.
	---
	---Append semantics: an id this session owns overwrites the file's copy, and an
	---id the file has that this session never touched is carried through untouched.
	---That is what lets two characters in the same game log different moves without
	---one clobbering the other's file.
	---@param payload table decoded file contents, or a blank template
	---@return table
	function Store.merge(payload)
		if type(payload.timings) ~= "table" then
			payload.timings = {}
		end

		for id, timing in pairs(Store.timings) do
			if Store.custom[id] then
				payload.timings[id] = timing
			end
		end

		-- Ids removed this session are dropped from the file rather than left
		-- behind, otherwise a delete would come back on the next launch.
		for id in pairs(payload.timings) do
			if Store.removed[id] then
				payload.timings[id] = nil
			end
		end

		payload.version = ctx.VERSION
		payload.gameId = ctx.GAME_KEY
		payload.saved = os.date("%Y-%m-%d %H:%M:%S")

		return payload
	end

	---May we write the database to the executor's disk?
	---The old answer was "only if a toggle says so", which meant tuning could be
	---lost silently. Now the only thing that can say no is the executor itself
	---not exposing writefile.
	---@return boolean
	function Store.cacheEnabled()
		return FS.available == true
	end

	---Append your timings into timings/<GameId>/default.json.
	---
	---Read, merge, write back - one file, rewritten in place. FS.mutateJSON does
	---the read and the write so a half-written file is not a state this can reach,
	---and it refuses outright on a file it cannot decode rather than starting over
	---from empty.
	---@return boolean, string?
	function Store.save()
		if not FS.available then
			return false, "no filesystem access"
		end

		-- Set by Boot when your file was on disk but would not parse. The merge
		-- appends into what it reads, so writing now would drop every entry it could
		-- not decode. Refusing loses this session's edits; writing loses everything,
		-- so it refuses.
		if Store.readOnly then
			return false, "your timing file is unreadable - writes disabled"
		end

		local ok, err = FS.mutateJSON(Store.path(), { version = ctx.VERSION, timings = {} }, function(payload)
			return Store.merge(payload)
		end)

		if ok then
			Store.dirty = false
		end

		return ok, err
	end

	---Write your file, right now.
	---
	---Everything that mutates a timing calls this: creating a stub, editing in the
	---builder, applying a hitbox, saving from the visualizer, deleting. Debounced
	---by a scheduled flush rather than a timer, so a burst of edits in one frame
	---is one write instead of six, while still landing on disk the same frame the
	---UI says it did.
	---@return boolean, string?
	function Store.autosave()
		if not FS.available then
			return false, "no filesystem access"
		end

		if Store.flushQueued then
			return true
		end

		Store.flushQueued = true
		task.defer(function()
			Store.flushQueued = false

			-- Something wrote synchronously between the queue and the flush - the
			-- visualizer does, because it needs the result for its notification.
			-- Writing again would put identical JSON on disk and, on failure,
			-- notify twice for one edit.
			if not Store.dirty then
				return
			end

			local ok, err = Store.save()
			if not ok and ctx.notify then
				ctx.notify("Timings not saved: " .. tostring(err), 4)
			end
		end)

		return true
	end

	---Replace the in-memory database from a JSON string.
	---Split out of Store.load so a file on disk and a payload pulled off the repo
	---go through exactly one parsing and normalising path.
	---@param raw string
	---@return boolean, string?
	function Store.adopt(raw)
		local ok, decoded = pcall(HttpService.JSONDecode, HttpService, raw)
		if not ok or type(decoded) ~= "table" or type(decoded.timings) ~= "table" then
			return false, "corrupt config"
		end

		Store.timings = {}
		Store.custom = {}
		for id, timing in pairs(decoded.timings) do
			timing.id = timing.id or id
			Store.timings[id] = Store.normalise(timing)
		end

		return true
	end

	---Read the master database compiled into the script for this place.
	---In-memory only. Nothing here is ever written back out.
	---@return boolean, string?
	function Store.loadMaster()
		local master = ctx.MASTER_TIMINGS
		if type(master) ~= "table" then
			return false, "no master database in this build"
		end

		-- GameId first. PlaceId is the fallback so a bundle built before the switch,
		-- or a folder still named after a place, is still found.
		local forGame = master[ctx.GAME_KEY]
			or master[tostring(game.PlaceId)]
			or master[game.PlaceId]

		if type(forGame) ~= "table" then
			return false, "no master timings for this game"
		end

		-- Bundled entries may be the file as written - { timings = {...} } - or the
		-- bare id->timing map an older build inlined.
		local entries = type(forGame.timings) == "table" and forGame.timings or forGame

		local loaded = 0
		for id, timing in pairs(entries) do
			if type(timing) == "table" then
				timing.id = timing.id or id
				Store.timings[id] = Store.normalise(timing)
				loaded = loaded + 1
			end
		end

		return loaded > 0, loaded == 0 and "master database empty for this game" or nil
	end

	---Layer timings/<GameId>/default.json over whatever is already in memory.
	---
	---Yours wins on a collision, and every id it carries is marked custom so the
	---next write keeps it. A missing file is not an error - it just means you have
	---not changed anything in this game yet.
	---@return number, string?
	function Store.loadCustom()
		local raw = FS.read(Store.path())

		-- Nothing under this GameId. Look for a folder named after the PlaceId,
		-- which is where a build before the GameId switch wrote - found, it is read
		-- and the next save lands under the GameId, migrating it without a copy step.
		if not raw then
			raw = FS.read(Store.path(tostring(game.PlaceId)))
			if not raw then
				return 0
			end
		end

		local ok, decoded = pcall(HttpService.JSONDecode, HttpService, raw)
		if not ok or type(decoded) ~= "table" then
			return 0, "your timing file is unreadable"
		end

		-- Current layout is a flat `timings` map. `places` is the older keyed-by-place
		-- file, read for the place you are in so upgrading keeps your tuning.
		local mine = type(decoded.timings) == "table" and decoded.timings
			or (type(decoded.places) == "table" and decoded.places[tostring(game.PlaceId)])

		if type(mine) ~= "table" then
			return 0
		end

		local loaded = 0
		for id, timing in pairs(mine) do
			timing.id = timing.id or id
			Store.timings[id] = Store.normalise(timing)
			Store.custom[id] = true
			loaded = loaded + 1
		end

		return loaded
	end

	---Master, then yours on top. The whole startup path in one call.
	---@return number
	function Store.loadAll()
		Store.timings = {}
		Store.custom = {}
		Store.removed = {}

		Store.loadMaster()
		local mine = Store.loadCustom()

		Store.dirty = false
		return mine
	end

	---Pull the master database off the repo over HTTP.
	---
	---Only the init.lua loader needs this - the single-file build has master baked
	---in. It replaces the in-memory database wholesale and marks nothing custom,
	---so a following Store.loadCustom still layers your file on top correctly.
	---Nothing is written to disk here; the caller decides whether to keep it.
	---@return boolean, string?
	function Store.fetch()
		local url = ctx.DATA_REPO .. "timings/" .. tostring(game.PlaceId) .. "/default.json"

		-- A place with no bundled database gets a 404, which executors surface
		-- either as a thrown error or as an HTML body. pcall covers the first,
		-- and Store.adopt failing to decode it covers the second.
		local got, body = pcall(game.HttpGet, game, url)
		if not got or type(body) ~= "string" or body == "" then
			return false, "no bundled timings for this place"
		end

		local ok, err = Store.adopt(body)
		if not ok then
			return false, err
		end

		return true
	end

	---How many of the loaded timings are yours.
	function Store.customCount()
		local n = 0
		for _ in pairs(Store.custom) do
			n = n + 1
		end
		return n
	end

	---How many timings are loaded.
	function Store.count()
		local n = 0
		for _ in pairs(Store.timings) do
			n = n + 1
		end
		return n
	end

	---Sorted display list of timings for the dropdown.
	function Store.display()
		local out = {}
		for id, timing in pairs(Store.timings) do
			table.insert(
				out,
				string.format("%s [%s]%s", timing.name, Util.shortId(id), timing.enabled and "" or " (off)")
			)
		end
		table.sort(out)
		return out
	end

	---Resolve a display string back to its timing.
	function Store.fromDisplay(display)
		if type(display) ~= "string" then
			return nil
		end

		local short = display:match("%[(%d+)%]")
		if not short then
			return nil
		end

		for id, timing in pairs(Store.timings) do
			if Util.shortId(id) == short then
				return timing
			end
		end
		return nil
	end

	ctx.Store = Store
	return Store
end
