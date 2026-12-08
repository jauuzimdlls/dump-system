--[[
	GameRestorer — reconstrói o jogo dentro do Roblox a partir da pasta de dump
	================================================================================
	Lê 02_Arvores/<Root>.json gerados pelo GameDumper (layout antigo ainda
	funciona) e recria cada serviço/árvore como Folder dentro de
	TARGET_PARENT (padrão: um Folder "GAME_<jogo>" no Workspace),
	com propriedades fora-do-default, atributos, tags, refs entre instâncias e
	Source dos scripts (lidos dos arquivos .luau exportados).

	AJUSTE AQUI:
]]

-- `job` só existe quando rodado via start-job/await-job; fora dele é nil.
local job = job

local CONFIG = {
	DUMP_DIR        = nil, -- nil = tenta achar automaticamente uma pasta "... Dump"
	TARGET_PARENT   = nil, -- nil = cria Folder "GAME_<jogo>" dentro do Workspace
	REDUMP          = true, -- salva o resultado reconstruído como RESTORED.rbxm
	PRUNE_ENGINE_JUNK = true, -- ignora props de engine velhas no JSON (DataCost etc.)
	CLEAN_NAMES       = true, -- nomes sem ruído (apara espaços/quebras) — cara de script legítimo
}

-- ---------------------------------------------------------------- utils ---

local tinsert, tconcat = table.insert, table.concat

local function safeCall(f, ...)
	local ok, a, b = pcall(f, ...)
	if ok then return a, b end
	return nil, b
end

-- Props de engine que só sujam (caso o dump tenha sido feito com filtro desligado)
local ENGINE_JUNK = {
	DataCost = true, HistoryId = true, UniqueId = true, Capabilities = true,
	CreationID = true, NetworkOwnershipRule = true, AttributesReplicate = true,
	ExplorerIconContent = true, VoxelGridAssetContentMap = true,
}

-- Nome limpo: sem espaços nas pontas, sem quebras, sem espaços duplos
local function cleanName(s)
	s = tostring(s)
	s = s:gsub("^%s+", ""):gsub("%s+$", "")
	s = s:gsub("%s+", " ")
	return #s > 0 and s or "Instance"
end

-- Nome de pasta tidy: só letras/números/underscore, sem sequências duplas
local function tidyName(s)
	s = tostring(s):gsub("[^%w]", "_")
	s = s:gsub("_+", "_"):gsub("^_", ""):gsub("_$", "")
	return #s > 0 and s or "Jogo"
end

local HttpService = safeCall(function() return game:GetService("HttpService") end)
local JSONDecode = nil
if HttpService then
	JSONDecode = function(s) return safeCall(function() return HttpService:JSONDecode(s) end) end
elseif type(json) == "table" and type(json.decode) == "function" then
	JSONDecode = function(s) return safeCall(json.decode, s) end
end

-- --------------------------------------------------- decoder de valores ----

