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

local WindUI = loadstring(game:HttpGet("https://github.com/Footagesus/WindUI/releases/latest/download/main.lua"))()

--==================== state ====================
local busy = false
local expiry = "24h"
local exportOnly = false
local forceAnchor = false
local wantNil = true
local wantModules = true
local MAX_BYTES = 400 * 1024 * 1024
local lastLink = ""
local markEnabled = true
local markText = "github.com/rnxl/GameGrabber.lua"

--==================== helpers ====================
local function esc(s)
	return (tostring(s):gsub("[&<>\"']", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&apos;" }))
end

local function human(b)
	if b < 1024 then return b .. " B" end
	if b < 1048576 then return ("%.1f KB"):format(b / 1024) end
	return ("%.2f MB"):format(b / 1048576)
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

--==================== serializer ====================
local SKIP_PROPS = {
	Parent = true, ClassName = true, Name = true, RobloxLocked = true, Tags = true,
	Font = true, FontFace = true, PhysicalProperties = true, AttributesSerialize = true,
	SecurityCapabilities = true, Capabilities = true, Sandboxed = true,
}

local INT_PROPS = {
	ZIndex = true, LayoutOrder = true, BorderSizePixel = true, TextSize = true,
	MaxVisibleGraphemes = true, Rotation = true, SliceScale = true,
}

local refMap, buffer, bytes, refId = {}, {}, 0, 0

local function push(s)
	buffer[#buffer + 1] = s
	bytes = bytes + #s
end

local function assignRefs(inst, depth)
	if depth > 32 then return end
	refId = refId + 1
	refMap[inst] = "RBX" .. refId
	local ok, kids = pcall(function() return inst:GetChildren() end)
	if ok and kids then
		for _, k in ipairs(kids) do assignRefs(k, depth + 1) end
	end
end

local function emitProp(out, inst, prop, v)
	local t = typeof(v)
	local function tag(kind, body)
		out[#out + 1] = "<" .. kind .. ' name="' .. prop .. '">' .. body .. "</" .. kind .. ">"
	end
	if t == "string" then
		if prop == "Source" then
			tag("ProtectedString", "<![CDATA[" .. v:gsub("]]>", "]]]]><![CDATA[>") .. "]]>")
		else
			tag("string", esc(v))
		end
	elseif t == "boolean" then
		tag("bool", tostring(v))
	elseif t == "number" then
		if INT_PROPS[prop] then tag("int", tostring(math.floor(v))) else tag("float", string.format("%.6f", v)) end
	elseif t == "EnumItem" then
		tag("token", tostring(v.Value))
	elseif t == "Vector3" then
		tag("Vector3", "<X>" .. v.X .. "</X><Y>" .. v.Y .. "</Y><Z>" .. v.Z .. "</Z>")
	elseif t == "Vector2" then
		tag("Vector2", "<X>" .. v.X .. "</X><Y>" .. v.Y .. "</Y>")
	elseif t == "CFrame" then
		local c = { v:GetComponents() }
		local keys = { "X", "Y", "Z", "R00", "R01", "R02", "R10", "R11", "R12", "R20", "R21", "R22" }
		local b = {}
		for i = 1, 12 do b[#b + 1] = "<" .. keys[i] .. ">" .. c[i] .. "</" .. keys[i] .. ">" end
		tag("CoordinateFrame", table.concat(b))
	elseif t == "Color3" then
		if prop == "Color" then
			tag("Color3", "<R>" .. math.floor(v.R * 255) .. "</R><G>" .. math.floor(v.G * 255) .. "</G><B>" .. math.floor(v.B * 255) .. "</B>")
		else
			tag("Color3", "<R>" .. v.R .. "</R><G>" .. v.G .. "</G><B>" .. v.B .. "</B>")
		end
	elseif t == "BrickColor" then
		tag("int", tostring(v.Number))
	elseif t == "UDim" then
		tag("UDim", "<S>" .. v.Scale .. "</S><O>" .. v.Offset .. "</O>")
	elseif t == "UDim2" then
		tag("UDim2", "<XS>" .. v.X.Scale .. "</XS><XO>" .. v.X.Offset .. "</XO><YS>" .. v.Y.Scale .. "</YS><YO>" .. v.Y.Offset .. "</YO>")
	elseif t == "Rect" then
		tag("Rect", "<min><X>" .. v.Min.X .. "</X><Y>" .. v.Min.Y .. "</Y></min><max><X>" .. v.Max.X .. "</X><Y>" .. v.Max.Y .. "</Y></max>")
	elseif t == "NumberRange" then
		tag("NumberRange", "<min>" .. v.Min .. "</min><max>" .. v.Max .. "</max>")
	elseif t == "NumberSequence" then
		local b = {}
		for _, kp in ipairs(v.Keypoints) do
			b[#b + 1] = "<Keypoint><time>" .. kp.Time .. "</time><value>" .. kp.Value .. "</value><envelope>" .. kp.Envelope .. "</envelope></Keypoint>"
		end
		tag("NumberSequence", "<keypoints>" .. table.concat(b) .. "</keypoints>")
	elseif t == "ColorSequence" then
		local b = {}
		for _, kp in ipairs(v.Keypoints) do
			b[#b + 1] = "<Keypoint><time>" .. kp.Time .. "</time><color><R>" .. kp.Value.R .. "</R><G>" .. kp.Value.G .. "</G><B>" .. kp.Value.B .. "</B></color><envelope>" .. kp.Envelope .. "</envelope></Keypoint>"
		end
		tag("ColorSequence", "<keypoints>" .. table.concat(b) .. "</keypoints>")
	elseif t == "Content" then
		local s = tostring(v)
		if s ~= "" then tag("Content", "<url>" .. esc(s) .. "</url>") end
	elseif t == "Instance" then
		local r = refMap[v]
		if r then tag("Ref", r) end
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
			if not SKIP_PROPS[prop] and bytes < MAX_BYTES then
				local okv, v = pcall(function() return inst[prop] end)
				if okv and v ~= nil then
					if forceAnchor and prop == "Anchored" then v = true end
					pcall(emitProp, out, inst, prop, v)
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
	if bytes > MAX_BYTES or depth > 32 then return end
	local ref = refMap[inst] or ("RBX" .. tostring(#refMap))
	push('<Item class="' .. esc(inst.ClassName) .. '" referent="' .. ref .. '">')
	push("<Properties>")
	local out = { '<string name="Name">' .. esc(inst.Name) .. "</string>" }
	pcall(serializeProps, inst, out)
	push(table.concat(out))
	push("</Properties>")
	local ok, kids = pcall(function() return inst:GetChildren() end)
	if ok and kids then
		for _, k in ipairs(kids) do
			if bytes > MAX_BYTES then break end
			pcall(dumpRoot, k, depth + 1)
		end
	end
	push("</Item>")
end

local SERVICES = {
	"Workspace", "Lighting", "ReplicatedFirst", "ReplicatedStorage", "StarterGui",
	"StarterPack", "StarterPlayer", "SoundService", "MaterialService", "Teams",
	"Chat", "TextChatService", "Players",
}

local function buildXML()
	refMap, buffer, bytes, refId = {}, {}, 0, 0

	local roots = {}
	for _, name in ipairs(SERVICES) do
		local ok, svc = pcall(game.GetService, game, name)
		if ok and svc then roots[#roots + 1] = svc end
	end
	if wantNil and getnilinstances then
		local ok, nilInsts = pcall(getnilinstances)
		if ok and type(nilInsts) == "table" then
			for _, i in ipairs(nilInsts) do
				if i ~= game then roots[#roots + 1] = i end
			end
		end
	end
	if wantModules and getloadedmodules then
		local ok, mods = pcall(getloadedmodules)
		if ok and type(mods) == "table" then
			for _, m in ipairs(mods) do roots[#roots + 1] = m end
		end
	end

	for _, r in ipairs(roots) do pcall(assignRefs, r, 0) end

	push('<?xml version="1.0" encoding="utf-8"?>')
	push('<roblox xmlns:xmime="http://www.w3.org/2005/05/xmlmime" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:noNamespaceSchemaLocation="http://www.roblox.com/roblox.xsd" version="4">')
	push("<External>null</External><External>nil</External>")

	local total = #roots
	for i, r in ipairs(roots) do
		if bytes > MAX_BYTES then break end
		pcall(dumpRoot, r, 0)
		if i % 2 == 0 or i == total then
			progress(0.15 + 0.75 * (i / math.max(total, 1)), ("serializing %d/%d  ·  %s"):format(i, total, human(bytes)))
		end
	end
	push("</roblox>")
	local xml = table.concat(buffer)
	buffer = {}
	return xml
end

--==================== export ====================
local function dumpName()
	return ("GameGrabber_%d_%d.rbxlx"):format(game.PlaceId, os.time())
end

local function trySaveInstance(path)
	local saver = rawget(_G, "saveinstance") or (syn and syn.saveinstance)
	if not saver then return false end
	local full = {
		FileName = path, SavePlayers = true, IsolatePlayers = false,
		MaxSize = 1024 * 1024 * 1024, MaxThreads = 8, ShowStatus = false,
		SafeMode = false, IgnoreSpecialProperties = false, IgnoreDefaultProps = false,
		ScriptMode = "Decompile",
	}
	if pcall(saver, full) then return true end
	if pcall(saver, { FileName = path, SavePlayers = true, MaxSize = 1024 * 1024 * 1024 }) then return true end
	if pcall(saver, path) then return true end
	return false
end

local function exportGame()
	local path = "GameGrabber_" .. os.time() .. math.random(1000, 9999) .. ".rbxlx"
	local hasFiles = writefile and isfile and readfile

	if hasFiles and trySaveInstance(path) then
		local stable, last, waited = 0, -1, 0
		while waited < 600 do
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
		if isfile(path) and (getfilesize and getfilesize(path) or 1) > 0 then
			local data = readfile(path)
			pcall(delfile, path)
			return data, "saveinstance"
		end
		pcall(delfile, path)
	end

	local xml = buildXML()
	progress(0.92, ("serialized %s"):format(human(#xml)))
	return xml, "manual"
end

--==================== upload ====================
local function upload(data)
	local boundary = "----GameGrabber" .. math.random(100000, 999999)
	local body = table.concat({
		"--", boundary, "\r\n",
		'Content-Disposition: form-data; name="reqtype"', "\r\n\r\n",
		"fileupload", "\r\n",
		"--", boundary, "\r\n",
		'Content-Disposition: form-data; name="time"', "\r\n\r\n",
		expiry, "\r\n",
		"--", boundary, "\r\n",
		'Content-Disposition: form-data; name="fileToUpload"; filename="', dumpName(), '"', "\r\n",
		"Content-Type: application/octet-stream", "\r\n\r\n",
		data, "\r\n",
		"--", boundary, "--", "\r\n",
	})
	local ticker = task.spawn(function()
		local t = 0
		while busy do
			t = t + 0.1
			progress(math.min(0.97, 0.93 + (t / (t + 25)) * 0.06), ("uploading %s..."):format(human(#data)))
			task.wait(0.1)
		end
	end)
	local code, res = httpPost(
		"https://litterbox.catbox.moe/resources/internals/api.php",
		body,
		{ ["Content-Type"] = "multipart/form-data; boundary=" .. boundary }
	)
	pcall(task.cancel, ticker)
	if code ~= 200 or not res or not res:find("^https?://") then
		return nil, ("HTTP %s: %s"):format(tostring(code), tostring(res):sub(1, 160))
	end
	return (res:gsub("%s+$", ""))
end

--==================== ui ====================
local vp = workspace.CurrentCamera and workspace.CurrentCamera.ViewportSize or Vector2.new(900, 700)
local winW = math.clamp(vp.X * (isMobile and 0.94 or 0.62), 320, 620)
local winH = math.clamp(vp.Y * (isMobile and 0.78 or 0.72), 300, 540)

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

Window:EditOpenButton({
	Title = "Grab",
	Icon = "download",
	CornerRadius = UDim.new(0, 18),
	Color = ColorSequence.new(Color3.fromHex("6C5CE7"), Color3.fromHex("8E7CFF")),
	Draggable = true,
})

local Tab = Window:Tab({ Title = "Dump", Icon = "download" })

Tab:Paragraph({
	Title = "GameGrabber",
	Desc = "Pulls every readable instance, property and script into a single file, stamps each script with a header, then mirrors it to litterbox. Client side only: anything living purely on the server is only present if it leaked into nil or was already loaded.",
})

do
	local ok, obj = pcall(function() return Tab:ProgressBar({ Title = "Progress", Value = 0, Max = 100 }) end)
	if ok and obj then
		local statusPara = Tab:Paragraph({ Title = "Status", Desc = "idle" })
		barSet = function(f, txt)
			pcall(function() obj:Set(f * 100) end)
			pcall(function() statusPara:SetDesc(txt or "") end)
		end
	else
		local p = Tab:Paragraph({ Title = "Status", Desc = "" })
		barSet = function(f, txt)
			local n = math.floor(f * 16)
			local s = string.rep("#", n) .. string.rep("-", 16 - n) .. ("  %d%%"):format(math.floor(f * 100))
			pcall(function() p:SetDesc(s .. "\n" .. (txt or "")) end)
		end
	end
end

Tab:Section({ Title = "Header" })

Tab:Toggle({
	Title = "Stamp every script",
	Desc = "Prepends the header to each script source",
	Value = true,
	Callback = function(v) markEnabled = v end,
})

Tab:Input({
	Title = "Credit",
	Placeholder = "github.com/you/tool.lua",
	Value = markText,
	Callback = function(v)
		if v and v ~= "" then markText = v end
	end,
})

Tab:Section({ Title = "Options" })

Tab:Dropdown({
	Title = "Link lifetime",
	Desc = "how long the link stays alive",
	Values = { "1h", "12h", "24h", "72h" },
	Value = "24h",
	Callback = function(v) expiry = v end,
})

Tab:Toggle({
	Title = "Include nil instances",
	Desc = "server objects that leaked into nil, often server scripts",
	Value = true,
	Callback = function(v) wantNil = v end,
})

Tab:Toggle({
	Title = "Include loaded modules",
	Desc = "ModuleScripts currently loaded in memory",
	Value = true,
	Callback = function(v) wantModules = v end,
})

Tab:Toggle({
	Title = "Anchor all parts",
	Desc = "stops the map collapsing when you open it",
	Value = false,
	Callback = function(v) forceAnchor = v end,
})

Tab:Toggle({
	Title = "Export only",
	Desc = "skip the upload, save to the workspace folder",
	Value = false,
	Callback = function(v) exportOnly = v end,
})

Tab:Section({ Title = "Run" })

Tab:Button({
	Title = "Start",
	Desc = "dump everything and get a link",
	Icon = "upload",
	Callback = function()
		if busy then return end
		busy = true
		progress(0.02, "starting...")
		notify("Working", "dumping, this takes a while on big maps", "blue")
		task.spawn(function()
			local ok, data, method = pcall(exportGame)
			if not ok or not data or #data < 300 then
				busy = false
				progress(0, "failed")
				notify("Export failed", "could not read game data", "red")
				return
			end

			local stamped = 0
			if markEnabled and markText ~= "" then
				local okw, marked, n = pcall(injectWatermark, data)
				if okw and marked then
					data, stamped = marked, (n or 0)
				end
			end
			progress(0.94, ("stamped %d script(s)"):format(stamped))

			if exportOnly then
				local name = dumpName()
				local saved = writefile and pcall(writefile, name, data)
				busy = false
				progress(1, ("saved %s"):format(human(#data)))
				if saved then
					notify("Saved", ("%s via %s · %d stamped -> %s"):format(human(#data), method, stamped, name), "green")
				else
					notify("Save failed", "no writefile in this executor", "red")
				end
				return
			end

			local url, err = upload(data)
			busy = false
			if not url then
				progress(0, "upload failed")
				notify("Upload failed", err, "red")
				return
			end
			lastLink = url
			progress(1, "done")
			pcall(function() linkBox:SetValue(url) end)
			local copied = copy(url)
			notify("Done", (copied and "link copied · " or "link ready · ") .. stamped .. " stamped · " .. url, "green")
		end)
	end,
})

Tab:Section({ Title = "Result" })

linkBox = Tab:Input({
	Title = "Download link",
	Placeholder = "appears here",
	Value = "",
})

Tab:Button({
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

Tab:Paragraph({
	Title = "Notes",
	Desc = "server scripts only appear if the executor can decompile them or they leaked into nil. terrain geometry, ServerStorage contents and CSG data are usually unrecoverable. 400 MB cap.",
})

Window:SelectTab(1)
notify("Ready", "options set, hit Start", "green")
