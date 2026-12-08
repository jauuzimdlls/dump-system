--[[
	GameDumper — dump completo do jogo para disco (Real executor)
	=============================================================
	Saída organizada dentro de "<Jogo> Dump/":

	  00_RESUMO.txt     relatório humano (conteúdo + arquivos + como usar)
	  manifest.json     estatísticas completas em JSON
	  FULL_GAME.rbxl    o DataModel inteiro (opcional via CONFIG)
	  01_Modelos/       <Root>.rbxm por serviço (Workspace, Lighting, UI, anim...)
	  02_Arvores/       <Root>.json por serviço — a entrada do GameRestorer
	  03_Scripts/       código .luau limpo, espelhando a hierarquia do jogo
	  03_Scripts/_SemFonte/   scripts opacos: .strings.txt (bytecode) ou .info.txt
	  90_Restored/      RESTORED.rbxm (escrito depois pelo GameRestorer)

	Ajuste fino no CONFIG abaixo. Roda uma vez; reporta progresso se vier de um job.
]]

-- `job` só existe quando rodado via start-job/await-job; fora dele é nil.
local job = job

local CONFIG = {
	OUT_NAME           = nil,   -- nil = nome do lugar + " Dump"; ou ex.: "MeuJogo Dump"
	INCLUDE_ENGINE     = false, -- incluir CorePackages/CoreGui (gordo, mas é "tudo")
	INCLUDE_PLAYERS    = false, -- incluir Players (+ personagens) no dump
	SAVE_BINARY_MODELS = true,  -- .rbxm por raiz
	SAVE_FULL_MODEL    = true,  -- FULL_GAME.rbxm com o DataModel inteiro
	EXPORT_SCRIPTS     = true,  -- Scripts/*.luau em texto
	WRITE_TREE_JSON    = true,  -- árvore JSON para o Restorer reconstruir dentro do Roblox
	BYPASS_ANTI_DUMP   = true,  -- scripts sem fonte: exporta strings do bytecode; captura nil instances
	NIL_CAP            = 0,     -- 0 = TUDO (sem limite); ou número exato de nil instances
	SKIP_NAME_PREFIXES = { "GAME_" }, -- pastas do Workspace que são de dumps anteriores (não re-dumpar)
	PRUNE_ENGINE_JUNK  = true,  -- poda props de engine (DataCost, HistoryId...) do JSON
	CLEAN_SOURCE       = true,  -- limpa o código .luau exportado (leitura humana/AI)
}

-- ---------------------------------------------------------------- utils ---

local tinsert, tconcat = table.insert, table.concat
local gsub = string.gsub
local now = os.time

local function sanitize(name)
	name = gsub(tostring(name), "[^%w%_%-]", "_")
	name = gsub(name, "__+", "_") -- colapsa sequências de underline
	name = gsub(name, "^_+", ""):gsub("_+$", "")
	if #name == 0 then name = "sem_nome" end
	return name
end

local function safeCall(f, ...)
	local ok, a, b = pcall(f, ...)
	if ok then return a, b end
	return nil, b
end

-- Teto de profundidade da árvore JSON: conteúdo de engine (CorePackages/CoreGui)
-- pode ser fundo demais e estourar a pilha (era isso que fechava o jogo no meio
-- do dump quando a engine entrava).
local MAX_DEPTH = 96

-- Batimento: cede o thread de tempos em tempos pra engine respirar durante
-- laços longos (dump grande congelava o jogo até terminar — ou crashesse).
local lastBeat = os.clock()
local function heartbeat(force)
	local nowC = os.clock()
	if force or nowC - lastBeat > 0.2 then
		lastBeat = nowC
		if task and task.wait then pcall(task.wait) end
	end
end

-- Props de engine que aparecem em todo lugar e só sujam o dump/JSON
local ENGINE_JUNK = {
	DataCost = true,
	HistoryId = true,
	UniqueId = true,
	Capabilities = true,
	CreationID = true,
	NetworkOwnershipRule = true,
	AttributesReplicate = true,
	ExplorerIconContent = true,
	VoxelGridAssetContentMap = true,
}

-- Limpeza de código: remove ruído sem tocar na lógica
local function cleanSource(s)
	if not s then return s end
	s = gsub(s, "[ \t]+\n", "\n")     -- espaços à direita
	s = gsub(s, "\r\n", "\n")         -- normaliza quebras
	s = gsub(s, "\n{3,}", "\n\n")     -- no máx. 1 linha em branco seguida
	s = gsub(s, "^%s+", "")           -- começa sem espaço sobrando
	s = gsub(s, "%s+$", "")
	if #s > 0 and s:sub(-1) ~= "\n" then s = s .. "\n" end
	return s
end

local HttpService = safeCall(function() return game:GetService("HttpService") end)
local JSON = nil
if HttpService then
	JSON = function(v)
		local ok, s = pcall(function() return HttpService:JSONEncode(v) end)
		if ok then return s end
		return nil, tostring(s)
	end
elseif type(json) == "table" and type(json.encode) == "function" then
	JSON = function(v)
		local ok, s = pcall(json.encode, v)
		if ok then return s end
		return nil, tostring(s)
	end
end

-- --------------------------------------------- encoder de valores p/ JSON ---

local function encVal(v, depth)
	depth = depth or 0
	if depth > 6 then return { __ts = tostring(v) } end
	local ty = typeof(v)
	if ty == "Instance" then
		return { __ref = v:GetFullName() }
	elseif ty == "Vector3" then
		return { __v3 = { v.X, v.Y, v.Z } }
	elseif ty == "Vector2" then
		return { __v2 = { v.X, v.Y } }
	elseif ty == "CFrame" then
		local okCF, parts = pcall(function() return { v:components() } end)
		if okCF and type(parts) == "table" and #parts == 12 then
			return { __cf = parts }
		end
		-- fallback: parseia o tostring ("x, y, z, r00..r22" = 12 números)
		local nums = {}
		for x in string.gmatch(tostring(v), "%-?%d+%.?%d*") do
			tinsert(nums, tonumber(x))
		end
		if #nums == 12 then return { __cf = nums } end
		return { __ts = tostring(v) }
	elseif ty == "Color3" then
		return { __col = { v.R, v.G, v.B } }
	elseif ty == "UDim" then
		return { __udim = { v.Scale, v.Offset } }
	elseif ty == "UDim2" then
		return { __udim2 = { v.X.Scale, v.X.Offset, v.Y.Scale, v.Y.Offset } }
	elseif ty == "Rect" then
		return { __rect = { v.Min.X, v.Min.Y, v.Max.X, v.Max.Y } }
	elseif ty == "NumberRange" then
		return { __nr = { v.Min, v.Max } }
	elseif ty == "NumberSequence" then
		local pts = {}
		for _, p in ipairs(v.KeyPoints) do
			tinsert(pts, { p.Time, p.Value, p.Envelope })
		end
		return { __ns = pts }
	elseif ty == "ColorSequence" then
		local pts = {}
		for _, p in ipairs(v.KeyPoints) do
			tinsert(pts, { p.Time, encVal(p.Value, depth + 1) }) -- Value é Color3
		end
		return { __cs = pts }
	elseif ty == "BrickColor" then
		return { __bc = v.Name }
	elseif ty == "CollisionGroup" then
		local ps = safeCall(function() return game:GetService("PhysicsService") end)
		local nm = ps and safeCall(function() return ps:GetCollisionGroupName(v) end)
		return { __cg = nm or tostring(v) }
	elseif ty == "Font" then
		local okF, parts = pcall(function()
			return { fam = tostring(v.Family), w = tostring(v.Weight), s = tostring(v.Style) }
		end)
		if okF and parts then return { __font = parts } end
		return { __ts = tostring(v) }
	elseif ty == "Vector3int16" then
		return { __v3i = { v.X, v.Y, v.Z } }
	elseif ty == "Vector2int16" then
		return { __v2i = { v.X, v.Y } }
	elseif ty == "PhysicalProperties" then
		return {
			__pp = { v.Density, v.Friction, v.Elasticity, v.FrictionWeight, v.ElasticityWeight },
		}
	elseif ty == "EnumItem" then
		return { __enum = tostring(v):gsub("^Enum%.", "") }
	elseif ty == "Ray" then
		return {
			__ray = {
				v.Origin.X, v.Origin.Y, v.Origin.Z,
				v.Direction.X, v.Direction.Y, v.Direction.Z,
			},
		}
	elseif ty == "CoordinateFrame" then
		local okC, parts = pcall(function()
			return {
				encVal(v.Position, depth + 1), encVal(v.XAxis, depth + 1),
				encVal(v.YAxis, depth + 1), encVal(v.ZAxis, depth + 1),
			}
		end)
		if okC and parts then return { __coord = parts } end
		return { __ts = tostring(v) }
	elseif ty == "Region3int16" then
		return {
			__r3i = { v.Min.X, v.Min.Y, v.Min.Z, v.Max.X, v.Max.Y, v.Max.Z },
		}
	elseif ty == "string" then
		-- string com bytes de controle/UTF-8 inválido quebra o JSONEncode: vai em base64
		local okS = JSON and (JSON(v) ~= nil)
		if okS then return v end
		local b64 = type(base64_encode) == "function" and safeCall(base64_encode, v)
		if b64 then return { __b64 = b64 } end
		return { __ts = gsub(v, "[^%w%._%-%s]", "?") }
	elseif ty == "number" or ty == "boolean" then
		return v
	elseif ty == "table" then
		-- tabela crua (ex.: mapas de conteúdo do Terrain): recursivo
		local out = {}
		for k2, v2 in pairs(v) do
			out[tostring(k2)] = encVal(v2, depth + 1)
		end
		return out
	end
	-- qualquer userdata desconhecido vira string legível
	local okS, s = pcall(tostring, v)
	if okS then return { __ts = s } end
	return nil
end

-- --------------------------------------------------- coleta da árvore -----

local protoCache = {}
local protoInstances = {} -- quais instâncias nil são só meus protótipos (não entulho do jogo)
local function getProto(class)
	if protoCache[class] == nil then
		local p = safeCall(Instance.new, class)
		protoCache[class] = p or false
		if p then protoInstances[p] = true end
	end
	local p = protoCache[class]
	return if p == false then nil else p
end

-- Dicionário de props do protótipo, em cache por classe: chamar
-- getproperties(proto) a cada instância era metade do travamento do dump.
local protoDictCache = {}
local function getProtoDict(class)
	if protoDictCache[class] == nil then
		local p = getProto(class)
		protoDictCache[class] = if p then (safeCall(getproperties, p) or false) else false
	end
	local d = protoDictCache[class]
	return if d == false then nil else d
end

local stats = { total = 0, scripts = 0, props = 0, noSource = 0, pruned = 0, nils = 0, exported = 0 }
local inv = { remotes = {}, anims = {}, sounds = {}, screens = {}, classes = {} }

-- Pastas de saída (preenchidas no main; encodeNode lê daqui)
local DIR = {
	MODELS = "01_Modelos",
	JSON = "02_Arvores",
	SCRIPTS = "03_Scripts",
	SEMFONTE = "03_Scripts/_SemFonte",
	RESTORED = "90_Restored",
}

local function ensureFolder(path)
	local parts = {}
	for seg in string.gmatch(path, "[^/]+") do tinsert(parts, seg) end
	local acc = ""
	for i, seg in ipairs(parts) do
		acc = acc .. (i > 1 and "/" or "") .. seg
		safeCall(makefolder, acc)
	end
	return acc
end

local function encodeAttrs(inst)
	local attrs = safeCall(inst.GetAttributes, inst)
	if not attrs or next(attrs) == nil then return nil end
	local out = {}
	for k, val in pairs(attrs) do out[k] = encVal(val, 1) end
	return out
end

local function encodeNode(inst, relPath, depth)
	depth = depth or 0
	if depth > MAX_DEPTH then return nil end -- árvore profunda demais (engine): corta em vez de estourar a pilha
	heartbeat()
	stats.total += 1
	inv.classes[inst.ClassName] = (inv.classes[inst.ClassName] or 0) + 1

	local node = { c = inst.ClassName, n = inst.Name }

	-- scripts: exportar fonte em texto
	if inst:IsA("BaseScript") or inst:IsA("ModuleScript") then
		stats.scripts += 1
		local src = safeCall(function() return inst.Source end)
		if not src or src == "" then src = safeCall(decompile, inst) end
		node.hasSource = (src ~= nil and src ~= "") or nil
		if CONFIG.EXPORT_SCRIPTS and src and src ~= "" then
			if CONFIG.CLEAN_SOURCE then src = cleanSource(src) end
			local base = relPath == "" and DIR.SCRIPTS or ensureFolder(DIR.SCRIPTS .. "/" .. relPath)
			local suffix = if inst:IsA("ModuleScript") then ".module.luau" else ".script.luau"
			local file = base .. "/" .. sanitize(inst.Name) .. suffix
			safeCall(writefile, file, src)
			node.srcFile = file
			stats.exported += 1
		elseif CONFIG.BYPASS_ANTI_DUMP then
			-- ANTI-DUMP: nem Source nem decompile funcionaram — vaza as strings do bytecode
			stats.noSource += 1
			local bc = safeCall(getscriptbytecode, inst)
			if type(bc) == "string" and #bc > 0 then
				local seenStr, parts = {}, {}
				for chunk in (bc .. "\0"):gmatch("([^%c]+)") do
					if #chunk >= 4 and not seenStr[chunk] and #parts < 400 then
						seenStr[chunk] = true
						parts[#parts + 1] = chunk
					end
				end
				if #parts > 0 then
					local base = relPath == "" and DIR.SEMFONTE or ensureFolder(DIR.SEMFONTE .. "/" .. relPath)
					local file = base .. "/" .. sanitize(inst.Name) .. ".strings.txt"
					safeCall(writefile, file, table.concat(parts, "\n"))
					node.stringsFile = file
				end
			end
			-- se ainda assim é opaco (script só-de-servidor), registra o que se sabe
			if not node.stringsFile then
				local base = relPath == "" and DIR.SEMFONTE or ensureFolder(DIR.SEMFONTE .. "/" .. relPath)
				local file = base .. "/" .. sanitize(inst.Name) .. ".info.txt"
				safeCall(writefile, file, ("Script sem fonte nem bytecode visíveis pelo client.\nClasse: %s\nRunContext: %s\nDisabled: %s\n"):format(
					inst.ClassName,
					tostring(safeCall(function() return inst.RunContext end)),
					tostring(safeCall(function() return inst.Disabled end))
				))
				node.infoFile = file
			end
		end
	end

	-- inventários
	local cn = inst.ClassName
	if cn == "RemoteEvent" or cn == "RemoteFunction" or cn:find("Unreliable") then
		tinsert(inv.remotes, { n = inst.Name, c = cn, p = relPath })
	elseif cn == "Animation" then
		tinsert(inv.anims, { n = inst.Name, id = tostring(safeCall(function() return inst.AnimationId end)) })
	elseif cn == "Sound" or cn:find("SoundEffect") then
		tinsert(inv.sounds, { n = inst.Name, id = tostring(safeCall(function() return inst.SoundId end)) })
	elseif cn:find("Gui") and cn:find("Screen") or cn == "PlayerGui" or cn == "SurfaceGui" or cn == "BillboardGui" then
		tinsert(inv.screens, { n = inst.Name, c = cn, p = relPath })
	end

	-- propriedades: só as que diferem do default da classe
	local protoDict = getProtoDict(inst.ClassName)
	local propList = safeCall(getproperties, inst)
	if type(propList) ~= "table" then
		propList = safeCall(function() return (inst :: any).GetProperties and inst:GetProperties() end)
	end
	local encProps = {}
	if type(propList) == "table" then
		for name, val in pairs(propList) do
			if name ~= "Name" and name ~= "ClassName" and name ~= "Parent" and name ~= "Archivable" then
				if CONFIG.PRUNE_ENGINE_JUNK and ENGINE_JUNK[name] then
					stats.pruned += 1
				else
					local same = false
					if protoDict then
						local pv = protoDict[name]
						if pv ~= nil then
							same = safeCall(function()
								return pv == val or tostring(pv) == tostring(val)
							end) == true
						end
					end
					if not same then
						local okE, enc = pcall(encVal, val, 1)
						if okE and enc ~= nil then
							encProps[name] = enc
							stats.props += 1
						end
					end
				end
			end
		end
	end
	if next(encProps) ~= nil then node.p = encProps end

	local a = encodeAttrs(inst)
	if a then node.a = a end

	local tags = safeCall(inst.GetTags, inst)
	if type(tags) == "table" and #tags > 0 then node.t = tags end

	-- filhos
	local kids = nil
	for _, ch in ipairs(inst:GetChildren()) do
		local cname = sanitize(ch.Name)
		local skip = false
		for _, pfx in ipairs(CONFIG.SKIP_NAME_PREFIXES or {}) do
			if cname:sub(1, #pfx) == pfx then
				skip = true
				break
			end
		end
		if not skip then
			kids = kids or {}
			local childRel = relPath == "" and cname or (relPath .. "/" .. cname)
			local okK, kid = pcall(encodeNode, ch, childRel, depth + 1)
			if okK and kid then
				tinsert(kids, kid)
			end
		end
	end
	if kids then node.ch = kids end

	return node
end

-- --------------------------------------------------------------- roots ----

local function collectRoots()
	local roots = {}
	local function add(name, inst)
		if inst then tinsert(roots, { name = name, inst = inst }) end
	end
	add("Workspace", workspace)
	add("Lighting", safeCall(function() return game:GetService("Lighting") end))
	add("SoundService", safeCall(function() return game:GetService("SoundService") end))
	add("ReplicatedFirst", safeCall(function() return game:GetService("ReplicatedFirst") end))
	add("ReplicatedStorage", safeCall(function() return game:GetService("ReplicatedStorage") end))
	add("StarterGui", safeCall(function() return game:GetService("StarterGui") end))
	add("StarterPack", safeCall(function() return game:GetService("StarterPack") end))
	add("StarterPlayer", safeCall(function() return game:GetService("StarterPlayer") end))
	add("Chat", safeCall(function() return game:GetService("Chat") end))
	add("TextChatService", safeCall(function() return game:GetService("TextChatService") end))
	add("AnimationClipProvider", safeCall(function() return game:GetService("AnimationClipProvider") end))
	add("KeyframeSequenceProvider", safeCall(function() return game:GetService("KeyframeSequenceProvider") end))
	add("ScriptContext", safeCall(function() return game:GetService("ScriptContext") end))
	add("Players", safeCall(function() return game:GetService("Players") end))
	local hidden = safeCall(gethui)
	if hidden then add("HiddenUI", hidden) end
	if CONFIG.INCLUDE_ENGINE then
		add("CorePackages", safeCall(function() return game:GetService("CorePackages") end))
		add("CoreGui", safeCall(function() return game:GetService("CoreGui") end))
	end

	-- ANTI-DUMP: conteúdo escondido em nil instances (jogos guardam coisas "soltas")
	local nilHolder = nil
	if CONFIG.BYPASS_ANTI_DUMP and type(getnilinstances) == "function" then
		local nils = safeCall(getnilinstances)
		if type(nils) == "table" then
			local holder = Instance.new("Folder")
			holder.Name = "NilInstances"
			local n, skipped = 0, 0
			for _, ni in ipairs(nils) do
				if protoInstances[ni] then
					-- protótipo meu, não é do jogo
				elseif CONFIG.NIL_CAP == 0 or n < CONFIG.NIL_CAP then
					local okP = pcall(function() ni.Parent = holder end)
					if okP then
						n += 1
						if n % 250 == 0 then heartbeat(true) end
					else
						skipped += 1
					end
				else
					skipped += 1
				end
			end
			stats.nilSkipped = skipped
			stats.nils = n
			if n > 0 then
				add("NilInstances", holder)
				nilHolder = holder
			end
		end
	end

	return roots, nilHolder
end

-- ----------------------------------------------------------------- main ---

local placeName = game.Name
do
	local ms = safeCall(function() return game:GetService("MarketplaceService") end)
	if ms then
		local info = safeCall(function() return ms:GetProductInfo(game.PlaceId) end)
		if info and info.Name and info.Name ~= "" then placeName = info.Name end
	end
end

local outDir = CONFIG.OUT_NAME or (sanitize(placeName) .. " Dump")
if not isfolder(outDir) then makefolder(outDir) end

-- Pastas de saída (numeradas, sem mistura). Preenchidas aqui; encodeNode lê de DIR.
--   01_Modelos/  .rbxm por serviço     02_Arvores/ .json por serviço
--   03_Scripts/  código espelhando a hierarquia (+ _SemFonte/)
--   90_Restored/ RESTORED.rbxm (escrito pelo GameRestorer)
DIR.MODELS = outDir .. "/01_Modelos"
DIR.JSON = outDir .. "/02_Arvores"
DIR.SCRIPTS = outDir .. "/03_Scripts"
DIR.SEMFONTE = DIR.SCRIPTS .. "/_SemFonte"
DIR.RESTORED = outDir .. "/90_Restored"
for _, d in ipairs({ DIR.MODELS, DIR.JSON, DIR.SCRIPTS }) do
	ensureFolder(d)
end

local roots, nilHolder = collectRoots()
if job then job.log(("DUMP: %d raízes -> %s"):format(#roots, outDir)) end

local manifest = {
	game = placeName,
	placeId = game.PlaceId,
	dumpedAt = now(),
	serverSideVisible = game:FindFirstChild("ServerScriptService") ~= nil,
	roots = {},
	inventory = inv,
	files = { models = {}, scripts = 0 },
}

for i, r in ipairs(roots) do
	if r.name == "Players" and not CONFIG.INCLUDE_PLAYERS then
		local n = 0
		for _, _x in ipairs(r.inst:GetDescendants()) do n += 1 end
		manifest.roots[r.name] = { instances = n, dumped = false }
	else
		heartbeat(true) -- respira entre raízes: é aqui que a engine pesada travava o jogo
		if job then job.progress(math.floor((i - 1) / #roots * 75)) end

		local entry = { instances = 0, dumped = false }
		local before = stats.total
		local okRoot, errR = pcall(function()
			if CONFIG.SAVE_BINARY_MODELS then
				local path = safeCall(saveinstance, r.inst, {
					FilePath = DIR.MODELS .. "/" .. sanitize(r.name),
					IsModel = true,
					Decompile = true,
					EmbedBytecode = true,
				})
				if path then tinsert(manifest.files.models, path) end
			end

			if CONFIG.WRITE_TREE_JSON then
				local node = encodeNode(r.inst, "")
				entry.file = DIR.JSON .. "/" .. sanitize(r.name) .. ".json"
				if JSON then
					local jsonStr, errJ = JSON(node)
					if jsonStr then
						safeCall(writefile, entry.file, jsonStr)
					else
						entry.jsonError = tostring(errJ):sub(1, 200)
						if job then job.log("JSONErro em " .. r.name .. ": " .. entry.jsonError) end
					end
				end
			end
		end)
		entry.instances = stats.total - before
		entry.dumped = entry.file ~= nil and isfile(entry.file)
		if not okRoot then
			entry.error = tostring(errR):sub(1, 200)
			if job then job.log("ERRO em " .. r.name .. ": " .. entry.error) end
		end
		manifest.roots[r.name] = entry
	end
end

-- devolve as nil instances ao "nada" antes do FULL (senão entrariam duplicadas)
if nilHolder then
	safeCall(function() nilHolder:Destroy() end)
end

if CONFIG.SAVE_FULL_MODEL then
	if job then job.log("FULL_GAME salvando (pode demorar)...") end
	heartbeat(true)
	local path = safeCall(saveinstance, game, {
		FilePath = outDir .. "/FULL_GAME",
		Decompile = true,
		EmbedBytecode = true,
	})
	if path then tinsert(manifest.files.models, path) end
end

manifest.files.scripts = stats.exported
manifest.bypass = {
	scriptsSemFonte = stats.noSource,
	junkPodado = stats.pruned,
	nilInstances = stats.nilSkipped and (("+" .. stats.nilSkipped .. " fora do limite")) or "0",
}

-- contagem de modelos/árvores por pasta (pra lista de arquivos ficar correta)
local nModels = 0
for _, f in ipairs(manifest.files.models) do
	if tostring(f):find("01_Modelos", 1, true) then nModels += 1 end
end
local nTrees = 0
for _, r in pairs(manifest.roots) do if r.dumped then nTrees += 1 end end

-- ------------------------------------------------------- relatório final --
local dateStr = "?"
do
	local okD, ds = pcall(os.date, "%Y-%m-%d %H:%M")
	if okD and ds then dateStr = ds end
end

local sep = ("="):rep(58)
local lines = {}
tinsert(lines, sep)
tinsert(lines, (" DUMP — %s"):format(placeName))
tinsert(lines, (" %s · placeId %d · servidor visível: %s"):format(dateStr, game.PlaceId, tostring(manifest.serverSideVisible)))
tinsert(lines, sep)
tinsert(lines, "")
tinsert(lines, " CONTEÚDO")
tinsert(lines, ("   Instâncias varridas      %d"):format(stats.total))
tinsert(lines, ("   Propriedades salvas      %d   (junk de engine podado: %d)"):format(stats.props, stats.pruned))
tinsert(lines, ("   Scripts achados          %d   (com código: %d · sem fonte: %d)"):format(stats.scripts, stats.exported, stats.noSource))
tinsert(lines, ("   Remotes %d · Animações %d · Sons %d · Telas GUI %d"):format(#inv.remotes, #inv.anims, #inv.sounds, #inv.screens))
if (stats.nils or 0) > 0 or (stats.nilSkipped or 0) > 0 then
	tinsert(lines, ("   Nil instances (anti-dump): %d capturadas%s"):format(
		stats.nils or 0,
		(stats.nilSkipped or 0) > 0 and ((" + %d além do limite NIL_CAP=%d"):format(stats.nilSkipped, CONFIG.NIL_CAP)) or " (sem limite)"))
end
tinsert(lines, "")
tinsert(lines, (" ARQUIVOS  (pasta: %s)"):format(outDir))
tinsert(lines, ("   01_Modelos/    %d modelo(s) .rbxm por serviço"):format(nModels))
tinsert(lines, ("   02_Arvores/    %d árvore(s) .json — entrada do GameRestorer"):format(nTrees))
tinsert(lines, ("   03_Scripts/    %d código(s) .luau limpo + _SemFonte/ (%d info)"):format(stats.exported, stats.noSource))
tinsert(lines, "   FULL_GAME.rbxl   o DataModel inteiro (abra no Studio)")
tinsert(lines, "   manifest.json    estatísticas completas em JSON")
tinsert(lines, "")
tinsert(lines, " COMO USAR")
tinsert(lines, "   Reconstruir dentro do Roblox:")
tinsert(lines, "   rode Scripts/dump-tools/GameRestorer.luau (job game-restorer)")
tinsert(lines, sep)

if JSON then
	local manifestJson = JSON(manifest)
	if manifestJson then safeCall(writefile, outDir .. "/manifest.json", manifestJson) end
end
safeCall(writefile, outDir .. "/00_RESUMO.txt", tconcat(lines, "\n"))

print(tconcat(lines, "\n"))
if job then
	job.progress(92)
	job.log("DUMP concluído → " .. outDir)
	job.progress(100)
end

return {
	game = placeName,
	date = dateStr,
	outDir = outDir,
	instances = stats.total,
	scripts = stats.scripts,
	scriptsExported = stats.exported,
	noSourceScripts = stats.noSource,
	prunedJunk = stats.pruned,
	remotes = #inv.remotes,
	anims = #inv.anims,
	sounds = #inv.sounds,
	models = nModels,
	trees = nTrees,
}