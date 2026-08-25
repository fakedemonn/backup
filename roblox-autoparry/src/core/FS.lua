--[[
	core/FS.lua
	Thin wrapper over the executor filesystem API.

	Every call is pcall'd and every failure is a return value, never a throw, so a
	missing executor function degrades the script instead of killing it. Check
	FS.available before promising the user their timings will persist.
]]

return function(ctx)
	local FS = {}

	local w, r, i, mf, isf, lf =
		rawget(getgenv(), "writefile") or writefile,
		rawget(getgenv(), "readfile") or readfile,
		rawget(getgenv(), "isfile") or isfile,
		rawget(getgenv(), "makefolder") or makefolder,
		rawget(getgenv(), "isfolder") or isfolder,
		rawget(getgenv(), "listfiles") or listfiles

	FS.available = (w and r and i and mf and isf and lf) ~= nil

	function FS.write(path, data)
		if not FS.available then
			return false
		end
		return pcall(w, path, data)
	end

	function FS.read(path)
		if not FS.available then
			return nil
		end
		local ok, data = pcall(r, path)
		return ok and data or nil
	end

	function FS.isFile(path)
		if not FS.available then
			return false
		end
		local ok, res = pcall(i, path)
		return ok and res or false
	end

	function FS.isFolder(path)
		if not FS.available then
			return false
		end
		local ok, res = pcall(isf, path)
		return ok and res or false
	end

	function FS.makeFolder(path)
		if not FS.available then
			return false
		end
		if FS.isFolder(path) then
			return true
		end
		return pcall(mf, path)
	end

	---Create a nested path one level at a time.
	---Plenty of executors will not create intermediate folders for you, so
	---writing to "AutoParry/timings/123" fails silently unless we walk it.
	---@param path string
	function FS.makeTree(path)
		local built = nil

		for segment in tostring(path):gmatch("[^/\\]+") do
			built = built and (built .. "/" .. segment) or segment
			FS.makeFolder(built)
		end

		return FS.isFolder(path)
	end

	function FS.list(path)
		if not FS.available or not FS.isFolder(path) then
			return {}
		end
		local ok, res = pcall(lf, path)
		return ok and res or {}
	end

	---Read a JSON file, hand the decoded table to fn, write back whatever it
	---returns. One call so an append is never a read in one place and a write in
	---another that can disagree about the shape.
	---
	---A missing file starts from an empty table; a file that will not decode
	---REFUSES rather than starting fresh, because "start fresh" on a database is
	---the same thing as deleting it. Folders are created on the way in, so callers
	---never have to makeTree first.
	---@param path string
	---@param fallback table shape used when the file does not exist yet
	---@param fn fun(data: table): table?
	---@return boolean, string?
	function FS.mutateJSON(path, fallback, fn)
		if not FS.available then
			return false, "no filesystem access"
		end

		local HttpService = ctx.HttpService
		local data = fallback

		local raw = FS.read(path)
		if raw and raw ~= "" then
			local ok, decoded = pcall(HttpService.JSONDecode, HttpService, raw)
			if not ok or type(decoded) ~= "table" then
				return false, "existing file is unreadable - refusing to overwrite it"
			end
			data = decoded
		end

		local updated = fn(data)
		if updated == nil then
			return false, "nothing to write"
		end

		local encoded
		local ok, result = pcall(HttpService.JSONEncode, HttpService, updated)
		if not ok then
			return false, "encode failed"
		end
		encoded = result

		-- Parent folder, not the file: strip the last segment.
		local folder = path:match("^(.*)/[^/]+$")
		if folder then
			FS.makeTree(folder)
		end

		if not FS.write(path, encoded) then
			return false, "write failed"
		end

		return true
	end

	---delfile is the one call here that plenty of executors omit, so it is looked
	---up per call rather than at load: FS.available staying true when only deletes
	---are missing is correct, since everything else still works.
	function FS.delete(path)
		local d = rawget(getgenv(), "delfile") or delfile
		if not d then
			return false
		end
		return pcall(d, path)
	end

	ctx.FS = FS
	return FS
end