local function decVal(w)
	if type(w) ~= "table" then return w end
	local r
	if w.__v3 then r = Vector3.new(w.__v3[1], w.__v3[2], w.__v3[3])
	elseif w.__v2 then r = Vector2.new(w.__v2[1], w.__v2[2])
	elseif w.__cf then
		r = safeCall(CFrame.new, table.unpack(w.__cf)) or CFrame.identity
	elseif w.__col then r = Color3.new(w.__col[1], w.__col[2], w.__col[3])
	elseif w.__udim then r = UDim.new(w.__udim[1], w.__udim[2])
	elseif w.__udim2 then
		r = UDim2.new(w.__udim2[1], w.__udim2[2], w.__udim2[3], w.__udim2[4])
	elseif w.__rect then
		r = Rect.new(w.__rect[1], w.__rect[2], w.__rect[3], w.__rect[4])
	elseif w.__nr then r = NumberRange.new(w.__nr[1], w.__nr[2])
	elseif w.__ns then
		local pts = {}
		for _, p in ipairs(w.__ns) do
			tinsert(pts, NumberSequenceKeypoint.new(p[1], p[2], p[3]))
		end
		r = NumberSequence.new(pts)
	elseif w.__cs then
		local pts = {}
		for _, p in ipairs(w.__cs) do
			tinsert(pts, ColorSequenceKeypoint.new(p[1], p[2]))
		end
		r = ColorSequence.new(pts)
	elseif w.__bc then r = BrickColor.new(w.__bc)
	elseif w.__cg then
		local ps = safeCall(function() return game:GetService("PhysicsService") end)
		r = ps and safeCall(function() return ps:GetCollisionGroupByName(w.__cg) end) or nil
	elseif w.__font then
		if type(w.__font) == "table" then
			local wn = tostring(w.__font.w):gsub("^Enum%.FontWeight%.", "")
			local sn = tostring(w.__font.s):gsub("^Enum%.FontStyle%.", "")
			r = safeCall(Font.new, w.__font.fam, Enum.FontWeight[wn], Enum.FontStyle[sn])
				or safeCall(Font.new, w.__font.fam, Enum.FontWeight.Medium, Enum.FontStyle.Normal)
		else
			r = Enum.Font[tostring(w.__font)]
		end
	elseif w.__v3i then r = Vector3int16.new(w.__v3i[1], w.__v3i[2], w.__v3i[3])
	elseif w.__v2i then r = Vector2int16.new(w.__v2i[1], w.__v2i[2])
	elseif w.__pp then
		r = safeCall(PhysicalProperties.new,
			w.__pp[1], w.__pp[2], w.__pp[3], w.__pp[4], w.__pp[5])
	elseif w.__enum then
		-- "Material.Plastic" -> Enum.Material.Plastic
		local parts = {}
		for seg in string.gmatch(tostring(w.__enum), "[^%.]+") do tinsert(parts, seg) end
		r = Enum
		for _, seg in ipairs(parts) do
			r = type(r) == "table" and r[seg] or nil
			if r == nil then break end
		end
	elseif w.__ray then
		r = Ray.new(
			Vector3.new(w.__ray[1], w.__ray[2], w.__ray[3]),
			Vector3.new(w.__ray[4], w.__ray[5], w.__ray[6])
		)
	elseif w.__coord then
		local CF = (_G :: any).CoordinateFrame
		r = CF and safeCall(CF.new, table.unpack(w.__coord)) or nil
	elseif w.__r3i then
		r = safeCall(Region3int16.new,
			Vector3int16.new(w.__r3i[1], w.__r3i[2], w.__r3i[3]),
			Vector3int16.new(w.__r3i[4], w.__r3i[5], w.__r3i[6])
		)
	elseif w.__b64 then
		r = (type(base64_decode) == "function" and safeCall(base64_decode, w.__b64)) or w.__b64
	elseif w.__ref then
		r = { __REF = w.__ref } -- resolvido na segunda passada
	elseif w.__ts then
		local s = tostring(w.__ts)
		-- "x, y, z, r00..r22" (12 números) = CFrame; "a, b, c" (3) = Vector3
		local nums = {}
		local pureNums = true
		for part in string.gmatch(s, "[^,]+") do
			part = (part:gsub("^%s+", "")):gsub("%s+$", "")
			local num = tonumber(part)
			if not num then
				pureNums = false
				break
			end
			tinsert(nums, num)
		end
		if pureNums and #nums == 12 then
			r = safeCall(CFrame.new, table.unpack(nums)) or s
		elseif pureNums and #nums == 3 then
			r = Vector3.new(nums[1], nums[2], nums[3])
		else
			r = safeCall(function() return assert(loadstring("return " .. s))() end) or s
		end
	else
		r = w
	end
	return r
end

-- ------------------------------------------------------------ construção ---

local stats = { created = 0, propsSet = 0, refsResolved = 0, scripts = 0, errors = 0 }
local refIndex = {}   -- originalFullName -> instância restaurada
local pendingRefs = {} -- { inst, key, refPath }

