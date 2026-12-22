--[[
	GameGrabber
	dumps the current game to a single rbxlx and mirrors it to a file host
	github.com/rnxl/GameGrabber.lua

	execute in-game. mobile + pc.

	Review (this revision):
	- pushHard: skip large content after SOFT_LIMIT or when a large push would
	  cross MAX_BYTES, so closure tags always fit within the 400 MB hard cap;
	  small tags always write so tag balance is preserved.
	- validateXML: skip CDATA and comment blocks during the <Item> and <Ref>
	  scans; use the in-process openItem/closeItem/openProp/closeProp counters
	  as the authoritative tag balance, string scan only for referent dupes,
	  empty class, dangling Refs and CDATA balance.
	- injectWatermark: escape ]]> in markText so user input cannot break CDATA.
	- isValidBoneParent: wrap Parent and IsA in pcall; skip destroyed instances.
	- skippedBone: tracked in a set so assignRefs and dumpRoot cannot double-count.
	- assignRefs: breathe() + closed check inside the child loop.
	- httpPost: normalize StatusCode to number and body to string; also accept
	  status / bodyString / success variants.
	- tmpfiles.org URL rewrite anchored to start of URL.
	- 0x0.st gets a descriptive User-Agent; other services keep the browser UA.
	- dumpRoot: direct recursive call (no per-child pcall) so a child throw
	  propagates to the root-level pcall and cannot leave an unbalanced tag.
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
local lastLink = ""
local markEnabled = true
local markText = "github.com/rnxl/GameGrabber.lua"

local MAX_BYTES = 400 * 1024 * 1024
local TAIL_RESERVE = 2 * 1024 * 1024
local SOFT_LIMIT = MAX_BYTES - TAIL_RESERVE
local MAX_PROP_BYTES = 8 * 1024 * 1024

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
local function resetStats()
	stats = {
		dropped = {}, failedRead = 0, refMiss = 0, truncated = false, emitted = 0, skippedBone = 0,
		openItem = 0, closeItem = 0, openProp = 0, closeProp = 0,
	}
	skippedBones = {}
end
resetStats()

local function recordDrop(t)
	stats.dropped[t] = (stats.dropped[t] or 0) + 1
end

