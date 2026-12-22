--[[
	GameGrabber
	dumps the current game to a single rbxlx and mirrors it to a file host
	github.com/rnxl/GameGrabber.lua

	execute in-game. mobile + pc.

	This revision fixes the "scripts contain only the watermark" bug:
	1. trySaveInstance now only accepts results from configs that request
	   ScriptMode="Decompile". Previous fallbacks without it wrote empty Source
	   for every script; injectWatermark then prepended the header to empty
	   CDATA, producing watermark-only scripts.
	2. injectWatermark now uses a pattern that requires at least one non-]
	   character after <![CDATA[ so empty source is never watermarked.
	3. Empty sources get an explicit "-- [GameGrabber] empty source" marker
	   instead, so opening a script in Studio shows why it is empty.
	4. Empty source count is surfaced in the report summary.
]]

if not game:IsLoaded() then game.Loaded:Wait() end

local UIS = game:GetService("UserInputService")
local HttpService = game:GetService("HttpService")
local isMobile = UIS.TouchEnabled and not UIS.KeyboardEnabled

local WINDUI_URL = "https://github.com/Footagesus/WindUI/releases/latest/download/main.lua"
local UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
local UA_0X0 = "GameGrabber/1.0 (https://github.com/rnxl/GameGrabber.lua)"

local function fetchLib()
	local bust = WINDUI_URL .. "?t=" .. tostring(os.time()) .. tostring(math.random(1000, 9999))
	local req = rawget(_G, "request") or (syn and syn.request) or (http and http.request)
	if req then
		local ok, res = pcall(req, { Url = bust, Method = "GET", Headers = { ["User-Agent"] = UA } })
		if ok and type(res) == "table" and res.Body and #res.Body > 1000 then return res.Body end
	end
	return game:HttpGet(bust)
end

local WindUI = loadstring(fetchLib())()

--==================== teardown registry ====================
local cleanups = {}
local closed = false

local function onCleanup(fn)
	if type(fn) == "function" then cleanups[#cleanups + 1] = fn end
end

local function runCleanup()
	if closed then return end
	closed = true
	for i = #cleanups, 1, -1 do
		pcall(cleanups[i])
	end
	cleanups = {}
end

--==================== state ====================
local busy = false
local expiry = "24h"
local exportOnly = false
local forceAnchor = false
local wantNil = true
local wantModules = true
local grabAssets = true
local packageZip = true
local lastLink = ""
local markEnabled = true
local markText = "github.com/rnxl/GameGrabber.lua"

local MAX_BYTES = 2 * 1024 * 1024 * 1024
local TAIL_RESERVE = 2 * 1024 * 1024
local SOFT_LIMIT = MAX_BYTES - TAIL_RESERVE
local MAX_PROP_BYTES = 8 * 1024 * 1024

local MAX_ASSET_COUNT = 10000
local MAX_ASSET_BYTES = 256 * 1024 * 1024
local MAX_ASSET_TOTAL = 1024 * 1024 * 1024
local PACKAGE_LIMIT = 2 * 1024 * 1024 * 1024

local EMPTY_SOURCE_MARKER = "-- [GameGrabber] empty source: this script had no readable Source (executor limitation or saveinstance could not decompile)\n"

--==================== pacing ====================
local INTENSITY = {
	gentle = { budget = 0.004, threads = 2 },
	balanced = { budget = 0.010, threads = 4 },
	fast = { budget = 0.025, threads = 8 },
}
local intensity = "balanced"
local yieldBudget = INTENSITY.balanced.budget
local lastYield = os.clock()

local function breathe()
	if os.clock() - lastYield >= yieldBudget then
		task.wait()
		lastYield = os.clock()
	end
end

local stats
local skippedBones = {}
local skippedServices = {}
local assetMap, assetOrder = {}, {}
local assetsRoot = nil

local function resetStats()
	stats = {
		dropped = {}, failedRead = 0, refMiss = 0, truncated = false, emitted = 0, skippedBone = 0,
		openItem = 0, closeItem = 0, openProp = 0, closeProp = 0,
		assetsFound = 0,
		assetsSaved = 0,
		assetsFetched = 0,
		assetsInvalid = 0,
		assetsFailed = 0,
		assetsSkipped = 0,
		assetsBytes = 0,
		skippedService = 0,
		emptySource = 0,
	}
	skippedBones = {}
	skippedServices = {}
	assetMap, assetOrder = {}, {}
end
resetStats()

local function recordDrop(t)
	stats.dropped[t] = (stats.dropped[t] or 0) + 1
end

--==================== helpers ====================
local CTRL_PATTERN = "[%z\1-\8\11\12\14-\31]"

local function stripCtl(s)
	return (s:gsub(CTRL_PATTERN, ""))
end

local function esc(s)
	s = stripCtl(tostring(s))
	return (s:gsub("[&<>\"']", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&apos;" }))
end

local function human(b)
	if b < 1024 then return b .. " B" end
	if b < 1048576 then return ("%.1f KB"):format(b / 1024) end
	if b < 1073741824 then return ("%.2f MB"):format(b / 1048576) end
	return ("%.2f GB"):format(b / 1073741824)
end

local function finite(n)
	if n ~= n then return 0 end
	if n == math.huge then return 1e12 end
	if n == -math.huge then return -1e12 end
	return n
end

local function readProp(o, k) return o[k] end
local function readChildren(o) return o:GetChildren() end
local function readProps(o) return o:GetProperties() end

local function notify(t, c, color)
	if closed then return end
	pcall(function()
		WindUI:Notify({ Title = t, Content = c, Icon = "info", Color = color or "blue", Duration = 8 })
	end)
	print(("[GameGrabber] %s :: %s"):format(t, c))
end

local function httpPost(url, body, headers)
	local fns = { rawget(_G, "request"), rawget(_G, "http_request"), syn and syn.request, http and http.request }
	for _, fn in ipairs(fns) do
		if type(fn) == "function" then
			local ok, res = pcall(fn, { Url = url, Method = "POST", Headers = headers, Body = body })
			if ok and type(res) == "table" then
				local code = res.StatusCode
					or (res.Status and res.Status.Code)
					or (res.status and res.status)
					or (res.success and 200)
					or nil
				local rbody = res.Body or res.body or res.BodyString or res.bodyString or ""
				if code then
					if type(code) ~= "number" then code = tonumber(code) end
					if type(rbody) ~= "string" then rbody = tostring(rbody) end
					if code then return code, rbody end
				end
			end
		end
	end
	local ok, res = pcall(function()
		return HttpService:RequestAsync({ Url = url, Method = "POST", Headers = headers, Body = body })
	end)
	if ok and res then
		local code = tonumber(res.StatusCode) or 0
		local rbody = res.Body
		if type(rbody) ~= "string" then rbody = tostring(rbody or "") end
		if code > 0 then return code, rbody end
	end
	return nil, "no usable HTTP function (large body may exceed RequestAsync cap)"
end

local function copy(text)
	local fn = rawget(_G, "setclipboard") or (syn and syn.setclipboard) or toclipboard
	if fn then pcall(fn, text) return true end
	return false
end

--==================== zip writer ====================
local zip = {}

do
	local band = bit32.band
	local bxor = bit32.bxor
	local rshift = bit32.rshift

	local crcTable
	local function initCrc()
		crcTable = {}
		for i = 0, 255 do
			local c = i
			for _ = 1, 8 do
				if band(c, 1) == 1 then
					c = bxor(0xEDB88320, rshift(c, 1))
				else
					c = rshift(c, 1)
				end
			end
			crcTable[i] = c
		end
	end

	local function crc32(data)
		if not crcTable then initCrc() end
		local crc = 0xFFFFFFFF
		local len = #data
		local i = 1
		local sinceYield = 0
		while i <= len do
			local endI = math.min(i + 99999, len)
			for j = i, endI do
				local b = data:byte(j)
				crc = bxor(crcTable[band(bxor(crc, b), 0xFF)], rshift(crc, 8))
			end
			i = endI + 1
			sinceYield = sinceYield + (endI - (i - 1) + 99999)
			if (endI % 500000) < 100000 and sinceYield >= 500000 then
				task.wait()
				sinceYield = 0
				if closed then return 0 end
			end
		end
		return bxor(crc, 0xFFFFFFFF)
	end

	local function u16(n)
		return string.char(band(n, 0xFF), band(rshift(n, 8), 0xFF))
	end

	local function u32(n)
		return string.char(
			band(n, 0xFF),
			band(rshift(n, 8), 0xFF),
			band(rshift(n, 16), 0xFF),
			band(rshift(n, 24), 0xFF)
		)
	end

	local PK_LOCAL = string.char(80, 75, 3, 4)
	local PK_CENTRAL = string.char(80, 75, 1, 2)
	local PK_EOCD = string.char(80, 75, 5, 6)

	function zip.build(entries)
		local localParts = {}
		local centralParts = {}
		local offset = 0

		for _, e in ipairs(entries) do
			local name = e.name
			local data = e.data
			if type(data) ~= "string" then data = tostring(data or "") end
			local crc = crc32(data)
			local size = #data
			local nameLen = #name

			local lh = PK_LOCAL
				.. u16(20)
				.. u16(0)
				.. u16(0)
				.. u16(0)
				.. u16(0x5821)
				.. u32(crc)
				.. u32(size)
				.. u32(size)
				.. u16(nameLen)
				.. u16(0)
				.. name

			localParts[#localParts + 1] = lh
			localParts[#localParts + 1] = data

			local ch = PK_CENTRAL
				.. u16(20)
				.. u16(20)
				.. u16(0)
				.. u16(0)
				.. u16(0)
				.. u16(0x5821)
				.. u32(crc)
				.. u32(size)
				.. u32(size)
				.. u16(nameLen)
				.. u16(0)
				.. u16(0)
				.. u16(0)
				.. u16(0)
				.. u32(0)
				.. u32(offset)
				.. name

			centralParts[#centralParts + 1] = ch

			offset = offset + #lh + size
		end

		local centralSize = 0
		for _, p in ipairs(centralParts) do centralSize = centralSize + #p end

		local eocd = PK_EOCD
			.. u16(0)
			.. u16(0)
			.. u16(#entries)
			.. u16(#entries)
			.. u32(centralSize)
			.. u32(offset)
			.. u16(0)

		return table.concat(localParts) .. table.concat(centralParts) .. eocd
	end
end

--==================== service whitelist / denylist ====================
local SERVICES = {
	"Workspace", "Lighting", "ReplicatedFirst", "ReplicatedStorage", "StarterGui",
	"StarterPack", "StarterPlayer", "SoundService", "MaterialService", "Teams",
	"Chat", "TextChatService", "Players",
	"ServerStorage", "ServerScriptService",
}

local WHITELIST_SET = {}
for _, name in ipairs(SERVICES) do WHITELIST_SET[name] = true end

local NEVER_SERIALIZE_CLASSES = {
	UserGameSettings = true,
	UserInputService = true,
	GuiService = true,
	VRService = true,
	ContextActionService = true,
	HapticService = true,
	VirtualInputManager = true,
	VirtualUser = true,
	CoreGui = true,
	PluginGuiService = true,
	StudioService = true,
	MessageBusService = true,
	CaptureService = true,
	AppStorageService = true,
	LocalizationService = true,
	IXPService = true,
	ProcessInstancePhysicsService = true,
	RuntimeScriptService = true,
	BrowserService = true,
	Visit = true,
	GuidRegistryService = true,
	Stats = true,
	LogService = true,
	Selection = true,
	ChangeHistoryService = true,
	TestService = true,
	DebuggerManager = true,
	PluginDebugService = true,
	NetworkServer = true,
	NetworkClient = true,
	TextService = true,
	TouchInputService = true,
	MouseService = true,
	ScriptEditorService = true,
	StudioTheme = true,
	DragDetectorService = true,
	GamepadService = true,
}

local hasFindService = type(game.FindService) == "function"

local function isNonPlaceService(inst)
	local ok, cls = pcall(function() return inst.ClassName end)
	if not ok or not cls then return false end
	if WHITELIST_SET[cls] then return false end
	if NEVER_SERIALIZE_CLASSES[cls] then return true end
	if hasFindService then
		local okf, found = pcall(function() return game:FindService(cls) end)
		if okf and found == inst then return true end
	end
	return false
end

--==================== asset collection ====================
local function assetIdsIn(s)
	local ids, seen = {}, {}
	for id in s:gmatch("rbxassetid://(%d+)") do
		if id ~= "0" and not seen[id] then
			seen[id] = true
			ids[#ids + 1] = id
		end
	end
	for id in s:gmatch("[%?&]id=(%d+)") do
		if id ~= "0" and not seen[id] then
			seen[id] = true
			ids[#ids + 1] = id
		end
	end
	return ids
end

local function assetKindFor(class, prop)
	local p = tostring(prop):lower()
	if p:find("mesh", 1, true) then return "mesh" end
	if p:find("sound", 1, true) then return "sound" end
	if p:find("animation", 1, true) then return "animation" end
	if p:find("texture", 1, true) or p:find("image", 1, true)
		or p:find("colormap", 1, true) or p:find("normalmap", 1, true)
		or p:find("roughnessmap", 1, true) or p:find("metalnessmap", 1, true)
		or p:find("skybox", 1, true) or p:find("sun", 1, true)
		or p:find("moon", 1, true) then
		return "image"
	end
	local c = tostring(class)
	if c == "MeshPart" or c == "SpecialMesh" then return "mesh" end
	return "other"
end

local function instPath(inst)
	local parts = {}
	local cur = inst
	for _ = 1, 32 do
		if not cur or cur == game then break end
		local okn, name = pcall(function() return cur.Name end)
		if not okn or not name then break end
		parts[#parts + 1] = tostring(name)
		local okp, p = pcall(function() return cur.Parent end)
		if not okp then break end
		cur = p
	end
	local out = {}
	for i = #parts, 1, -1 do out[#out + 1] = parts[i] end
	return table.concat(out, "/")
end

local function recordAsset(id, kind, inst, prop)
	local a = assetMap[id]
	if not a then
		a = { id = id, kind = kind or "other", sources = {}, status = "pending", bytes = 0, file = "", url = "", err = "" }
		assetMap[id] = a
		assetOrder[#assetOrder + 1] = id
		stats.assetsFound = stats.assetsFound + 1
	end
	if kind and kind ~= "other" and a.kind == "other" then a.kind = kind end
	if #a.sources < 12 and inst then
		local okc, cls = pcall(function() return inst.ClassName end)
		local okn, name = pcall(function() return inst.Name end)
		local okp, path = pcall(instPath, inst)
		a.sources[#a.sources + 1] = {
			class = okc and tostring(cls) or "?",
			name = okn and tostring(name) or "?",
			path = okp and tostring(path) or "",
			prop = tostring(prop),
		}
	end
end

local function assetFromValue(v, inst, prop)
	local t = typeof(v)
	if t ~= "string" and t ~= "ProtectedString" and t ~= "Content" then return end
	local s = tostring(v)
	if s == "" then return end
	if not (s:find("rbxassetid://", 1, true) or s:find("id=", 1, true)) then return end
	local okc, cls = pcall(function() return inst.ClassName end)
	local kind = assetKindFor(okc and cls or "?", prop)
	for _, id in ipairs(assetIdsIn(s)) do
		recordAsset(id, kind, inst, prop)
	end
end

local ASSET_PROPS = {
	{ class = "MeshPart", props = { "MeshId", "TextureID" } },
	{ class = "SpecialMesh", props = { "MeshId", "TextureID" } },
	{ class = "Decal", props = { "Texture" } },
	{ class = "Texture", props = { "Texture" } },
	{ class = "SurfaceAppearance", props = { "ColorMap", "NormalMap", "RoughnessMap", "MetalnessMap" } },
	{ class = "MaterialVariant", props = { "ColorMap", "NormalMap", "RoughnessMap", "MetalnessMap" } },
	{ class = "Sky", props = { "SkyboxBk", "SkyboxDn", "SkyboxFt", "SkyboxLf", "SkyboxRt", "SkyboxUp", "SunTextureId", "MoonTextureId" } },
	{ class = "ParticleEmitter", props = { "Texture" } },
	{ class = "Trail", props = { "Texture" } },
	{ class = "Beam", props = { "Texture" } },
	{ class = "ImageLabel", props = { "Image" } },
	{ class = "ImageButton", props = { "Image" } },
	{ class = "ImageHandleAdornment", props = { "Image" } },
	{ class = "Sound", props = { "SoundId" } },
	{ class = "Animation", props = { "AnimationId" } },
}

local function scanInstanceAssets(inst)
	for _, entry in ipairs(ASSET_PROPS) do
		local ok, isA = pcall(function() return inst:IsA(entry.class) end)
		if ok and isA then
			for _, prop in ipairs(entry.props) do
				local okv, v = pcall(readProp, inst, prop)
				if okv and v ~= nil then
					pcall(assetFromValue, v, inst, prop)
				end
			end
		end
	end
end

--==================== asset validation ====================
local function looksLikeErrorPage(data)
	if #data < 64 then return true end
	local head = data:sub(1, 256)
	if head:find("<html", 1, true) or head:find("<!DOCTYPE", 1, true) or head:find("<!doctype", 1, true) then
		return true
	end
	if head:find("Cloudflare", 1, true) or head:find("<title>", 1, true) then return true end
	if head:sub(1, 1) == "{" and (head:find('"error"', 1, true) or head:find('"message"', 1, true) or head:find('"status"', 1, true)) then
		return true
	end
	return false
end

local function validateAssetBytes(data, kind)
	if type(data) ~= "string" or #data == 0 then return false, "empty" end
	if looksLikeErrorPage(data) then return false, "error page" end

	if kind == "image" then
		local h4 = data:sub(1, 4)
		if h4 == "\137PNG" then return true end
		if data:sub(1, 3) == "\255\216\255" then return true end
		if h4 == "GIF8" then return true end
		if h4 == "\171KTX" then return true end
		return false, "not an image"
	end

	if kind == "mesh" then
		local h3 = data:sub(1, 3)
		if h3 == "FMD" or h3 == "fmd" then return true end
		if data:sub(1, 2) == "\31\139" then return true end
		if data:find("version", 1, true) and data:find("mesh", 1, true) then return true end
		return false, "not a mesh"
	end

	if kind == "sound" then
		local h4 = data:sub(1, 4)
		if h4 == "OggS" then return true end
		if data:sub(1, 3) == "ID3" or data:sub(1, 2) == "\255\251" then return true end
		if h4 == "RIFF" then return true end
		return false, "not a sound"
	end

	if kind == "animation" then
		if data:sub(1, 2) == "\31\139" then return true end
		if data:sub(1, 2) == "<r" then return true end
		if #data > 256 then return true end
		return false, "too small"
	end

	if #data > 256 then return true end
	return false, "too small"
end

--==================== bone validity + emittability ====================
local function isValidBoneParent(inst)
	local ok, p = pcall(function() return inst.Parent end)
	if not ok or not p then return false end
	if p:IsA("BasePart") then return true end
	if p.ClassName == "Bone" then return true end
	return false
end

local function isEmittable(inst)
	local ok, cls = pcall(function() return inst.ClassName end)
	if not ok or not cls then return false end

	if isNonPlaceService(inst) then
		if not skippedServices[inst] then
			skippedServices[inst] = true
			stats.skippedService = stats.skippedService + 1
		end
		return false
	end

	if cls ~= "Bone" then return true end
	if isValidBoneParent(inst) then return true end
	if not skippedBones[inst] then
		skippedBones[inst] = true
		stats.skippedBone = stats.skippedBone + 1
	end
	return false
end

--==================== watermark + empty-source marker ====================
local function buildMark()
	local credit = "-- dumped with GameGrabber — " .. markText:gsub("[\r\n]+", " ")
	local name = tostring(game.Name or "unknown"):gsub("[\r\n]+", " ")
	local info = "-- " .. name .. " (" .. tostring(game.PlaceId) .. ")"
	local okDate, date = pcall(os.date, "%Y-%m-%d %H:%M")
	if okDate and date then info = info .. " · " .. date end
	return credit .. "\n" .. info .. "\n-- keep this header if you reupload\n"
end

-- Only prepend watermark when the CDATA has at least one non-] character after
-- the opening tag. Empty CDATA (<![CDATA[]]>) is skipped here; markEmptySources
-- handles it afterwards.
local function injectWatermark(xml)
	if not markEnabled or markText == "" then return xml, 0 end
	local safe = buildMark():gsub("%%", "%%%%"):gsub("]]>", "]]]]><![CDATA[>")
	local out, n = xml:gsub('(<ProtectedString name="Source"><!%[CDATA%[)([^]])', "%1" .. safe .. "%2")
	return out, n or 0
end

-- Replace empty Source CDATA with an explicit marker so opening the script in
-- Studio shows why it is empty.
local function markEmptySources(xml)
	local marker = EMPTY_SOURCE_MARKER:gsub("%%", "%%%%")
	local out, n = xml:gsub(
		'<ProtectedString name="Source"><!%[CDATA%[%]%]></ProtectedString>',
		'<ProtectedString name="Source"><![CDATA[' .. marker .. ']]></ProtectedString>'
	)
	return out, n or 0
end

--==================== progress ====================
local barSet
local function progress(f, txt)
	if closed then return end
	f = math.clamp(f or 0, 0, 1)
	if barSet then pcall(barSet, f, txt) end
end

--==================== buffer ====================
local refMap, emitted, buffer, bytes, refId = {}, {}, {}, 0, 0

local function pushHard(s)
	local len = #s
	if len > 4096 and (bytes >= SOFT_LIMIT or bytes + len > MAX_BYTES) then
		stats.truncated = true
		return
	end
	buffer[#buffer + 1] = s
	bytes = bytes + len
	if bytes >= SOFT_LIMIT then stats.truncated = true end
end

--==================== asset download ====================
local function httpGetBinary(url, headers)
	local h = { ["Accept-Encoding"] = "identity", ["User-Agent"] = UA }
	if headers then for k, v in pairs(headers) do h[k] = v end end
	local fns = { rawget(_G, "request"), rawget(_G, "http_request"), syn and syn.request, http and http.request }
	for _, fn in ipairs(fns) do
		if type(fn) == "function" then
			local ok, res = pcall(fn, { Url = url, Method = "GET", Headers = h })
			if ok and type(res) == "table" then
				local code = tonumber(
					res.StatusCode
					or (res.Status and res.Status.Code)
					or (res.status and res.status)
					or (res.success and 200)
				) or 0
				local body = res.Body or res.body or res.BodyString or res.bodyString or ""
				if type(body) ~= "string" then body = tostring(body) end
				if code >= 200 and code < 400 and #body > 0 then return code, body end
				if code == 0 and #body > 0 then return 200, body end
			end
		end
	end
	local ok, body = pcall(function() return game:HttpGet(url) end)
	if ok and type(body) == "string" and #body > 0 then return 200, body end
	return nil, "no transport"
end

local function detectExt(data, kind)
	local head = data:sub(1, 16)
	if head:sub(1, 4) == "\137PNG" then return "png" end
	if head:sub(1, 3) == "\255\216\255" then return "jpg" end
	if head:sub(1, 4) == "GIF8" then return "gif" end
	if head:sub(1, 4) == "\171KTX" then return "ktx2" end
	if head:sub(1, 2) == "\31\139" then return "gz" end
	if head:sub(1, 3) == "FMD" or head:sub(1, 3) == "fmd" then return "fmd" end
	if head:sub(1, 1) == "<" then return "xml" end
	if data:find("version", 1, true) and data:find("mesh", 1, true) then return "mesh" end
	if kind == "mesh" then return "fmd" end
	if kind == "image" then return "png" end
	if kind == "sound" then return "ogg" end
	if kind == "animation" then return "rbxm" end
	return "bin"
end

local function fetchAssetBytes(id, kind)
	local headers = {
		["Accept-Encoding"] = "identity",
		["Roblox-Place-Id"] = tostring(game.PlaceId),
	}
	local meshHeaders = {
		["Accept-Encoding"] = "identity",
		["Roblox-Place-Id"] = tostring(game.PlaceId),
		["AssetFormat"] = "fmd",
		["Roblox-AssetFormat"] = "fmd",
	}
	local h = headers
	if kind == "mesh" then h = meshHeaders end

	local code, body = httpGetBinary("https://assetdelivery.roblox.com/v2/assetId/" .. id, h)
	if code and body then
		if body:sub(1, 1) ~= "{" then return body, "v2-direct" end
		local ok, data = pcall(HttpService.JSONDecode, HttpService, body)
		if ok and type(data) == "table" then
			local loc = data.location
			if not loc and type(data.locations) == "table" and data.locations[1] then
				loc = data.locations[1].location
			end
			if type(loc) == "string" and loc ~= "" then
				local c2, b2 = httpGetBinary(loc, { ["Accept-Encoding"] = "identity" })
				if c2 and b2 then return b2, loc end
			end
		end
	end

	local code1, body1 = httpGetBinary("https://assetdelivery.roblox.com/v1/asset/?id=" .. id, h)
	if code1 and body1 then
		if body1:sub(1, 1) == "{" then
			local ok, data = pcall(HttpService.JSONDecode, HttpService, body1)
			if ok and type(data) == "table" and type(data.location) == "string" then
				local c2, b2 = httpGetBinary(data.location, { ["Accept-Encoding"] = "identity" })
				if c2 and b2 then return b2, data.location end
			end
		else
			return body1, "v1"
		end
	end

	local code3, body3 = httpGetBinary("https://assetdelivery.roblox.com/v1/asset/?id=" .. id, headers)
	if code3 and body3 then
		if body3:sub(1, 1) ~= "{" then return body3, "v1-default" end
	end

	return nil, "asset delivery refused"
end

local function assetsFolder()
	if assetsRoot and assetsRoot ~= "" then return assetsRoot end
	assetsRoot = ("GameGrabber_%d_%d"):format(game.PlaceId, os.time())
	return assetsRoot
end

local function ensureFolder(path)
	if type(makefolder) == "function" then
		local ok, exists = pcall(function() return type(isfolder) == "function" and isfolder(path) end)
		if not (ok and exists) then pcall(makefolder, path) end
	end
end

local function downloadAssets()
	local total = #assetOrder
	if total == 0 then return end
	local canWrite = type(writefile) == "function"
	local dir = assetsFolder()
	if canWrite then
		ensureFolder(dir)
		ensureFolder(dir .. "/assets")
	end

	local written, fetched, invalid, failed, skipped, totalBytes = 0, 0, 0, 0, 0, 0
	local processed = 0

	for i, id in ipairs(assetOrder) do
		if closed then break end
		local a = assetMap[id]
		if a then
			if i > MAX_ASSET_COUNT then
				a.status = "skipped-count"
				skipped = skipped + 1
			elseif totalBytes >= MAX_ASSET_TOTAL then
				a.status = "skipped-total"
				skipped = skipped + 1
			else
				local data, src = fetchAssetBytes(id, a.kind)
				if data and #data > 0 then
					local okv, verr = validateAssetBytes(data, a.kind)
					if not okv then
						a.status = "invalid"
						a.err = tostring(verr or "validation failed")
						a.bytes = #data
						invalid = invalid + 1
					elseif #data > MAX_ASSET_BYTES then
						a.status = "skipped-large"
						a.bytes = #data
						skipped = skipped + 1
					else
						fetched = fetched + 1
						totalBytes = totalBytes + #data
						a.bytes = #data
						a.url = tostring(src or "")
						if canWrite then
							local ext = detectExt(data, a.kind)
							local rel = ("assets/%s.%s"):format(id, ext)
							local okw = pcall(writefile, dir .. "/" .. rel, data)
							if okw then
								a.file = rel
								a.status = "ok"
								written = written + 1
							else
								a.status = "write-failed"
								a.err = "writefile failed"
							end
						else
							a.status = "no-writefile"
						end
					end
				else
					a.status = "failed"
					a.err = tostring(src or "fetch failed")
					failed = failed + 1
				end
			end
		end

		processed = processed + 1
		if processed % 2 == 0 or processed == total then
			progress(0.945 + 0.030 * (processed / math.max(total, 1)),
				("assets %d/%d  ·  %d written, %d fetched, %d invalid, %d failed  ·  %s"):format(
					processed, total, written, fetched, invalid, failed, human(totalBytes)
				))
		end
		breathe()
		if processed % 8 == 0 then task.wait(0.05) end
	end

	stats.assetsSaved = written
	stats.assetsFetched = fetched
	stats.assetsInvalid = invalid
	stats.assetsFailed = failed
	stats.assetsSkipped = skipped
	stats.assetsBytes = totalBytes
end

--==================== manifest ====================
local function buildManifestTable()
	local list = {}
	for _, id in ipairs(assetOrder) do
		local a = assetMap[id]
		if a then
			list[#list + 1] = {
				id = id,
				kind = a.kind,
				status = a.status,
				bytes = a.bytes or 0,
				file = a.file or "",
				url = a.url or "",
				error = a.err or "",
				sources = a.sources or {},
			}
		end
	end
	return {
		tool = "GameGrabber",
		placeId = game.PlaceId,
		gameName = tostring(game.Name),
		generatedAt = os.date("%Y-%m-%d %H:%M:%S"),
		total = #list,
		written = stats.assetsSaved or 0,
		fetched = stats.assetsFetched or 0,
		invalid = stats.assetsInvalid or 0,
		failed = stats.assetsFailed or 0,
		skipped = stats.assetsSkipped or 0,
		bytes = stats.assetsBytes or 0,
		assets = list,
	}
end

local function buildManifestJson()
	if not HttpService or not HttpService.JSONEncode then return nil end
	local ok, json = pcall(function() return HttpService:JSONEncode(buildManifestTable()) end)
	if ok and type(json) == "string" then return json end
	return nil
end

local function buildIndexText()
	local lines = { "id\tkind\tstatus\tbytes\tfile" }
	for _, id in ipairs(assetOrder) do
		local a = assetMap[id]
		if a then
			lines[#lines + 1] = ("%s\t%s\t%s\t%d\t%s"):format(
				a.id, a.kind, a.status, a.bytes or 0, a.file or ""
			)
		end
	end
	return table.concat(lines, "\n")
end

local function buildReadmeText()
	return table.concat({
		"GameGrabber asset dump",
		("place %d (%s)"):format(game.PlaceId, tostring(game.Name)),
		"",
		"Package contents:",
		"  dump.rbxlx      - the serialized place, original rbxassetid references kept",
		"  manifest.json   - id -> kind, status, bytes, file, source instances, error",
		"  index.txt       - one line per asset",
		"  assets/         - raw bytes fetched from Roblox asset delivery",
		"",
		"Scripts whose Source could not be read carry an explicit",
		"\"-- [GameGrabber] empty source\" marker instead of the standard header.",
		"",
		"Re-upload a file to Roblox for a new id, or load it in an executor",
		"with getcustomasset(path) and swap the Content property.",
		"",
		"Manual fetch (public assets, no cookie):",
		"  curl -L -H 'Accept-Encoding: identity' 'https://assetdelivery.roblox.com/v1/asset/?id=<id>' -o <id>.bin",
		"Mesh full fidelity uses headers AssetFormat: fmd and Roblox-AssetFormat: fmd.",
	}, "\n")
end

local function writeManifestFiles()
	if type(writefile) ~= "function" then return nil end
	local dir = assetsFolder()
	ensureFolder(dir)
	local json = buildManifestJson()
	if json then pcall(writefile, dir .. "/manifest.json", json) end
	pcall(writefile, dir .. "/index.txt", buildIndexText())
	pcall(writefile, dir .. "/README.txt", buildReadmeText())
	return json
end

--==================== packaging ====================
local function buildPackageZip(xmlData, manifestJson)
	local entries = {}
	local totalSize = 0

	entries[#entries + 1] = { name = "dump.rbxlx", data = xmlData }
	totalSize = totalSize + #xmlData

	if manifestJson then
		entries[#entries + 1] = { name = "manifest.json", data = manifestJson }
		totalSize = totalSize + #manifestJson
	end

	local indexTxt = buildIndexText()
	entries[#entries + 1] = { name = "index.txt", data = indexTxt }
	totalSize = totalSize + #indexTxt

	local readmeTxt = buildReadmeText()
	entries[#entries + 1] = { name = "README.txt", data = readmeTxt }
	totalSize = totalSize + #readmeTxt

	if type(readfile) == "function" then
		local dir = assetsFolder()
		for _, id in ipairs(assetOrder) do
			local a = assetMap[id]
			if a and a.status == "ok" and a.file and a.file ~= "" then
				local ok, fileData = pcall(readfile, dir .. "/" .. a.file)
				if ok and type(fileData) == "string" and #fileData > 0 then
					entries[#entries + 1] = { name = a.file, data = fileData }
					totalSize = totalSize + #fileData
				end
			end
		end
	end

	if totalSize > PACKAGE_LIMIT then
		return nil, "package too large: " .. human(totalSize)
	end

	local ok, zipData = pcall(zip.build, entries)
	if not ok or type(zipData) ~= "string" or #zipData == 0 then
		return nil, "zip build failed: " .. tostring(zipData)
	end
	return zipData
end

--==================== referent pre-pass ====================
local function assignRefs(inst, depth, seen)
	if closed or seen[inst] or depth > 32 then return end
	if not isEmittable(inst) then return end
	seen[inst] = true
	if not refMap[inst] then
		refId = refId + 1
		refMap[inst] = "RBX" .. refId
	end
	breathe()
	local ok, kids = pcall(readChildren, inst)
	if ok and kids then
		for _, k in ipairs(kids) do
			if closed then break end
			if not seen[k] then assignRefs(k, depth + 1, seen) end
		end
	end
end

local function refFor(inst)
	local r = refMap[inst]
	if r then return r end
	stats.refMiss = stats.refMiss + 1
	refId = refId + 1
	r = "RBX" .. refId
	refMap[inst] = r
	return r
end

--==================== serializer ====================
local SKIP_PROPS = {
	Parent = true, ClassName = true, Name = true, RobloxLocked = true, Tags = true,
	FontFace = true, AttributesSerialize = true, SecurityCapabilities = true,
	Capabilities = true, Sandboxed = true,
}

local INT_PROPS = {
	ZIndex = true, LayoutOrder = true, BorderSizePixel = true, TextSize = true,
	MaxVisibleGraphemes = true, Rotation = true, SliceScale = true,
}

local propCache = {}

local function namesFor(inst)
	local cls = inst.ClassName
	local cached = propCache[cls]
	if cached ~= nil then return cached or nil end
	local ok, list = pcall(readProps, inst)
	if ok and type(list) == "table" then
		propCache[cls] = list
		return list
	end
	propCache[cls] = false
	return nil
end

local function tag(out, kind, prop, body)
	out[#out + 1] = "<" .. kind .. ' name="' .. prop .. '">' .. body .. "</" .. kind .. ">"
end

local function emitSource(out, v)
	v = stripCtl(tostring(v))
	if #v > MAX_PROP_BYTES then
		v = v:sub(1, MAX_PROP_BYTES) .. "\n-- [GameGrabber] source exceeded property budget, truncated\n"
		stats.truncated = true
	end
	v = v:gsub("]]>", "]]]]><![CDATA[>")
	tag(out, "ProtectedString", "Source", "<![CDATA[" .. v .. "]]>")
end

local function emitProp(out, inst, prop, v)
	local t = typeof(v)

	if t == "string" or t == "ProtectedString" or t == "Content" then
		local s = tostring(v)
		if s:find("rbxassetid://", 1, true) or s:find("id=", 1, true) then
			pcall(assetFromValue, v, inst, prop)
		end
	end

	if t == "string" or t == "ProtectedString" then
		if prop == "Source" then
			emitSource(out, tostring(v))
		else
			local s = stripCtl(tostring(v))
			if #s > MAX_PROP_BYTES then
				s = s:sub(1, MAX_PROP_BYTES)
				stats.truncated = true
			end
			tag(out, "string", prop, esc(s))
		end
	elseif t == "boolean" then
		tag(out, "bool", prop, tostring(v))
	elseif t == "number" then
		if INT_PROPS[prop] then
			tag(out, "int", prop, tostring(math.floor(finite(v))))
		else
			tag(out, "float", prop, string.format("%.6f", finite(v)))
		end
	elseif t == "EnumItem" then
		tag(out, "token", prop, tostring(v.Value))
	elseif t == "Vector3" then
		tag(out, "Vector3", prop, "<X>" .. finite(v.X) .. "</X><Y>" .. finite(v.Y) .. "</Y><Z>" .. finite(v.Z) .. "</Z>")
	elseif t == "Vector2" then
		tag(out, "Vector2", prop, "<X>" .. finite(v.X) .. "</X><Y>" .. finite(v.Y) .. "</Y>")
	elseif t == "CFrame" then
		local c = { v:GetComponents() }
		local keys = { "X", "Y", "Z", "R00", "R01", "R02", "R10", "R11", "R12", "R20", "R21", "R22" }
		local b = {}
		for i = 1, 12 do b[#b + 1] = "<" .. keys[i] .. ">" .. finite(c[i]) .. "</" .. keys[i] .. ">" end
		tag(out, "CoordinateFrame", prop, table.concat(b))
	elseif t == "Color3" then
		if prop == "Color" then
			tag(out, "Color3", prop, "<R>" .. math.floor(finite(v.R) * 255) .. "</R><G>" .. math.floor(finite(v.G) * 255) .. "</G><B>" .. math.floor(finite(v.B) * 255) .. "</B>")
		else
			tag(out, "Color3", prop, "<R>" .. finite(v.R) .. "</R><G>" .. finite(v.G) .. "</G><B>" .. finite(v.B) .. "</B>")
		end
	elseif t == "BrickColor" then
		tag(out, "int", prop, tostring(v.Number))
	elseif t == "UDim" then
		tag(out, "UDim", prop, "<S>" .. finite(v.Scale) .. "</S><O>" .. math.floor(finite(v.Offset)) .. "</O>")
	elseif t == "UDim2" then
		tag(out, "UDim2", prop, "<XS>" .. finite(v.X.Scale) .. "</XS><XO>" .. math.floor(finite(v.X.Offset)) .. "</XO><YS>" .. finite(v.Y.Scale) .. "</YS><YO>" .. math.floor(finite(v.Y.Offset)) .. "</YO>")
	elseif t == "Rect" then
		tag(out, "Rect", prop, "<min><X>" .. finite(v.Min.X) .. "</X><Y>" .. finite(v.Min.Y) .. "</Y></min><max><X>" .. finite(v.Max.X) .. "</X><Y>" .. finite(v.Max.Y) .. "</Y></max>")
	elseif t == "NumberRange" then
		tag(out, "NumberRange", prop, "<min>" .. finite(v.Min) .. "</min><max>" .. finite(v.Max) .. "</max>")
	elseif t == "NumberSequence" then
		local b = {}
		for _, kp in ipairs(v.Keypoints) do
			b[#b + 1] = "<Keypoint><time>" .. finite(kp.Time) .. "</time><value>" .. finite(kp.Value) .. "</value><envelope>" .. finite(kp.Envelope) .. "</envelope></Keypoint>"
		end
		tag(out, "NumberSequence", prop, "<keypoints>" .. table.concat(b) .. "</keypoints>")
	elseif t == "ColorSequence" then
		local b = {}
		for _, kp in ipairs(v.Keypoints) do
			b[#b + 1] = "<Keypoint><time>" .. finite(kp.Time) .. "</time><color><R>" .. finite(kp.Value.R) .. "</R><G>" .. finite(kp.Value.G) .. "</G><B>" .. finite(kp.Value.B) .. "</B></color><envelope>" .. finite(kp.Envelope) .. "</envelope></Keypoint>"
		end
		tag(out, "ColorSequence", prop, "<keypoints>" .. table.concat(b) .. "</keypoints>")
	elseif t == "PhysicalProperties" then
		tag(out, "PhysicalProperties", prop, table.concat({
			"<Density>" .. finite(v.Density) .. "</Density>",
			"<Friction>" .. finite(v.Friction) .. "</Friction>",
			"<Elasticity>" .. finite(v.Elasticity) .. "</Elasticity>",
			"<FrictionWeight>" .. finite(v.FrictionWeight) .. "</FrictionWeight>",
			"<ElasticityWeight>" .. finite(v.ElasticityWeight) .. "</ElasticityWeight>",
		}))
	elseif t == "Font" then
		local fam = tostring(v.Family or "")
		tag(out, "Font", prop, table.concat({
			"<Family><url>" .. esc(fam) .. "</url></Family>",
			"<Weight>" .. tostring(v.Weight and v.Weight.Value or 400) .. "</Weight>",
			"<Style>" .. tostring(v.Style and v.Style.Value or 0) .. "</Style>",
		}))
	elseif t == "Content" then
		local s = tostring(v)
		if s ~= "" then tag(out, "Content", prop, "<url>" .. esc(s) .. "</url>") end
	elseif t == "Instance" then
		if refMap[v] then
			tag(out, "Ref", prop, refMap[v])
		end
	else
		recordDrop(t)
	end
end

local CURATED = {
	BasePart = { "Size", "CFrame", "Color", "Material", "Transparency", "Anchored", "CanCollide", "CanTouch", "CastShadow", "Reflectance" },
	MeshPart = { "MeshId", "TextureID", "RenderFidelity" },
	SpecialMesh = { "MeshId", "MeshType", "Scale" },
	Decal = { "Texture", "Transparency", "Color3" },
	Texture = { "Texture", "Transparency", "Color3" },
	GuiObject = { "Size", "Position", "AnchorPoint", "BackgroundColor3", "BackgroundTransparency", "Visible", "Text", "TextScaled", "TextColor3", "Image", "ZIndex" },
	Light = { "Brightness", "Range", "Color", "Enabled" },
	Sound = { "SoundId", "Volume", "Looped" },
	Attachment = { "CFrame" },
	LuaSourceContainer = { "Source", "Disabled" },
}

local emittedProps
local function serializeProps(inst, out)
	local names = namesFor(inst)
	emittedProps = {}
	if names then
		local n = 0
		for _, prop in ipairs(names) do
			if closed or stats.truncated then break end
			if not SKIP_PROPS[prop] and not emittedProps[prop] then
				emittedProps[prop] = true
				n = n + 1
				if n % 8 == 0 then breathe() end
				local okv, v = pcall(readProp, inst, prop)
				if okv then
					if v ~= nil then
						if forceAnchor and prop == "Anchored" then v = true end
						pcall(emitProp, out, inst, prop, v)
					end
				else
					stats.failedRead = stats.failedRead + 1
				end
			end
		end
		return
	end
	for class, props in pairs(CURATED) do
		local okA, isA = pcall(function() return inst:IsA(class) end)
		if okA and isA then
			for _, prop in ipairs(props) do
				if not emittedProps[prop] then
					emittedProps[prop] = true
					local okv, v = pcall(readProp, inst, prop)
					if okv and v ~= nil then
						if forceAnchor and prop == "Anchored" then v = true end
						pcall(emitProp, out, inst, prop, v)
					end
				end
			end
		end
	end
end

local function dumpRoot(inst, depth)
	if closed or stats.truncated or depth > 32 then return end
	if not isEmittable(inst) then return end
	breathe()

	local ref = refFor(inst)
	emitted[inst] = true
	stats.emitted = stats.emitted + 1

	pushHard('<Item class="' .. esc(inst.ClassName) .. '" referent="' .. ref .. '">')
	stats.openItem = stats.openItem + 1
	pushHard("<Properties>")
	stats.openProp = stats.openProp + 1

	local out = { '<string name="Name">' .. esc(inst.Name) .. "</string>" }
	if not stats.truncated then
		pcall(serializeProps, inst, out)
	end
	pushHard(table.concat(out))
	pushHard("</Properties>")
	stats.closeProp = stats.closeProp + 1

	if propCache[inst.ClassName] == false then
		pcall(scanInstanceAssets, inst)
	end

	if not stats.truncated then
		local ok, kids = pcall(readChildren, inst)
		if ok and kids then
			for _, k in ipairs(kids) do
				if stats.truncated or closed then break end
				if not emitted[k] and isEmittable(k) then
					dumpRoot(k, depth + 1)
				end
			end
		end
	end

	pushHard("</Item>")
	stats.closeItem = stats.closeItem + 1
end

--==================== root collection ====================
local function collectRoots()
	local roots, rootSet = {}, {}

	local function add(inst)
		if not inst or rootSet[inst] then return end
		if not isEmittable(inst) then return end
		for other in pairs(rootSet) do
			local okd, isDesc = pcall(function() return inst:IsDescendantOf(other) end)
			if okd and isDesc then return end
		end
		rootSet[inst] = true
		roots[#roots + 1] = inst
	end

	for _, name in ipairs(SERVICES) do
		local ok, svc = pcall(game.GetService, game, name)
		if ok and svc then add(svc) end
	end

	if getinstances then
		local ok, list = pcall(getinstances)
		if ok and type(list) == "table" then
			for _, inst in ipairs(list) do
				if inst ~= game then add(inst) end
			end
		end
	end

	if wantNil and getnilinstances then
		local ok, list = pcall(getnilinstances)
		if ok and type(list) == "table" then
			for _, inst in ipairs(list) do
				if inst ~= game and inst.Parent == nil then add(inst) end
			end
		end
	end

	if wantModules and getloadedmodules then
		local ok, list = pcall(getloadedmodules)
		if ok and type(list) == "table" then
			for _, inst in ipairs(list) do
				if inst.Parent == nil then add(inst) end
			end
		end
	end

	return roots
end

local function buildXML()
	refMap, emitted, buffer, bytes, refId = {}, {}, {}, 0, 0
	resetStats()

	local roots = collectRoots()

	local seen = {}
	for _, r in ipairs(roots) do
		if closed then break end
		pcall(assignRefs, r, 0, seen)
	end

	pushHard('<?xml version="1.0" encoding="utf-8"?>')
	pushHard('<roblox xmlns:xmime="http://www.w3.org/2005/05/xmlmime" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:noNamespaceSchemaLocation="http://www.roblox.com/roblox.xsd" version="4">')
	pushHard("<External>null</External><External>nil</External>")

	local total = #roots
	for i, r in ipairs(roots) do
		if closed or stats.truncated then break end
		pcall(dumpRoot, r, 0)
		if i % 2 == 0 or i == total then
			progress(0.15 + 0.75 * (i / math.max(total, 1)), ("serializing %d/%d  ·  %s"):format(i, total, human(bytes)))
		end
		breathe()
	end
	pushHard("</roblox>")

	local xml = table.concat(buffer)
	buffer = {}
	return xml
end

--==================== full validation ====================
local function scanXML(xml)
	local seen = {}
	local dupes = 0
	local badRef = 0
	local emptyClass = 0
	local refTargets = {}
	local pos = 1
	local len = #xml
	local lastYield = os.clock()

	while pos <= len do
		local s = xml:find("<", pos, true)
		if not s then break end

		if xml:sub(s, s + 8) == "<![CDATA[" then
			local ce = xml:find("]]>", s + 9, true)
			if not ce then break end
			pos = ce + 3
		elseif xml:sub(s, s + 3) == "<!--" then
			local ce = xml:find("-->", s + 4, true)
			if not ce then break end
			pos = ce + 3
		else
			local e = xml:find(">", s, true)
			if not e then break end

			if xml:sub(s, s + 1) == "</" then
				pos = e + 1
			elseif xml:sub(s, s + 5) == "<Item " then
				local tag = xml:sub(s, e)
				local cls = tag:match('class="([^"]*)"')
				local ref = tag:match('referent="([^"]*)"')
				if cls == "" then emptyClass = emptyClass + 1 end
				if ref then
					if not ref:match("^RBX%d+$") then badRef = badRef + 1 end
					if seen[ref] then dupes = dupes + 1 else seen[ref] = true end
				end
				pos = e + 1
			elseif xml:sub(s, s + 4) == "<Ref " then
				local close = xml:find("</Ref>", e, true)
				if close then
					local target = xml:sub(e + 1, close - 1)
					if target ~= "" then
						refTargets[target] = (refTargets[target] or 0) + 1
					end
					pos = close + 6
				else
					pos = e + 1
				end
			else
				pos = e + 1
			end
		end

		if os.clock() - lastYield > 0.25 then
			task.wait()
			lastYield = os.clock()
			if closed then break end
		end
	end

	local dangling = 0
	for target in pairs(refTargets) do
		if not seen[target] then dangling = dangling + 1 end
	end

	return {
		seen = seen,
		dupes = dupes,
		badRef = badRef,
		emptyClass = emptyClass,
		dangling = dangling,
	}
end

local function validateXML(xml)
	local errs, notes = {}, {}
	local len = #xml
	if len > MAX_BYTES then errs[#errs + 1] = ("payload %s over hard cap"):format(human(len)) end

	if xml:sub(1, 8) == "<roblox!" then
		notes[#notes + 1] = "binary payload, xml checks skipped"
		return errs, notes
	end

	local head = xml:sub(1, 64)
	if not head:match("^%s*<") then
		return { ("payload is not xml, starts %q"):format(head:gsub("%c", " ")) }, notes
	end
	if not xml:find("<roblox", 1, true) then
		errs[#errs + 1] = "no roblox root element"
	end
	if not xml:match("</roblox>%s*$") then
		errs[#errs + 1] = "missing closing root tag"
	end

	if stats.openItem ~= stats.closeItem then
		errs[#errs + 1] = ("unbalanced item tags %d/%d"):format(stats.openItem, stats.closeItem)
	end
	if stats.openProp ~= stats.closeProp then
		errs[#errs + 1] = ("unbalanced property tags %d/%d"):format(stats.openProp, stats.closeProp)
	end
	if stats.openProp ~= stats.openItem then
		errs[#errs + 1] = ("%d item(s) without properties"):format(stats.openItem - stats.openProp)
	end

	local _, ctrlCount = xml:gsub(CTRL_PATTERN, "")
	if ctrlCount > 0 then
		notes[#notes + 1] = ("%d control char(s) in output"):format(ctrlCount)
	end

	local scan = scanXML(xml)
	if scan.dupes > 0 then
		errs[#errs + 1] = ("%d duplicate referent(s)"):format(scan.dupes)
	end
	if scan.badRef > 0 then
		errs[#errs + 1] = ("%d invalid referent(s)"):format(scan.badRef)
	end
	if scan.emptyClass > 0 then
		errs[#errs + 1] = ("%d item(s) with empty class"):format(scan.emptyClass)
	end

	local cOpen, cClose = 0, 0
	local cp = 1
	while true do
		local i = xml:find("<![CDATA[", cp, true)
		if not i then break end
		cOpen = cOpen + 1
		cp = i + 9
	end
	cp = 1
	while true do
		local i = xml:find("]]>", cp, true)
		if not i then break end
		cClose = cClose + 1
		cp = i + 3
	end
	if cOpen ~= cClose then
		errs[#errs + 1] = ("unbalanced cdata %d/%d"):format(cOpen, cClose)
	end

	if scan.dangling > 0 then
		notes[#notes + 1] = ("%d ref(s) point outside the dump"):format(scan.dangling)
	end

	return errs, notes
end

--==================== export ====================
local function dumpName()
	return ("GameGrabber_%d_%d.rbxlx"):format(game.PlaceId, os.time())
end

local function zipName()
	return ("GameGrabber_%d_%d.zip"):format(game.PlaceId, os.time())
end

-- Only accept saveinstance results from configs that request
-- ScriptMode="Decompile". Fallback configs without it write empty Source
-- for every script, which is what caused watermark-only scripts.
local function trySaveInstance(path)
	local saver = rawget(_G, "saveinstance") or (syn and syn.saveinstance)
	if not saver then return false end
	local threads = (INTENSITY[intensity] or INTENSITY.balanced).threads
	local hasVerify = type(isfile) == "function"
	local hasSize = type(getfilesize) == "function"

	local function fileReady()
		if not hasVerify then return true end
		if not isfile(path) then return false end
		if hasSize then
			local ok, sz = pcall(getfilesize, path)
			return ok and type(sz) == "number" and sz > 0
		end
		return true
	end

	local function waitForFile()
		if not hasVerify then return true end
		for _ = 1, 15 do
			if fileReady() then return true end
			task.wait(0.2)
		end
		return fileReady()
	end

	local function cleanPath()
		if hasVerify and isfile(path) and type(delfile) == "function" then
			pcall(delfile, path)
		end
	end

	local candidates = {
		{
			FileName = path, SavePlayers = true, IsolatePlayers = false,
			MaxSize = 1024 * 1024 * 1024, MaxThreads = threads, ShowStatus = false,
			SafeMode = false, IgnoreSpecialProperties = false, IgnoreDefaultProps = false,
			ScriptMode = "Decompile",
		},
		{ FileName = path, MaxThreads = threads, ScriptMode = "Decompile" },
	}

	for _, arg in ipairs(candidates) do
		cleanPath()
		local ok = pcall(saver, arg)
		if ok and waitForFile() then
			return true
		end
		cleanPath()
	end
	return false
end

local function exportGame()
	local path = "GameGrabber_" .. os.time() .. math.random(1000, 9999) .. ".rbxlx"
	local hasFiles = writefile and isfile and readfile

	if hasFiles and trySaveInstance(path) then
		local stable, last, waited = 0, -1, 0
		while waited < 12 and not closed do
			task.wait(0.2)
			waited = waited + 0.2
			if isfile(path) then
				local sz = getfilesize and getfilesize(path) or 0
				if sz == last then stable = stable + 1 else stable = 0 end
				last = sz
				progress(math.min(0.9, 0.1 + (sz / (sz + 40 * 1048576)) * 0.8), ("saveinstance  ·  %s"):format(human(sz)))
				if stable >= 6 and sz > 0 then break end
			end
		end
		if not closed and isfile(path) and (getfilesize and getfilesize(path) or 1) > 0 then
			local data = readfile(path)
			pcall(delfile, path)
			return data, "saveinstance"
		end
		pcall(delfile, path)
		if closed then return nil, "closed" end
	end

	local xml = buildXML()
	progress(0.92, ("serialized %s"):format(human(#xml)))
	return xml, "manual"
end

--==================== upload chain ====================
local BOUNDARY_POOL = { "----WebKitFormBoundary", "----GeckoFormBoundary", "----FormBoundary", "----boundary" }

local function randomToken(n)
	local chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
	local t = {}
	for i = 1, n do
		local p = math.random(1, #chars)
		t[i] = chars:sub(p, p)
	end
	return table.concat(t)
end

local function buildMultipart(fields, fileField, fileName, data)
	local boundary = BOUNDARY_POOL[math.random(1, #BOUNDARY_POOL)] .. randomToken(math.random(14, 22))
	local parts = {}
	for _, f in ipairs(fields) do
		parts[#parts + 1] = "--" .. boundary
		parts[#parts + 1] = 'Content-Disposition: form-data; name="' .. f[1] .. '"'
		parts[#parts + 1] = ""
		parts[#parts + 1] = f[2]
	end
	parts[#parts + 1] = "--" .. boundary
	parts[#parts + 1] = 'Content-Disposition: form-data; name="' .. fileField .. '"; filename="' .. fileName .. '"'
	parts[#parts + 1] = "Content-Type: application/octet-stream"
	parts[#parts + 1] = ""
	parts[#parts + 1] = data
	parts[#parts + 1] = "--" .. boundary .. "--"
	parts[#parts + 1] = ""
	return table.concat(parts, "\r\n"), boundary
end

local function expiryHours()
	if expiry == "1h" then return 1 end
	if expiry == "12h" then return 12 end
	if expiry == "24h" then return 24 end
	if expiry == "72h" then return 72 end
	return 24
end

local function uploadGofile(data, fileName)
	local body, boundary = buildMultipart({}, "file", fileName, data)
	local endpoints = {
		"https://store1.gofile.io/uploadFile",
		"https://upload.gofile.io/uploadfile",
	}
	local lastErr = "no endpoint reached"
	for _, url in ipairs(endpoints) do
		local code, res = httpPost(
			url,
			body,
			{
				["Content-Type"] = "multipart/form-data; boundary=" .. boundary,
				["User-Agent"] = UA,
				["Accept"] = "application/json",
			}
		)
		if code == 200 and res then
			local ok, parsed = pcall(HttpService.JSONDecode, HttpService, res)
			if ok and type(parsed) == "table" then
				local dp = parsed.data and parsed.data.downloadPage
				if type(dp) == "string" and dp:find("^https?://") then return dp end
			end
			local link = res:match('"downloadPage"%s*:%s*"([^"]+)"')
			if link then return link end
		end
		lastErr = ("gofile HTTP %s: %s"):format(tostring(code), tostring(res):sub(1, 120))
	end
	return nil, lastErr
end

local function uploadCatbox(data, fileName)
	local body, boundary = buildMultipart(
		{ { "reqtype", "fileupload" } },
		"fileToUpload", fileName, data
	)
	local code, res = httpPost(
		"https://catbox.moe/user/api.php",
		body,
		{
			["Content-Type"] = "multipart/form-data; boundary=" .. boundary,
			["User-Agent"] = UA,
			["Accept"] = "*/*",
		}
	)
	if code == 200 and res and res:find("^https?://") then
		return (res:gsub("%s+$", ""))
	end
	return nil, ("Catbox HTTP %s: %s"):format(tostring(code), tostring(res):sub(1, 120))
end

local function uploadTempFileOrg(data, fileName, hours)
	local body, boundary = buildMultipart(
		{ { "expire", tostring(hours) } },
		"file", fileName, data
	)
	local code, res = httpPost(
		"https://tempfile.org/api/upload",
		body,
		{
			["Content-Type"] = "multipart/form-data; boundary=" .. boundary,
			["User-Agent"] = UA,
			["Accept"] = "application/json",
		}
	)
	if code == 200 and res then
		local ok, parsed = pcall(HttpService.JSONDecode, HttpService, res)
		if ok and type(parsed) == "table" then
			if parsed.url then return parsed.url end
			if parsed.link then return parsed.link end
			if parsed.data and parsed.data.url then return parsed.data.url end
		end
		local link = res:match('"url"%s*:%s*"([^"]+)"')
		if link then return link end
	end
	return nil, ("TempFile.org HTTP %s: %s"):format(tostring(code), tostring(res):sub(1, 120))
end

local function upload0x0(data, fileName, hours)
	local body, boundary = buildMultipart(
		{ { "expires", tostring(hours) } },
		"file", fileName, data
	)
	local code, res = httpPost(
		"https://0x0.st",
		body,
		{
			["Content-Type"] = "multipart/form-data; boundary=" .. boundary,
			["User-Agent"] = UA_0X0,
			["Accept"] = "*/*",
		}
	)
	if code == 200 and res and res:find("^https?://") then
		return (res:gsub("%s+$", ""))
	end
	return nil, ("0x0.st HTTP %s: %s"):format(tostring(code), tostring(res):sub(1, 120))
end

local function uploadTempSh(data, fileName)
	local body, boundary = buildMultipart({}, "file", fileName, data)
	local code, res = httpPost(
		"https://temp.sh/upload",
		body,
		{
			["Content-Type"] = "multipart/form-data; boundary=" .. boundary,
			["User-Agent"] = UA,
			["Accept"] = "*/*",
		}
	)
	if code == 200 and res and res:find("^https?://") then
		return (res:gsub("%s+$", ""))
	end
	return nil, ("Temp.sh HTTP %s: %s"):format(tostring(code), tostring(res):sub(1, 120))
end

local function uploadLitterbox(data, fileName, expiryStr)
	local body, boundary = buildMultipart(
		{ { "reqtype", "fileupload" }, { "time", expiryStr } },
		"fileToUpload", fileName, data
	)
	local code, res = httpPost(
		"https://litterbox.catbox.moe/resources/internals/api.php",
		body,
		{
			["Content-Type"] = "multipart/form-data; boundary=" .. boundary,
			["User-Agent"] = UA,
			["Accept"] = "*/*",
			["Origin"] = "https://litterbox.catbox.moe",
			["Referer"] = "https://litterbox.catbox.moe/",
		}
	)
	if code == 200 and res and res:find("^https?://") then
		return (res:gsub("%s+$", ""))
	end
	return nil, ("Litterbox HTTP %s: %s"):format(tostring(code), tostring(res):sub(1, 120))
end

local function uploadTmpfiles(data, fileName)
	local body, boundary = buildMultipart({}, "file", fileName, data)
	local code, res = httpPost(
		"https://tmpfiles.org/api/v1/upload",
		body,
		{
			["Content-Type"] = "multipart/form-data; boundary=" .. boundary,
			["User-Agent"] = UA,
			["Accept"] = "application/json",
		}
	)
	if code == 200 and res then
		local link = res:match('"url"%s*:%s*"([^"]+)"')
		if link then
			link = link:gsub("^(https?://)tmpfiles%.org/", "%1tmpfiles.org/dl/")
			return link
		end
	end
	return nil, ("tmpfiles HTTP %s: %s"):format(tostring(code), tostring(res):sub(1, 120))
end

local function uploadUguu(data, fileName)
	local body, boundary = buildMultipart({}, "files[]", fileName, data)
	local code, res = httpPost(
		"https://uguu.se/upload?output=text",
		body,
		{
			["Content-Type"] = "multipart/form-data; boundary=" .. boundary,
			["User-Agent"] = UA,
			["Accept"] = "*/*",
		}
	)
	if code == 200 and res then
		local link = res:match("https?://[%w%._%-/]+")
		if link then return (link:gsub("%s+$", "")) end
	end
	return nil, ("Uguu HTTP %s: %s"):format(tostring(code), tostring(res):sub(1, 120))
end

local MB = 1024 * 1024
local GB = 1024 * 1024 * 1024

local UPLOAD_CHAIN = {
	{ name = "gofile.io",     maxBytes = 10 * GB,  fn = function(d, n) return uploadGofile(d, n) end },
	{ name = "Temp.sh",       maxBytes = 4 * GB,   fn = function(d, n) return uploadTempSh(d, n) end },
	{ name = "Litterbox",     maxBytes = 1 * GB,   fn = function(d, n) return uploadLitterbox(d, n, expiry) end },
	{ name = "0x0.st",        maxBytes = 512 * MB, fn = function(d, n) return upload0x0(d, n, expiryHours()) end },
	{ name = "Catbox",        maxBytes = 200 * MB, fn = function(d, n) return uploadCatbox(d, n) end },
	{ name = "TempFile.org",  maxBytes = 100 * MB, fn = function(d, n) return uploadTempFileOrg(d, n, math.min(expiryHours(), 48)) end },
	{ name = "tmpfiles",      maxBytes = 100 * MB, fn = function(d, n) return uploadTmpfiles(d, n) end },
	{ name = "Uguu",          maxBytes = 128 * MB, fn = function(d, n) return uploadUguu(d, n) end },
}

local function upload(data, givenName)
	local fileName = givenName or dumpName()
	local size = #data
	local errors = {}
	local skipped = {}

	for _, svc in ipairs(UPLOAD_CHAIN) do
		if closed then return nil, "closed" end
		if svc.maxBytes and size > svc.maxBytes then
			skipped[#skipped + 1] = ("%s (>%s)"):format(svc.name, human(svc.maxBytes))
		else
			progress(0.96, ("uploading %s -> %s..."):format(human(size), svc.name))
			local ok, url, err = pcall(svc.fn, data, fileName)
			if closed then return nil, "closed" end
			if ok and url and url:find("^https?://") then
				print(("[GameGrabber] upload ok via %s: %s"):format(svc.name, url))
				return url, svc.name
			end
			local msg = ok and tostring(err or "no url returned") or ("exception: " .. tostring(url))
			errors[#errors + 1] = svc.name .. " (" .. msg .. ")"
			print(("[GameGrabber] upload failed via %s: %s"):format(svc.name, msg))
			if not closed then task.wait(0.5) end
		end
	end

	local out = ("payload %s · "):format(human(size)) .. table.concat(errors, " | ")
	if #skipped > 0 then
		out = out .. " | skipped: " .. table.concat(skipped, ", ")
	end
	return nil, out
end

--==================== report ====================
local function dropSummary()
	local parts = {}
	for t, n in pairs(stats.dropped) do parts[#parts + 1] = ("%s x%d"):format(t, n) end
	table.sort(parts)
	if #parts == 0 then return "nothing dropped" end
	return table.concat(parts, ", ")
end

local function assetsSummary()
	if (stats.assetsFound or 0) == 0 then return nil end
	local written = stats.assetsSaved or 0
	local fetched = stats.assetsFetched or 0
	local invalid = stats.assetsInvalid or 0
	local failed = stats.assetsFailed or 0
	local skipped = stats.assetsSkipped or 0
	local parts = {}
	if written > 0 then parts[#parts + 1] = ("%d written"):format(written) end
	if fetched > written then parts[#parts + 1] = ("%d fetched (not written)"):format(fetched - written) end
	if invalid > 0 then parts[#parts + 1] = ("%d invalid"):format(invalid) end
	if failed > 0 then parts[#parts + 1] = ("%d failed"):format(failed) end
	if skipped > 0 then parts[#parts + 1] = ("%d skipped"):format(skipped) end
	if #parts == 0 then parts[#parts + 1] = "none saved" end
	return ("assets %s / %d found"):format(table.concat(parts, ", "), stats.assetsFound)
end

--==================== ui ====================
local vp = workspace.CurrentCamera and workspace.CurrentCamera.ViewportSize or Vector2.new(900, 700)
local winW = math.clamp(vp.X * (isMobile and 0.94 or 0.62), 320, 620)
local winH = math.clamp(vp.Y * (isMobile and 0.78 or 0.72), 300, 540)

local linkBox, reportPara, setLink, setReport
local activeThread = nil

local Window = WindUI:CreateWindow({
	Title = "GameGrabber",
	Icon = "download",
	Author = "rnxl",
	Folder = "GameGrabber",
	Size = UDim2.fromOffset(winW, winH),
	Theme = "Dark",
	Transparent = true,
	HideSearchBar = isMobile,
	SideBarWidth = isMobile and 132 or 190,
})

pcall(function()
	Window:EditOpenButton({
		Title = "Grab",
		Icon = "download",
		CornerRadius = UDim.new(0, 18),
		Color = ColorSequence.new(Color3.fromHex("6C5CE7"), Color3.fromHex("8E7CFF")),
		Draggable = true,
	})
end)

local Tab = Window:Tab({ Title = "Dump", Icon = "download" })

pcall(function()
	if Window.OnClose and type(Window.OnClose) == "function" then
		Window:OnClose(function() runCleanup() end)
	end
end)

pcall(function()
	if Window.CloseButton and Window.CloseButton.MouseButton1Click then
		Window.CloseButton.MouseButton1Click:Connect(function() runCleanup() end)
	end
end)

onCleanup(function()
	busy = false
	if activeThread then pcall(task.cancel, activeThread) end
	activeThread = nil
end)

onCleanup(function()
	if refMap then refMap = {} end
	if emitted then emitted = {} end
	if buffer then buffer = {} end
	if stats and stats.dropped then stats.dropped = {} end
	propCache = {}
	bytes = 0
	refId = 0
	assetsRoot = nil
	resetStats()
end)

onCleanup(function()
	linkBox = nil
	reportPara = nil
	setLink = nil
	setReport = nil
	barSet = nil
	lastLink = ""
end)

onCleanup(function()
	pcall(function()
		if Window and Window.Destroy then Window:Destroy() end
	end)
	Window = nil
	Tab = nil
	WindUI = nil
end)

onCleanup(function()
	pcall(function()
		for _, k in ipairs({ "GameGrabber", "GameGrabberThread" }) do
			if rawget(_G, k) then rawset(_G, k, nil) end
		end
	end)
end)

--==================== safe widget layer ====================
local function safeSection(title)
	if Tab.Section then
		local ok = pcall(function() Tab:Section({ Title = title }) end)
		if ok then return end
	end
	if Tab.Divider then pcall(function() Tab:Divider() end) end
end

local function safeParagraph(o)
	local ok, res = pcall(function() return Tab:Paragraph(o) end)
	if ok then return res end
	warn("[GameGrabber] Paragraph failed: " .. tostring(res))
	return nil
end

local function safeDropdown(o)
	local ok, res = pcall(function() return Tab:Dropdown(o) end)
	if ok then return res end
	warn("[GameGrabber] Dropdown failed: " .. tostring(res))
	return nil
end

local function safeToggle(o)
	local ok, res = pcall(function() return Tab:Toggle(o) end)
	if ok then return res end
	warn("[GameGrabber] Toggle failed: " .. tostring(res))
	return nil
end

local function safeInput(o)
	local ok, res = pcall(function() return Tab:Input(o) end)
	if ok then return res end
	warn("[GameGrabber] Input failed: " .. tostring(res))
	return nil
end

local function safeButton(o)
	local ok, res = pcall(function() return Tab:Button(o) end)
	if ok then return res end
	warn("[GameGrabber] Button failed: " .. tostring(res))
	return nil
end

--==================== ui build ====================
safeParagraph({
	Title = "GameGrabber",
	Desc = "Pulls every readable instance, property and script into a single rbxlx, stamps each script, validates the result, captures every referenced texture/mesh/asset into an assets folder with a manifest, packages the whole thing into a zip, then uploads it to a chain of file hosts with per-host size gates. Client-only services are skipped. Downloaded assets are validated before write. Scripts with empty Source get an explicit empty-source marker instead of the standard watermark so the user knows the executor could not read them. Closing the window wipes every buffer and reference this script holds.",
})

do
	local ok, obj = pcall(function() return Tab:ProgressBar({ Title = "Progress", Value = 0, Max = 100 }) end)
	if ok and obj then
		local statusPara = safeParagraph({ Title = "Status", Desc = "idle" })
		barSet = function(f, txt)
			if closed then return end
			pcall(function() obj:Set(f * 100) end)
			if statusPara and statusPara.SetDesc then pcall(function() statusPara:SetDesc(txt or "") end)
			elseif statusPara and statusPara.Set then pcall(function() statusPara:Set(txt or "") end) end
		end
	else
		local p = safeParagraph({ Title = "Status", Desc = "" })
		barSet = function(f, txt)
			if closed then return end
			local n = math.floor(f * 16)
			local s = string.rep("#", n) .. string.rep("-", 16 - n) .. ("  %d%%"):format(math.floor(f * 100))
			if p and p.SetDesc then pcall(function() p:SetDesc(s .. "\n" .. (txt or "")) end)
			elseif p and p.Set then pcall(function() p:Set(s .. "\n" .. (txt or "")) end) end
		end
	end
end

safeSection("Pacing")

safeDropdown({
	Title = "Intensity",
	Desc = "gentle keeps the game playable, fast finishes sooner",
	Values = { "gentle", "balanced", "fast" },
	Value = "balanced",
	Callback = function(v)
		if INTENSITY[v] then
			intensity = v
			yieldBudget = INTENSITY[v].budget
		end
	end,
})

safeSection("Header")

safeToggle({
	Title = "Stamp every script",
	Desc = "Prepends the header to each script source with content; empty sources get an explicit marker",
	Value = true,
	Callback = function(v) markEnabled = v end,
})

safeInput({
	Title = "Credit",
	Placeholder = "github.com/you/tool.lua",
	Value = markText,
	Callback = function(v)
		if v and v ~= "" then markText = v end
	end,
})

safeSection("Options")

safeDropdown({
	Title = "Link lifetime",
	Desc = "how long the link stays alive (24h recommended)",
	Values = { "1h", "12h", "24h", "72h" },
	Value = "24h",
	Callback = function(v) expiry = v end,
})

safeToggle({
	Title = "Include nil instances",
	Desc = "server objects that leaked into nil, often server scripts",
	Value = true,
	Callback = function(v) wantNil = v end,
})

safeToggle({
	Title = "Include loaded modules",
	Desc = "ModuleScripts currently loaded in memory",
	Value = true,
	Callback = function(v) wantModules = v end,
})

safeToggle({
	Title = "Grab textures, meshes, models",
	Desc = "downloads every rbxassetid referenced by the dump into an assets folder; responses are validated before write",
	Value = true,
	Callback = function(v) grabAssets = v end,
})

safeToggle({
	Title = "Package as zip",
	Desc = "bundles dump + assets + manifest into a single zip for upload",
	Value = true,
	Callback = function(v) packageZip = v end,
})

safeToggle({
	Title = "Anchor all parts",
	Desc = "stops the map collapsing when you open it",
	Value = false,
	Callback = function(v) forceAnchor = v end,
})

safeToggle({
	Title = "Export only",
	Desc = "skip the upload, save to the workspace folder",
	Value = false,
	Callback = function(v) exportOnly = v end,
})

safeSection("Run")

safeButton({
	Title = "Start",
	Desc = "dump everything and get a link",
	Icon = "upload",
	Callback = function()
		if busy or closed then return end
		busy = true
		lastYield = os.clock()
		progress(0.02, "starting...")
		notify("Working", "dumping, this takes a while on big maps", "blue")

		activeThread = task.spawn(function()
			local ok, data, method = pcall(exportGame)
			if closed then busy = false return end
			if not ok or not data or #data < 300 then
				busy = false
				progress(0, "failed")
				if setReport then setReport("export failed: could not read game data") end
				notify("Export failed", "could not read game data", "red")
				return
			end

			local stamped = 0
			local emptyMarked = 0
			if markEnabled then
				if markText ~= "" then
					local okw, marked, n = pcall(injectWatermark, data)
					if okw and marked then data, stamped = marked, (n or 0) end
				end
				local oke, emarked, en = pcall(markEmptySources, data)
				if oke and emarked then data, emptyMarked = emarked, (en or 0) end
			end
			if emptyMarked > 0 then
				print(("[GameGrabber] marked %d empty source(s) — executor could not read Source for those scripts"):format(emptyMarked))
			end

			progress(0.94, "validating")
			task.wait()
			if closed then busy = false return end

			local errs, notes = validateXML(data)
			local noteText = table.concat(notes, " · ")
			if #errs > 0 then
				busy = false
				progress(0, "invalid")
				if setReport then setReport("validation failed: " .. table.concat(errs, " · ")) end
				notify("Validation failed", table.concat(errs, " · "), "red")
				return
			end
			task.wait()
			if closed then busy = false return end

			local manifestJson = nil
			local zipData = nil
			local zipErr = nil

			if grabAssets then
				progress(0.945, ("assets  ·  %d found"):format(#assetOrder))
				task.wait()
				downloadAssets()
				if closed then busy = false return end
				manifestJson = writeManifestFiles()
				if closed then busy = false return end

				if packageZip and stats.assetsSaved and stats.assetsSaved > 0 then
					progress(0.975, "packaging zip...")
					task.wait()
					local okz, zdata, zerr = pcall(buildPackageZip, data, manifestJson)
					if okz and zdata then
						zipData = zdata
					else
						zipErr = tostring(zerr or zdata or "zip build failed")
						print("[GameGrabber] zip skipped: " .. zipErr)
					end
					if closed then busy = false return end
				end
			end

			local summary = ("kept %s · stamped %d · %s%s"):format(
				human(#data), stamped, dropSummary(),
				stats.truncated and " · truncated" or ""
			) .. (noteText ~= "" and (" · " .. noteText) or "")
			if stats.skippedBone > 0 then
				summary = summary .. (" · skipped %d orphan bone(s)"):format(stats.skippedBone)
			end
			if stats.skippedService > 0 then
				summary = summary .. (" · skipped %d non-place service(s)"):format(stats.skippedService)
			end
			if emptyMarked > 0 then
				summary = summary .. (" · %d empty source(s)"):format(emptyMarked)
			end
			local aSum = assetsSummary()
			if aSum then summary = summary .. " · " .. aSum end
			if data:sub(1, 8) == "<roblox!" then
				summary = summary .. " · binary"
			end
			if setReport then setReport(summary) end

			if emptyMarked > 0 then
				notify("Empty sources", ("%d script(s) had no readable Source — marked with '-- [GameGrabber] empty source'"):format(emptyMarked), "orange")
			end

			if exportOnly then
				local name = dumpName()
				local saved = writefile and pcall(writefile, name, data)
				busy = false
				progress(1, ("saved %s"):format(human(#data)))
				if saved then
					if setReport then setReport(summary .. (" · saved -> %s"):format(name)) end
					notify("Saved", ("%s via %s · %d stamped -> %s"):format(human(#data), method, stamped, name), "green")
				else
					if setReport then setReport(summary .. " · save failed: no writefile") end
					notify("Save failed", "no writefile in this executor", "red")
				end
				return
			end

			local url, hostOrErr = nil, nil
			local uploadedAs = ""

			if zipData then
				progress(0.985, ("uploading zip %s..."):format(human(#zipData)))
				url, hostOrErr = upload(zipData, zipName())
				uploadedAs = "zip"
				if not url and not closed then
					print("[GameGrabber] zip upload failed, falling back to xml")
					zipData = nil
					url, hostOrErr = upload(data, dumpName())
					uploadedAs = "xml"
				end
			else
				url, hostOrErr = upload(data, dumpName())
				uploadedAs = "xml"
			end

			busy = false
			if closed then return end
			if not url then
				progress(0, "all hosts failed")
				if setReport then setReport(summary .. (" · upload failed: %s"):format(tostring(hostOrErr))) end
				notify("Upload failed", "every host failed: " .. tostring(hostOrErr), "red")
				return
			end
			lastLink = url
			progress(1, "done")
			if setLink then setLink(url) end
			local finalLine = summary
			if uploadedAs == "zip" then
				finalLine = finalLine .. (" · zip %s · uploaded via %s"):format(human(#zipData), tostring(hostOrErr))
			else
				if zipErr then
					finalLine = finalLine .. (" · zip skipped: %s"):format(zipErr)
				end
				finalLine = finalLine .. (" · uploaded via %s"):format(tostring(hostOrErr))
			end
			if setReport then setReport(finalLine) end
			local copied = copy(url)
			notify("Done", (copied and "link copied · " or "link ready · ") .. stamped .. " stamped · " .. uploadedAs .. " · " .. tostring(hostOrErr) .. " · " .. url, "green")
		end)
	end,
})

safeSection("Result")

linkBox = safeInput({
	Title = "Download link",
	Placeholder = "appears here",
	Value = "",
})

reportPara = safeParagraph({
	Title = "Report",
	Desc = "no dump yet",
})

do
	local box = linkBox
	setLink = function(s)
		if not box or closed then return end
		if pcall(function() box:SetValue(s) end) then return end
		if pcall(function() box:Set(s) end) then return end
		pcall(function() box.Value = s end)
	end
end

do
	local para = reportPara
	setReport = function(s)
		if not para or closed then return end
		if pcall(function() para:SetDesc(s) end) then return end
		if pcall(function() para:Set(s) end) then return end
		pcall(function() para.Desc = s end)
	end
end

safeButton({
	Title = "Copy link",
	Desc = "copy the last link to the clipboard",
	Icon = "copy",
	Callback = function()
		if lastLink == "" then
			notify("Nothing yet", "run a dump first", "orange")
		elseif copy(lastLink) then
			notify("Copied", lastLink, "green")
		else
			notify("No clipboard", "long-press the link field to copy manually", "orange")
		end
	end,
})

safeParagraph({
	Title = "Notes",
	Desc = "server scripts only appear if the executor can decompile them or they leaked into nil. terrain geometry, ServerStorage contents and CSG data are usually unrecoverable. 2 GB hard cap on XML. 1 GB total assets, 256 MB per asset. Bones whose parent is not a BasePart or Bone are skipped. Client-only services are skipped so Studio opens the dump cleanly. Downloaded assets are validated against image/mesh/sound magic bytes; HTML/JSON error pages are rejected. Scripts with empty Source (executor could not read/decompile) are marked with '-- [GameGrabber] empty source' instead of getting the standard watermark; the summary reports how many. Upload chain: gofile.io (10 GB) -> Temp.sh (4 GB) -> Litterbox (1 GB) -> 0x0.st (512 MB) -> Catbox (200 MB) -> TempFile.org (100 MB) -> tmpfiles (100 MB) -> Uguu (128 MB). Hosts smaller than the payload are skipped. Closing the window wipes in-memory state; downloaded files stay on disk.",
})

pcall(function() Window:SelectTab(1) end)
notify("Ready", "options set, hit Start", "green")