local function applyProps(inst, props)
	for key, raw in pairs(props or {}) do
		if not (CONFIG.PRUNE_ENGINE_JUNK and ENGINE_JUNK[key]) then
			local val = decVal(raw)
			if type(val) == "table" and val.__REF then
				tinsert(pendingRefs, { inst = inst, key = key, path = val.__REF })
			else
				local ok = pcall(function()
					setreadonly(inst, false)
					inst[key] = val
				end)
				if not ok then
					ok = pcall(sethiddenproperty, inst, key, val)
				end
				if ok then stats.propsSet += 1 else stats.errors += 1 end
			end
		end
	end
end

local function build(node, parent, myPath)
	local inst = safeCall(Instance.new, node.c)
	if not inst then
		-- serviço/classe não criável (Lighting, SoundService...): vira Folder
		inst = safeCall(Instance.new, "Folder")
		if not inst then
			stats.errors += 1
			return nil
		end
	end
	local nm = node.n or inst.Name
	if CONFIG.CLEAN_NAMES then nm = cleanName(nm) end
	inst.Name = nm
	inst.Parent = parent
	stats.created += 1

	refIndex[myPath] = inst -- mesmo formato de GetFullName ("A.B.C")

	applyProps(inst, node.p)

	if node.a then
		local attrs = {}
		for k, raw in pairs(node.a) do attrs[k] = decVal(raw) end
		safeCall(function() inst:SetAttributes(attrs) end)
	end

	if node.t then safeCall(function() inst:SetTags(node.t) end) end

	-- source de script
	if inst:IsA("BaseScript") or inst:IsA("ModuleScript") then
		local src = nil
		if node.srcFile and isfile(node.srcFile) then src = readfile(node.srcFile) end
		if (not src or src == "") and node.stringsFile and isfile(node.stringsFile) then
			-- sem código: vira comentário com as strings do bytecode (melhor que nada)
			local strs = safeCall(readfile, node.stringsFile)
			if strs then
				src = "-- strings do bytecode (código original não visível pelo client):\n-- "
					.. (strs:gsub("\n", "\n-- "))
			end
		end
		if src and src ~= "" then
			local ok = pcall(function()
				setreadonly(inst, false)
				inst.Source = src
			end)
			if not ok then
				ok = pcall(sethiddenproperty, inst, "Source", src)
			end
			if ok then stats.scripts += 1 end
		end
	end

	for _, ch in ipairs(node.ch or {}) do
		build(ch, inst, myPath .. "." .. (ch.n or "?"))
	end

	return inst
end

-- ------------------------------------------------------------------ main ---

local placeName = game.Name
do
	local ms = safeCall(function() return game:GetService("MarketplaceService") end)
	if ms then
		local info = safeCall(function() return ms:GetProductInfo(game.PlaceId) end)
		if info and info.Name and info.Name ~= "" then placeName = info.Name end
	end
end

-- acha a pasta de dump
local dumpDir = CONFIG.DUMP_DIR
if not dumpDir or not isfolder(dumpDir) then
	local candidates = {}
	local listing = safeCall(listfiles, ".")
	if type(listing) == "table" then
		for _, entry in ipairs(listing) do
			local s = tostring(entry)
			s = s:gsub("[/\\]+$", "")
			-- pasta com "Dump" no nome OU qualquer pasta que tenha manifest/resumo
			if s:find("Dump") or isfile(s .. "/manifest.json") or isfile(s .. "/00_RESUMO.txt") then
				tinsert(candidates, s)
			end
		end
	end
	-- únicos, prefere os que têm resumo (novo ou layout antigo)
	local seen = {}
	for _, c in ipairs(candidates) do
		if not seen[c] then
			seen[c] = true
			if isfolder(c) and (isfile(c .. "/00_RESUMO.txt") or isfile(c .. "/RESUMO.txt") or isfile(c .. "/manifest.json")) then
				dumpDir = c
				break
			end
		end
	end
	dumpDir = dumpDir or candidates[1]
