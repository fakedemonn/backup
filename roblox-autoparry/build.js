/*
 * build.js - generates AutoParry.lua from the modules in src/.
 *
 *   node build.js
 *
 * src/ is the source of truth. AutoParry.lua is a convenience artifact for
 * people who want to paste one file into an executor instead of pointing the
 * loader at a repo. Every module is inlined as an immediately-invoked chunk
 * that yields its function(ctx), which is then called against the shared
 * context table - exactly what init.lua does at runtime, minus the HTTP.
 */

const fs = require("fs");
const path = require("path");

const ROOT = __dirname;
const OUTPUT = path.join(ROOT, "AutoParry.lua");

// Same order as init.lua. Kept as a literal list rather than a directory walk
// because load order is a dependency graph, not alphabetical.
const MODULES = [
	"src/core/Config.lua",
	"src/core/FS.lua",
	"src/core/Util.lua",
	"src/core/Input.lua",
	"src/core/Latency.lua",
	"src/core/State.lua",
	"src/core/Notify.lua",

	"src/features/Dodge.lua",
	"src/features/Store.lua",
	"src/features/Log.lua",
	"src/features/Entities.lua",
	"src/features/Engine.lua",
	"src/features/Effects.lua",
	"src/features/Hitbox.lua",
	"src/features/Hooks.lua",

	"src/ui/Library.lua",
	"src/ui/MainTab.lua",
	"src/ui/BuilderTab.lua",
	"src/ui/EffectsTab.lua",
	"src/ui/LoggerWindow.lua",
	"src/ui/VisualizerWindow.lua",
	"src/ui/EffectWindow.lua",
	"src/ui/Wiring.lua",
	"src/ui/Settings.lua",

	"src/Runtime.lua",
	"src/Boot.lua",
];

function indent(text) {
	return text
		.split("\n")
		.map((line) => (line.length ? "\t\t" + line : line))
		.join("\n");
}

/*
 * Master timing database.
 *
 * timings/<GameId>/default.json is the file the script itself writes, so what
 * gets bundled is exactly what a session produced - no separate export step and
 * no second format to keep in sync. One folder per game, one file per folder;
 * anything else in there is ignored.
 *
 * Emitted as a Lua table keyed by GameId string, assigned before Config.lua
 * runs because Config reads ctx.MASTER_TIMINGS to decide whether this is a
 * bundled build or a loader build.
 */
const TIMINGS_DIR = path.join(ROOT, "timings");

function luaString(value) {
	return `"${String(value)
		.replace(/\\/g, "\\\\")
		.replace(/"/g, '\\"')
		.replace(/\n/g, "\\n")
		.replace(/\r/g, "\\r")}"`;
}

function luaValue(value, depth) {
	const pad = "\t".repeat(depth);
	const inner = "\t".repeat(depth + 1);

	if (value === null || value === undefined) {
		return "nil";
	}
	if (typeof value === "boolean") {
		return value ? "true" : "false";
	}
	if (typeof value === "number") {
		return Number.isFinite(value) ? String(value) : "0";
	}
	if (typeof value === "string") {
		return luaString(value);
	}
	if (Array.isArray(value)) {
		if (!value.length) return "{}";
		const items = value.map((v) => inner + luaValue(v, depth + 1));
		return `{\n${items.join(",\n")},\n${pad}}`;
	}

	const keys = Object.keys(value).sort();
	if (!keys.length) return "{}";

	// Bracket form for every key: animation ids are "rbxassetid://123", which is
	// not a valid bare Lua identifier.
	const items = keys.map((k) => `${inner}[${luaString(k)}] = ${luaValue(value[k], depth + 1)}`);
	return `{\n${items.join(",\n")},\n${pad}}`;
}

function collectTimings() {
	if (!fs.existsSync(TIMINGS_DIR)) {
		return { table: "{}", games: 0, entries: 0 };
	}

	const games = {};
	let entries = 0;

	const folders = fs
		.readdirSync(TIMINGS_DIR, { withFileTypes: true })
		.filter((d) => d.isDirectory())
		.map((d) => d.name)
		.sort();

	for (const gameId of folders) {
		const file = path.join(TIMINGS_DIR, gameId, "default.json");

		if (!fs.existsSync(file)) {
			console.warn(`  skip ${gameId}: no default.json`);
			continue;
		}

		const raw = fs.readFileSync(file, "utf8").trim();
		if (!raw) {
			console.warn(`  skip ${gameId}: default.json is empty`);
			continue;
		}

		let parsed;
		try {
			parsed = JSON.parse(raw);
		} catch (err) {
			// Warn and carry on. One unparseable file must not take the build down.
			console.warn(`  skip ${gameId}: ${err.message}`);
			continue;
		}

		const timings = parsed && typeof parsed.timings === "object" ? parsed.timings : parsed;
		const count = timings && typeof timings === "object" ? Object.keys(timings).length : 0;

		if (!count) {
			console.warn(`  skip ${gameId}: no timings in default.json`);
			continue;
		}

		games[gameId] = timings;
		entries += count;
		console.log(`  ${gameId}: ${count} timings`);
	}

	const count = Object.keys(games).length;
	return {
		table: count ? luaValue(games, 1) : "{}",
		games: count,
		entries,
	};
}

console.log("bundling timings/");
const timings = collectTimings();

const parts = [];

parts.push(`--[[
	Fleur - single file build
	Roblox / Luau, executor script.

	GENERATED FILE - do not edit. Edit the modules in src/ and run:
		node build.js

	Run this:
		loadstring(game:HttpGet("https://raw.githubusercontent.com/fakedemonn/gakuran/main/roblox-autoparry/AutoParry.lua"))()

	Modules are inlined in dependency order and each is called with one shared
	context table, so ctx.Store, ctx.Engine and friends resolve the same way
	they do under init.lua.
]]

-- Single instance: unload whatever is already running before starting over.
do
	local existing = rawget(getgenv(), "AutoParryContext")
	if existing and existing.Library and not existing.Library.Unloaded then
		pcall(function()
			existing.Library:Unload()
		end)
		task.wait(0.2)
	end
end

local ctx = {}
getgenv().AutoParryContext = ctx

-- Master timing database, bundled from timings/<GameId>/default.json by
-- build.js. Keyed by GameId string. Read into memory by Store.loadMaster and
-- never written back out - your own timings are the file on disk, this is just
-- the starting point they layer over.
--
-- ${timings.games} game${timings.games === 1 ? "" : "s"}, ${timings.entries} timing${timings.entries === 1 ? "" : "s"}.
ctx.MASTER_TIMINGS = ${timings.table}
`);

for (const modulePath of MODULES) {
	const source = fs.readFileSync(path.join(ROOT, modulePath), "utf8").replace(/\s+$/, "");

	parts.push(`
--------------------------------------------------------------------------------
-- ${modulePath}
--------------------------------------------------------------------------------

do
	local factory = (function()
${indent(source)}
	end)()

	local ok, err = pcall(factory, ctx)
	if not ok then
		error("[Fleur] error in ${modulePath}: " .. tostring(err), 0)
	end
end
`);
}

parts.push("\nreturn ctx\n");

fs.writeFileSync(OUTPUT, parts.join("\n"), "utf8");

console.log(
	`wrote ${path.basename(OUTPUT)} from ${MODULES.length} modules, ` +
		`${timings.entries} timings across ${timings.games} game${timings.games === 1 ? "" : "s"}`
);