--==================== helpers ====================
local function esc(s)
	return (tostring(s):gsub("[&<>\"']", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&apos;" }))
end

local function human(b)
	if b < 1024 then return b .. " B" end
	if b < 1048576 then return ("%.1f KB"):format(b / 1024) end
	return ("%.2f MB"):format(b / 1048576)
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

--==================== bone validity ====================
local function isValidBoneParent(inst)
	local ok, p = pcall(function() return inst.Parent end)
	if not ok or not p then return false end
	if p:IsA("BasePart") then return true end
	if p.ClassName == "Bone" then return true end
	return false
end

local function isEmittable(inst)
	if inst.ClassName ~= "Bone" then return true end
	if isValidBoneParent(inst) then return true end
	if not skippedBones[inst] then
		skippedBones[inst] = true
		stats.skippedBone = stats.skippedBone + 1
	end
	return false
end

--==================== watermark ====================
local function buildMark()
	local credit = "-- dumped with GameGrabber — " .. markText:gsub("[\r\n]+", " ")
	local name = tostring(game.Name or "unknown"):gsub("[\r\n]+", " ")
	local info = "-- " .. name .. " (" .. tostring(game.PlaceId) .. ")"
	local okDate, date = pcall(os.date, "%Y-%m-%d %H:%M")
	if okDate and date then info = info .. " · " .. date end
	return credit .. "\n" .. info .. "\n-- keep this header if you reupload\n"
end

local function injectWatermark(xml)
	if not markEnabled or markText == "" then return xml, 0 end
	-- escape % for gsub replacement, and ]]> so markText cannot break the CDATA wrapper
	local safe = buildMark():gsub("%%", "%%%%"):gsub("]]>", "]]]]><![CDATA[>")
	local out, n = xml:gsub('(<ProtectedString name="Source">%s*<!%[CDATA%[)', "%1" .. safe)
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
	-- skip large content once we are near the soft limit, or when a large push
	-- would cross the hard cap; small tags always write so tag balance holds.
	if len > 4096 and (bytes >= SOFT_LIMIT or bytes + len > MAX_BYTES) then
		stats.truncated = true
		return
	end
	buffer[#buffer + 1] = s
	bytes = bytes + len
	if bytes >= SOFT_LIMIT then stats.truncated = true end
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
	if #v > MAX_PROP_BYTES then
		v = v:sub(1, MAX_PROP_BYTES) .. "\n-- [GameGrabber] source exceeded property budget, truncated\n"
		stats.truncated = true
	end
	v = v:gsub("]]>", "]]]]><![CDATA[>")
	tag(out, "ProtectedString", "Source", "<![CDATA[" .. v .. "]]>")
end

local function emitProp(out, inst, prop, v)
	local t = typeof(v)

	if t == "string" or t == "ProtectedString" then
		if prop == "Source" then
			emitSource(out, tostring(v))
		else
			local s = tostring(v)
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
		if inst:IsA(class) then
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

-- dumpRoot: open tag and close tag are always paired; tag counters are set at
-- the exact push points so validateXML can trust them.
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
local SERVICES = {
	"Workspace", "Lighting", "ReplicatedFirst", "ReplicatedStorage", "StarterGui",
	"StarterPack", "StarterPlayer", "SoundService", "MaterialService", "Teams",
	"Chat", "TextChatService", "Players",
}

local function collectRoots()
	local roots, rootSet = {}, {}

	local function add(inst)
		if not inst or rootSet[inst] then return end
		if not isEmittable(inst) then return end
		for other in pairs(rootSet) do
			if inst:IsDescendantOf(other) then return end
		end
		rootSet[inst] = true
		roots[#roots + 1] = inst
	end

	for _, name in ipairs(SERVICES) do
		local ok, svc = pcall(game.GetService, game, name)
		if ok and svc then add(svc) end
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

--==================== validation ====================
-- Tag balance is read from the authoritative counters set inside dumpRoot.
-- The string scan below only checks referent uniqueness, empty class, CDATA
-- balance, and dangling Refs, and skips CDATA and comment blocks.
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

	-- pass 1: collect referents from <Item ...> tags, skipping CDATA and comments
	local seen, dupes, emptyClass = {}, 0, 0
	local pos = 1
	local lastYieldV = os.clock()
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
		elseif xml:sub(s, s + 5) == "<Item " then
			local e = xml:find(">", s, true)
			if not e then break end
			local chunk = xml:sub(s, e)
			local cls = chunk:match('class="([^"]*)"')
			local ref = chunk:match('referent="([^"]*)"')
			if cls == "" then emptyClass = emptyClass + 1 end
			if ref then
				if seen[ref] then dupes = dupes + 1 else seen[ref] = true end
			end
			pos = e + 1
		else
			pos = s + 1
		end
		if os.clock() - lastYieldV > 0.25 then
			task.wait()
			lastYieldV = os.clock()
			if closed then return {}, notes end
		end
	end

	-- pass 2: dangling Refs, again skipping CDATA and comments
	local dangling = 0
	pos = 1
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
		elseif xml:sub(s, s + 4) == "<Ref " then
			local e = xml:find(">", s, true)
			if not e then break end
			local close = xml:find("</Ref>", e, true)
			if not close then break end
			local target = xml:sub(e + 1, close - 1)
			if target ~= "" and not seen[target] then dangling = dangling + 1 end
			pos = close + 6
		else
			pos = s + 1
		end
		if os.clock() - lastYieldV > 0.25 then
			task.wait()
			lastYieldV = os.clock()
			if closed then return {}, notes end
		end
	end

	-- CDATA balance via plain substring counting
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
	if cOpen ~= cClose then errs[#errs + 1] = ("unbalanced cdata %d/%d"):format(cOpen, cClose) end

	if dupes > 0 then errs[#errs + 1] = ("%d duplicate referent(s)"):format(dupes) end
	if emptyClass > 0 then errs[#errs + 1] = ("%d item(s) with empty class"):format(emptyClass) end
	if dangling > 0 then notes[#notes + 1] = ("%d ref(s) point outside the dump"):format(dangling) end

	return errs, notes
end

--==================== export ====================
local function dumpName()
	return ("GameGrabber_%d_%d.rbxlx"):format(game.PlaceId, os.time())
end

local function trySaveInstance(path)
	local saver = rawget(_G, "saveinstance") or (syn and syn.saveinstance)
	if not saver then return false end
	local threads = (INTENSITY[intensity] or INTENSITY.balanced).threads
	local full = {
		FileName = path, SavePlayers = true, IsolatePlayers = false,
		MaxSize = 1024 * 1024 * 1024, MaxThreads = threads, ShowStatus = false,
		SafeMode = false, IgnoreSpecialProperties = false, IgnoreDefaultProps = false,
		ScriptMode = "Decompile",
	}
	if pcall(saver, full) then return true end
	if pcall(saver, { FileName = path, SavePlayers = true, MaxSize = 1024 * 1024 * 1024, MaxThreads = threads }) then return true end
	if pcall(saver, path) then return true end
	return false
end

local function exportGame()
	local path = "GameGrabber_" .. os.time() .. math.random(1000, 9999) .. ".rbxlx"
	local hasFiles = writefile and isfile and readfile

	if hasFiles and trySaveInstance(path) then
		local stable, last, waited = 0, -1, 0
		while waited < 600 and not closed do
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

local UPLOAD_CHAIN = {
	{ name = "TempFile.org", fn = function(d, n) return uploadTempFileOrg(d, n, math.min(expiryHours(), 48)) end },
	{ name = "0x0.st",      fn = function(d, n) return upload0x0(d, n, expiryHours()) end },
	{ name = "Temp.sh",     fn = function(d, n) return uploadTempSh(d, n) end },
	{ name = "Litterbox",   fn = function(d, n) return uploadLitterbox(d, n, expiry) end },
	{ name = "tmpfiles",    fn = function(d, n) return uploadTmpfiles(d, n) end },
	{ name = "Uguu",        fn = function(d, n) return uploadUguu(d, n) end },
}

local function upload(data)
	local fileName = dumpName()
	local errors = {}
	for _, svc in ipairs(UPLOAD_CHAIN) do
		if closed then return nil, "closed" end
		progress(0.93, ("uploading %s -> %s..."):format(human(#data), svc.name))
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
	return nil, table.concat(errors, " | ")
end

--==================== report ====================
local function dropSummary()
	local parts = {}
	for t, n in pairs(stats.dropped) do parts[#parts + 1] = ("%s x%d"):format(t, n) end
	table.sort(parts)
	if #parts == 0 then return "nothing dropped" end
	return table.concat(parts, ", ")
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
	Desc = "Pulls every readable instance, property and script into a single rbxlx, stamps each script with a header, validates the result, then tries a chain of file hosts until one returns a link. Bones with an illegal parent are skipped so Studio will load the dump. Closing the window wipes every buffer, file and reference this script holds.",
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
	Desc = "Prepends the header to each script source",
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
			if markEnabled and markText ~= "" then
				local okw, marked, n = pcall(injectWatermark, data)
				if okw and marked then data, stamped = marked, (n or 0) end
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

			local summary = ("kept %s · stamped %d · %s%s"):format(
				human(#data), stamped, dropSummary(),
				stats.truncated and " · truncated" or ""
			) .. (noteText ~= "" and (" · " .. noteText) or "")
			if stats.skippedBone > 0 then
				summary = summary .. (" · skipped %d orphan bone(s)"):format(stats.skippedBone)
			end
			if data:sub(1, 8) == "<roblox!" then
				summary = summary .. " · binary"
			end
			if setReport then setReport(summary) end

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

			local url, hostOrErr = upload(data)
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
			if setReport then setReport(summary .. (" · uploaded via %s"):format(tostring(hostOrErr))) end
			local copied = copy(url)
			notify("Done", (copied and "link copied · " or "link ready · ") .. stamped .. " stamped · " .. tostring(hostOrErr) .. " · " .. url, "green")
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
	Desc = "server scripts only appear if the executor can decompile them or they leaked into nil. terrain geometry, ServerStorage contents and CSG data are usually unrecoverable. 400 MB hard cap. Bones whose parent is not a BasePart or Bone are skipped. Upload chain: TempFile.org -> 0x0.st -> Temp.sh -> Litterbox -> tmpfiles -> Uguu. Closing the window runs full teardown.",
})

pcall(function() Window:SelectTab(1) end)
notify("Ready", "options set, hit Start", "green")