end

if not dumpDir or not isfolder(dumpDir) then
	return "ERRO: pasta de dump não encontrada. Ajuste CONFIG.DUMP_DIR."
end

local targetName = CONFIG.TARGET_PARENT or ("GAME_" .. tidyName(placeName))
local targetParent
if workspace:FindFirstChild(targetName) then
	targetParent = workspace[targetName]
	targetParent:ClearAllChildren()
else
	targetParent = Instance.new("Folder")
	targetParent.Name = targetName
	targetParent.Parent = workspace
end

-- lista as árvores JSON: 02_Arvores/ se existir (layout novo), senão a raiz (layout antigo)
local jsonSearchDir = dumpDir
if isfolder(dumpDir .. "/02_Arvores") then
	jsonSearchDir = dumpDir .. "/02_Arvores"
end
local rootFiles = {}
local listing = safeCall(listfiles, jsonSearchDir)
if type(listing) == "table" then
	for _, entry in ipairs(listing) do
		local s = tostring(entry)
		if s:lower():match("%.json$") and not s:find("manifest") then
			tinsert(rootFiles, s)
		end
	end
end
table.sort(rootFiles)

if job then job.progress(5) end

for i, file in ipairs(rootFiles) do
	local rootName = file:match("([^/\\]+)%.json$") or file
	if job then job.progress(5 + math.floor(i / #rootFiles * 75)) end
	local content = safeCall(readfile, file)
	if content and JSONDecode then
		local tree = JSONDecode(content)
		if type(tree) == "table" then
			local holder = Instance.new("Folder")
			holder.Name = rootName
			holder.Parent = targetParent
			local okB, errB = pcall(build, tree, holder, rootName)
			if not okB and job then
				job.log("BUILD erro em " .. rootName .. ": " .. tostring(errB):sub(1, 150))
			end
		else
			stats.errors += 1
			if job then
				job.log("DECODE falhou em " .. rootName .. " (len=" .. tostring(content and #content or -1) .. ")")
			end
		end
	else
		stats.errors += 1
		if job then job.log("LEITURA falhou em " .. rootName) end
	end
end

-- resolve refs cruzadas agora que o índice está completo
for _, pr in ipairs(pendingRefs) do
	local target = refIndex[pr.path]
	if target then
		safeCall(function()
			setreadonly(pr.inst, false)
			pr.inst[pr.key] = target
		end)
		stats.refsResolved += 1
	else
		stats.errors += 1
	end
end

-- redump opcional do resultado
if CONFIG.REDUMP then
	safeCall(makefolder, dumpDir .. "/90_Restored")
	local path = safeCall(saveinstance, targetParent, {
		FilePath = dumpDir .. "/90_Restored/RESTORED",
		IsModel = true,
	})
	if path and job then job.progress(90) end
end

-- relatório final
do
	local sep = ("="):rep(54)
	local rl = {}
	tinsert(rl, sep)
	tinsert(rl, (" RESTORE — %s"):format(placeName))
	tinsert(rl, (" Origem      : %s (%d árvores)"):format(dumpDir, #rootFiles))
	tinsert(rl, (" Destino     : Workspace/%s"):format(targetName))
	tinsert(rl, (" Instâncias  : %d criadas"):format(stats.created))
	tinsert(rl, (" Props       : %d aplicadas (%d falhas internas: read-only ou serviço→Folder)"):format(stats.propsSet, stats.errors))
	tinsert(rl, (" Scripts     : %d com Source vivo"):format(stats.scripts))
	tinsert(rl, (" Refs        : %d resolvidas"):format(stats.refsResolved))
	if CONFIG.REDUMP then tinsert(rl, " Redump      : 90_Restored/RESTORED.rbxm") end
	tinsert(rl, sep)
	print(tconcat(rl, "\n"))
	if job then
		job.log(tconcat(rl, "\n"))
		job.progress(100)
	end
end

return stats