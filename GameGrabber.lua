--[[
	GameGrabber
	dumps the current game to a single rbxlx and mirrors it to litterbox
	github.com/rnxl/GameGrabber.lua

	execute in-game. mobile + pc.
]]

if not game:IsLoaded() then game.Loaded:Wait() end

local UIS = game:GetService("UserInputService")
local HttpService = game:GetService("HttpService")
local isMobile = UIS.TouchEnabled and not UIS.KeyboardEnabled

local WINDUI_URL = "https://github.com/Footagesus/WindUI/releases/latest/download/main.lua"
local UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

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

local stats
local function resetStats()
	stats = { dropped = {}, failedRead = 0, refMiss = 0, truncated = false, emitted = 0 }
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

local function notify(t, c, color)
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
			if ok and type(res) == "table" and res.StatusCode then return res.StatusCode, res.Body end
		end
	end
	local ok, res = pcall(function()
		return HttpService:RequestAsync({ Url = url, Method = "POST", Headers = headers, Body = body })
	end)
	if ok and res then return res.StatusCode, res.Body end
	return nil, "no usable HTTP function"
end

local function copy(text)
	local fn = rawget(_G, "setclipboard") or (syn and syn.setclipboard) or toclipboard
	if fn then pcall(fn, text) return true end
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
	local safe = buildMark():gsub("%%", "%%%%")
	local out, n = xml:gsub('(<ProtectedString name="Source">%s*<!%[CDATA%[)', "%1" .. safe)
	return out, n or 0
end

--==================== progress ====================
local barSet
local function progress(f, txt)
	f = math.clamp(f or 0, 0, 1)
	if barSet then pcall(barSet, f, txt) end
end

--==================== buffer ====================
local refMap, emitted, buffer, bytes, refId = {}, {}, {}, 0, 0

-- content push: refuses once the soft budget is spent
local function push(s)
	if stats.truncated or bytes >= SOFT_LIMIT then
		stats.truncated = true
		return false
	end
	buffer[#buffer + 1] = s
	bytes = bytes + #s
	return true
end

-- structural push: always lands, covered by the tail reserve
local function pushHard(s)
	buffer[#buffer + 1] = s
	bytes = bytes + #s
end

--==================== refs ====================
-- assign once, never overwrite
local function assignRefs(inst, depth)
	if refMap[inst] or depth > 32 then return end
	refId = refId + 1
	refMap[inst] = "RBX" .. refId
	local ok, kids = pcall(function() return inst:GetChildren() end)
	if ok and kids then
		for _, k in ipairs(kids) do assignRefs(k, depth + 1) end
	end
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
		local r = refMap[v]
		if r then tag(out, "Ref", prop, r) else stats.refMiss = stats.refMiss + 1 end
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

local function serializeProps(inst, out)
	local ok, names = pcall(function() return inst:GetProperties() end)
	if ok and type(names) == "table" then
		for _, prop in ipairs(names) do
			if stats.truncated then break end
			if not SKIP_PROPS[prop] then
				local okv, v = pcall(function() return inst[prop] end)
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
				local okv, v = pcall(function() return inst[prop] end)
				if okv and v ~= nil then
					if forceAnchor and prop == "Anchored" then v = true end
					pcall(emitProp, out, inst, prop, v)
				end
			end
		end
	end
end

local function dumpRoot(inst, depth)
	if stats.truncated or depth > 32 then return end
	local ref = refMap[inst]
	if not ref then
		refId = refId + 1
		ref = "RBX" .. refId
		refMap[inst] = ref
	end
	emitted[inst] = true
	stats.emitted = stats.emitted + 1

	pushHard('<Item class="' .. esc(inst.ClassName) .. '" referent="' .. ref .. '">')
	pushHard("<Properties>")
	local out = { '<string name="Name">' .. esc(inst.Name) .. "</string>" }
	pcall(serializeProps, inst, out)
	pushHard(table.concat(out))
	pushHard("</Properties>")

	local ok, kids = pcall(function() return inst:GetChildren() end)
	if ok and kids then
		for _, k in ipairs(kids) do
			if stats.truncated then break end
			if not emitted[k] then pcall(dumpRoot, k, depth + 1) end
		end
	end
	pushHard("</Item>")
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
	for _, r in ipairs(roots) do pcall(assignRefs, r, 0) end

	pushHard('<?xml version="1.0" encoding="utf-8"?>')
	pushHard('<roblox xmlns:xmime="http://www.w3.org/2005/05/xmlmime" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:noNamespaceSchemaLocation="http://www.roblox.com/roblox.xsd" version="4">')
	pushHard("<External>null</External><External>nil</External>")

	local total = #roots
	for i, r in ipairs(roots) do
		if stats.truncated then break end
		pcall(dumpRoot, r, 0)
		if i % 2 == 0 or i == total then
			progress(0.15 + 0.75 * (i / math.max(total, 1)), ("serializing %d/%d  ·  %s"):format(i, total, human(bytes)))
		end
	end
	pushHard("</roblox>")

	local xml = table.concat(buffer)
	buffer = {}
	return xml
end

--==================== validation ====================
local function validateXML(xml)
	local errs, notes = {}, {}
	if not xml:find("^%s*<?xml") and not xml:find("^%s*<roblox") then
		return { "not an xml document" }, notes
	end
	if not xml:match("</roblox>%s*$") then errs[#errs + 1] = "missing closing root tag" end

	local open, close = 0, 0
	for _ in xml:gmatch("<Item ") do open = open + 1 end
	for _ in xml:gmatch("</Item>") do close = close + 1 end
	if open ~= close then errs[#errs + 1] = ("unbalanced item tags %d/%d"):format(open, close) end

	local pOpen, pClose = 0, 0
	for _ in xml:gmatch("<Properties>") do pOpen = pOpen + 1 end
	for _ in xml:gmatch("</Properties>") do pClose = pClose + 1 end
	if pOpen ~= pClose then errs[#errs + 1] = ("unbalanced property tags %d/%d"):format(pOpen, pClose) end
	if pOpen ~= open then errs[#errs + 1] = ("%d item(s) without properties"):format(open - pOpen) end

	local cOpen, cClose = 0, 0
	for _ in xml:gmatch("<!%[CDATA%[") do c
