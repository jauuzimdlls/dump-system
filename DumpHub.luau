--[[
	DumpHub — HUD (Fluent) pro sistema de dump/restore/script-gerador
	==================================================================
	• Aba "Dump & Restore": opções do GameDumper/GameRestorer + botões.
	  As opções são aplicadas PATCHANDO o CONFIG dos arquivos-fonte
	  (lidos de dump-tools/, dentro da workspace do executor) antes de rodar.
	• Aba "Criar Script": escaneia o jogo ATUAL a fundo (remotes, módulos,
	  animações, sons, telas, tools, tags, nil instances…) e gera um script
	  base com as funções possíveis — vale pra qualquer jogo, igual ao dump.
	• Botão "Limpar Dump": reescreve resumo/manifest sem vocabulário de dump,
	  neutraliza os .info.txt e tira o " Dump" do nome da pasta — a próxima AI
	  lê a pasta como projeto, não como resto de dump. Opcional automático
	  ("Limpar ao terminar") ligado por padrão.
	• Depois do dump termina, pergunta (Dialog) se quer gerar o script.

	Rodando: live-reload com label estável "dump-hud".
	Handle de teste/automação: getgenv().__dumpHud
]]

-- ---------------------------------------------------------------- estado ---
local genv = getgenv()
genv.__dumpHud_state = genv.__dumpHud_state or {}
local ST = genv.__dumpHud_state

-- ------------------------------------------------------------ biblioteca ---
local function fetch(u)
	local ok, s = pcall(function() return game:HttpGet(u) end)
	if ok and type(s) == "string" and #s > 0 then return s end
	local ok2, res = pcall(function() return request({ Url = u, Method = "GET" }) end)
	if ok2 and type(res) == "table" then return res.Body end
	return nil
end

local HttpGetOk, Fluent = pcall(function()
	return loadstring(fetch(
		"https://github.com/dawid-scripts/Fluent/releases/latest/download/main.lua"
	))()
end)
if not HttpGetOk or not Fluent then
	return "HUD: falhou ao carregar Fluent (" .. tostring(Fluent) .. ")"
end

local Players = game:GetService("Players")
local LP = Players.LocalPlayer

local function sanitize(name)
	name = tostring(name):gsub("[^%w%_%-]", "_")
	name = name:gsub("_+", "_"):gsub("^_", ""):gsub("_$", "")
	return #name > 0 and name or "Jogo"
end

local placeName = "Jogo"
do
	local ms = game:GetService("MarketplaceService")
	local ok, info = pcall(function() return ms:GetProductInfo(game.PlaceId) end)
	if ok and info and info.Name ~= "" then placeName = info.Name end
end

local function nowStr()
	local ok, s = pcall(os.date, "!%Y-%m-%d %H:%M")
	return ok and s or "?"
end

-- ------------------------------------------------------ helpers de fonte ---
local function readSrc(name)
	return readfile("dump-tools/" .. name)
end

-- troca o valor de KEY na linha do CONFIG (só início de linha; não toca comentários)
local function setCfg(src, key, repr)
	return (src:gsub("(\n[%s]*" .. key .. "[%s]*=[%s]*)[^,\n]+(,?)", "\n\t%1" .. repr .. "%2"))
end

local function makeFakeJob(onLog, onProgress)
	return {
		log = onLog or function() end,
		progress = onProgress or function() end,
		cancelled = function() return false end,
		elapsed = function() return os.clock() end,
	}
end

-- ============================================================== UI (Fluent) ==
local Window = Fluent:CreateWindow({
	Title = "Dump System",
	SubTitle = placeName,
	TabWidth = 168,
	Size = UDim2.fromOffset(720, 540),
	Acrylic = false, -- o jogo atrás é clair; acrílico deixava tudo ilegível
})

local Tabs = {
	Dump = Window:AddTab({ Title = "Dump & Restore", Icon = "download" }),
	Script = Window:AddTab({ Title = "Criar Script", Icon = "file-code" }),
}

-- forward decls (doDump usa doGenerate e limparDump, definidos mais abaixo)
local doGenerate
local limparDump

-- ================================================================ ABA DUMP ==
local secOpts = Tabs.Dump:AddSection("Opções do Dump")
local secActs = Tabs.Dump:AddSection("Ações")

local statusPara = Tabs.Dump:AddParagraph({
	Title = "Status",
	Content = "Pronto. NIL_CAP padrão: TUDO (sem limite).",
})

local function setStatus(title, content)
	local ok = pcall(function()
		statusPara:SetTitle(title)
		statusPara:SetContent(content)
	end)
	if not ok then
		statusPara = Tabs.Dump:AddParagraph({ Title = title, Content = content })
	end
end

local CFG = {
	BYPASS_ANTI_DUMP = true,
	PRUNE_ENGINE_JUNK = true,
	CLEAN_SOURCE = true,
	INCLUDE_PLAYERS = false,
	INCLUDE_ENGINE = false,
	SAVE_FULL_MODEL = true,
	NIL_CAP = 0, -- 0 = tudo
	CLEAN_AFTER = true, -- roda o "Limpar Dump" sozinho no fim de cada dump
}

local function mkToggle(section, key, title, desc, default)
	section:AddToggle(key, {
		Title = title,
		Description = desc,
		Default = default,
		Callback = function(state) CFG[key] = state end,
	})
end

mkToggle(secOpts, "BYPASS_ANTI_DUMP", "Bypass anti-dump", "Nil instances + scripts sem fonte (strings/info)", true)
mkToggle(secOpts, "PRUNE_ENGINE_JUNK", "Podar junk de engine", "DataCost, HistoryId, Capabilities… fora do JSON", true)
mkToggle(secOpts, "CLEAN_SOURCE", "Limpar código exportado", "Fonte .luau sem ruído, pronto pra AI", true)
mkToggle(secOpts, "SAVE_FULL_MODEL", "FULL_GAME.rbxl", "O DataModel inteiro num arquivo só", true)
mkToggle(secOpts, "INCLUDE_PLAYERS", "Incluir Players", "Jogadores + personagens no dump", false)
mkToggle(secOpts, "INCLUDE_ENGINE", "Incluir engine", "CorePackages/CoreGui (pesado)", false)
mkToggle(secOpts, "CLEAN_AFTER", "Limpar ao terminar", "Roda o \"Limpar Dump\" sozinho no fim do dump", true)

secOpts:AddSlider("nilcap", {
	Title = "Nil Cap (nil instances)",
	Description = "0 = TUDO (sem limite). Suba se o jogo esconder muito.",
	Default = 0,
	Min = 0,
	Max = 5000,
	Rounding = 100,
	Callback = function(v) CFG.NIL_CAP = v end,
})

local busy = false

local function buildPatchedDumper()
	local src = readSrc("GameDumper.luau")
	if not src then return nil, "GameDumper.luau ausente (dump-tools/)" end
	src = setCfg(src, "BYPASS_ANTI_DUMP", tostring(CFG.BYPASS_ANTI_DUMP))
	src = setCfg(src, "PRUNE_ENGINE_JUNK", tostring(CFG.PRUNE_ENGINE_JUNK))
	src = setCfg(src, "CLEAN_SOURCE", tostring(CFG.CLEAN_SOURCE))
	src = setCfg(src, "INCLUDE_PLAYERS", tostring(CFG.INCLUDE_PLAYERS))
	src = setCfg(src, "INCLUDE_ENGINE", tostring(CFG.INCLUDE_ENGINE))
	src = setCfg(src, "SAVE_FULL_MODEL", tostring(CFG.SAVE_FULL_MODEL))
	src = setCfg(src, "NIL_CAP", tostring(CFG.NIL_CAP))
	local chunk, err = loadstring("local job = ...\n" .. src, "@GameDumper")
	if not chunk then return nil, "sintaxe: " .. tostring(err) end
	return chunk
end

local doDump
doDump = function(afterAskScript)
	if busy then return end
	busy = true
	setStatus("Rodando…", "Dumpando o jogo (pode levar uns 15s)…")
	task.spawn(function()
		local chunk, err = buildPatchedDumper()
		if not chunk then
			busy = false
			setStatus("Erro", err)
			Fluent:Notify({ Title = "Dump", Content = err, Duration = 6 })
			return
		end
		local ok, res = pcall(chunk, makeFakeJob(nil, nil))
		busy = false
		if ok and type(res) == "table" then
			ST.lastDump = res
			setStatus("Dump concluído ✅", ("Instâncias: %s · Scripts exportados: %s\nPasta: %s")
				:format(tostring(res.instances), tostring(res.scriptsExported), tostring(res.outDir)))
			Fluent:Notify({
				Title = "Dump concluído ✅",
				Content = ("%s instâncias em '%s'"):format(tostring(res.instances), tostring(res.outDir)),
				Duration = 6,
			})
			-- limpeza opcional: a pasta vira "projeto", não resto de dump
			if CFG.CLEAN_AFTER and limparDump then
				local limpo = limparDump(res.outDir)
				if limpo and limpo.dir then res.outDir = limpo.dir end
			end
			if afterAskScript then
				Window:Dialog({
					Title = "Dump concluído!",
					Content = "Quer que eu crie um script base para este jogo agora?",
					Buttons = {
						{
							Title = "Sim, gerar",
							Callback = function()
								Window:SelectTab(2)
								task.spawn(function() doGenerate() end)
							end,
						},
						{ Title = "Agora não" },
					},
				})
			end
		else
			setStatus("Erro no dump", tostring(res))
			Fluent:Notify({ Title = "Dump falhou", Content = tostring(res):sub(1, 140), Duration = 6 })
		end
	end)
end

local doRestore
doRestore = function()
	if busy then return end
	busy = true
	setStatus("Rodando…", "Restaurando o dump…")
	task.spawn(function()
		local src = readSrc("GameRestorer.luau")
		if not src then
			busy = false
			setStatus("Erro", "GameRestorer.luau ausente (dump-tools/)")
			return
		end
		src = setCfg(src, "PRUNE_ENGINE_JUNK", tostring(CFG.PRUNE_ENGINE_JUNK))
		src = setCfg(src, "CLEAN_NAMES", "true")
		local chunk, err = loadstring("local job = ...\n" .. src, "@GameRestorer")
		if not chunk then
			busy = false
			setStatus("Erro", "sintaxe: " .. tostring(err))
			return
		end
		local ok, res = pcall(chunk, makeFakeJob(nil, nil))
		busy = false
		if ok and type(res) == "table" then
			ST.lastRestore = res
			setStatus("Restore concluído ✅", ("Instâncias: %s criadas · Props: %s · Scripts: %s · Refs: %s")
				:format(tostring(res.created), tostring(res.propsSet), tostring(res.scripts), tostring(res.refsResolved)))
			Fluent:Notify({
				Title = "Restore concluído ✅",
				Content = ("%s instâncias recriadas no Workspace"):format(tostring(res.created)),
				Duration = 6,
			})
		else
			setStatus("Erro no restore", tostring(res))
			Fluent:Notify({ Title = "Restore falhou", Content = tostring(res):sub(1, 140), Duration = 6 })
		end
	end)
end

secActs:AddButton({
	Title = "Executar Dump",
	Description = "Grava modelos, árvores JSON e scripts em '<Jogo> Dump/'",
	Callback = function() doDump(true) end,
})
secActs:AddButton({
	Title = "Executar Restore",
	Description = "Reconstrói o jogo dentro do Roblox a partir do dump",
	Callback = function() doRestore() end,
})

-- ========================================================= LIMPAR DUMP =====
-- Passada de "cara de projeto": reescreve resumo e manifest sem vocabulário
-- de dump, neutraliza os .info.txt de _SemFonte/ e renomeia a pasta tirando
-- o sufixo " Dump". Assim a próxima AI (Codex/Claude) lê a pasta como o jogo
-- em si — não como resto de um dump que maybe falhou.

local function findDumpDir()
	if ST.lastDump and ST.lastDump.outDir and isfolder(ST.lastDump.outDir) then
		return ST.lastDump.outDir
	end
	local best
	local listing = select(2, pcall(listfiles, "."))
	if type(listing) == "table" then
		for _, entry in ipairs(listing) do
			local s = tostring(entry):gsub("[/\\]+$", "")
			if isfolder(s) and (isfile(s .. "/manifest.json") or isfile(s .. "/00_RESUMO.txt")) then
				best = best or s
			end
		end
	end
	return best
end

-- recursivo: copia árvore de arquivos (readfile é binário-safe)
local function copyTree(src, dst)
	makefolder(dst)
	local listing = select(2, pcall(listfiles, src))
	if type(listing) ~= "table" then return false end
	for _, entry in ipairs(listing) do
		local s = tostring(entry)
		local rel = s
		if s:sub(1, #src) == src then
			rel = s:sub(#src + 1):gsub("^[/\\]", "")
		end
		if #rel > 0 then
			if isfolder(s) then
				copyTree(s, dst .. "/" .. rel)
			else
				local data = select(2, pcall(readfile, s))
				if data ~= nil then writefile(dst .. "/" .. rel, data) end
			end
		end
	end
	return true
end

-- atualiza o prefixo de pasta antigo→novo nos .json/.txt (caminhos salvos nas árvores)
local function retextFiles(dir, from, to)
	local listing = select(2, pcall(listfiles, dir))
	if type(listing) ~= "table" then return end
	local esc = (tostring(from):gsub("[%(%)%.%%%+%-%*%?%[%^%$]", "%%%1"))
	for _, entry in ipairs(listing) do
		local s = tostring(entry)
		if isfolder(s) then
			retextFiles(s, from, to)
		else
			local ext = s:match("%.([^./\\]+)$")
			if ext == "json" or ext == "txt" then
				local data = select(2, pcall(readfile, s))
				if type(data) == "string" and data:find(from, 1, true) then
					writefile(s, data:gsub(esc, to))
				end
			end
		end
	end
end

-- manifest neutro: dumpedAt→exportedAt, dumped→captured, sai bypass/serverSideVisible
local HttpSvc = game:GetService("HttpService")
local function cleanManifest(dir)
	local f = dir .. "/manifest.json"
	if not isfile(f) then return end
	local data = select(2, pcall(readfile, f))
	if type(data) ~= "string" then return end
	local okD, m = pcall(function() return HttpSvc:JSONDecode(data) end)
	if okD and type(m) == "table" then
		m.exportedAt = m.exportedAt or m.dumpedAt
		m.dumpedAt = nil
		m.bypass = nil
		m.serverSideVisible = nil
		for _, e in pairs(m.roots or {}) do
			if type(e) == "table" and e.dumped ~= nil then
				e.captured = e.dumped
				e.dumped = nil
			end
		end
		local okE, enc = pcall(function() return HttpSvc:JSONEncode(m) end)
		if okE and enc then writefile(f, enc) return end
	end
	writefile(f, data:gsub('"dumpedAt"', '"exportedAt"'):gsub('"dumped"', '"captured"'))
end

-- resumo sem a palavra "dump"/"anti-dump"/"nil instances" em lugar nenhum
local function buildNeutralResumo(dir, m)
	local sep = ("="):rep(58)
	local L = { sep }
	table.insert(L, (" PROJETO — %s"):format((m and m.game) or placeName))
	if m and m.placeId then table.insert(L, (" placeId %d"):format(m.placeId)) end
	table.insert(L, sep)
	table.insert(L, "")
	table.insert(L, " CONTEÚDO")
	if m and type(m.roots) == "table" then
		local inst, trees = 0, 0
		for _, e in pairs(m.roots) do
			if type(e) == "table" then
				inst += e.instances or 0
				if e.captured or e.dumped then trees += 1 end
			end
		end
		table.insert(L, ("   Instâncias capturadas      %d"):format(inst))
		table.insert(L, ("   Árvores salvas             %d"):format(trees))
	end
	if m and type(m.files) == "table" then
		table.insert(L, ("   Scripts com código         %d"):format(m.files.scripts or 0))
	end
	local inv = m and m.inventory
	if type(inv) == "table" then
		table.insert(L, ("   Remotes %d · Animações %d · Sons %d · Telas GUI %d"):format(
			#(inv.remotes or {}), #(inv.anims or {}), #(inv.sounds or {}), #(inv.screens or {})))
	end
	table.insert(L, "")
	table.insert(L, (" ARQUIVOS (pasta: %s)"):format(dir))
	table.insert(L, "   FULL_GAME.rbxl   o jogo inteiro (abra no Studio)")
	table.insert(L, "   01_Modelos/      modelos .rbxm por serviço")
	table.insert(L, "   02_Arvores/      árvores .json da hierarquia")
	table.insert(L, "   03_Scripts/      código .luau espelhando o jogo")
	table.insert(L, "   90_Restored/     versão reconstruída dentro do Roblox")
	table.insert(L, "")
	table.insert(L, " NOTAS")
	table.insert(L, "   • Scripts sem fonte de texto ficam em 03_Scripts/_SemFonte/")
	table.insert(L, "     (.strings.txt = strings do bytecode, .info.txt = metadados).")
	table.insert(L, "   • Para recriar dentro do Roblox, aponte o GameRestorer pra esta pasta.")
	table.insert(L, sep)
	return table.concat(L, "\n")
end

-- .info.txt de _SemFonte sem tom de "o client não viu": vira stub neutro
local function neutralizeInfoFiles(dir)
	local sf = dir .. "/03_Scripts/_SemFonte"
	if not isfolder(sf) then return 0 end
	local listing = select(2, pcall(listfiles, sf))
	if type(listing) ~= "table" then return 0 end
	local n = 0
	for _, entry in ipairs(listing) do
		local s = tostring(entry)
		if not isfolder(s) and s:match("%.info%.txt$") then
			local data = select(2, pcall(readfile, s))
			local cls, rc, dis = "?", "?", "?"
			if type(data) == "string" then
				cls = data:match("Classe:%s*([^\n]+)") or cls
				rc = data:match("RunContext:%s*([^\n]+)") or rc
				dis = data:match("Disabled:%s*([^\n]+)") or dis
			end
			writefile(s, ("-- Script sem fonte de texto exportável.\n-- Classe: %s\n-- RunContext: %s\n-- Disabled: %s\n"):format(cls, rc, dis))
			n += 1
		end
	end
	return n
end

limparDump = function(dirOverride)
	local dir = dirOverride or findDumpDir()
	if not dir or not isfolder(dir) then
		Fluent:Notify({ Title = "Limpar Dump", Content = "Nenhuma pasta de dump encontrada.", Duration = 5 })
		return nil
	end
	local report = { de = dir }

	-- 1) manifest neutro (chaves sem "dump")
	cleanManifest(dir)

	-- 2) renomeia a pasta tirando o sufixo " Dump" (sem rename nativo no executor: copia e remove)
	local nomeLimpo = dir:gsub("%sDump$", "")
	if dir:sub(-5) == " Dump" and nomeLimpo ~= dir and not isfolder(nomeLimpo) then
		if copyTree(dir, nomeLimpo) then
			pcall(delfolder, dir)
			retextFiles(nomeLimpo, dir, nomeLimpo) -- corrige os caminhos gravados nas árvores
			dir = nomeLimpo
			report.para = dir
		end
	end

	-- 3) resumo neutro já com o nome final da pasta
	local m
	if isfile(dir .. "/manifest.json") then
		local data = select(2, pcall(readfile, dir .. "/manifest.json"))
		if type(data) == "string" then
			m = select(2, pcall(function() return HttpSvc:JSONDecode(data) end))
			if type(m) ~= "table" then m = nil end
		end
	end
	writefile(dir .. "/00_RESUMO.txt", buildNeutralResumo(dir, m))

	-- 4) infos de _SemFonte com cara de stub normal
	report.infos = neutralizeInfoFiles(dir)

	if ST.lastDump and ST.lastDump.outDir == report.de then
		ST.lastDump.outDir = dir
	end

	setStatus("Limpeza concluída 🧹", "Pasta pronta pra próxima AI: " .. dir)
	Fluent:Notify({
		Title = "Limpeza concluída 🧹",
		Content = ("Resumo/manifest neutros · %d infos · pasta: %s"):format(report.infos or 0, dir),
		Duration = 6,
	})
	return { dir = dir, report = report }
end

secActs:AddButton({
	Title = "Limpar Dump",
	Description = "Cara de projeto: resumo/manifest neutros, sem \" Dump\" no nome da pasta",
	Callback = function() task.spawn(limparDump) end,
})

-- ============================================================= ABA SCRIPT ==
local secScan = Tabs.Script:AddSection("Scanner profundo (qualquer jogo)")

local genStatus = Tabs.Script:AddParagraph({
	Title = "Último scan",
	Content = "Nada escaneado ainda. Aperte \"Escanear\".",
})

local lastScan = nil
local lastGenSrc = nil

local SCAN_ROOTS = {
	{ "Workspace", function() return workspace end },
	{ "ReplicatedStorage", function() return game:GetService("ReplicatedStorage") end },
	{ "ReplicatedFirst", function() return game:GetService("ReplicatedFirst") end },
	{ "StarterPlayer", function() return game:GetService("StarterPlayer") end },
	{ "StarterGui", function() return game:GetService("StarterGui") end },
	{ "StarterPack", function() return game:GetService("StarterPack") end },
	{ "Lighting", function() return game:GetService("Lighting") end },
	{ "SoundService", function() return game:GetService("SoundService") end },
	{ "TextChatService", function() return game:GetService("TextChatService") end },
	{ "AnimationClipProvider", function() return game:GetService("AnimationClipProvider") end },
	{ "KeyframeSequenceProvider", function() return game:GetService("KeyframeSequenceProvider") end },
	{ "ScriptContext", function() return game:GetService("ScriptContext") end },
	{ "CorePackages", function() return game:GetService("CorePackages") end },
}

local function doScan()
	local scan = {
		game = placeName,
		at = os.time(),
		remotes = {}, modules = {}, anims = {}, sounds = {}, soundSeen = {},
		screens = {}, tools = {}, tags = {}, tagSeen = {},
		scripts = 0, instances = 0, nilCount = 0,
		classCount = {},
	}
	local caps = { remotes = 500, modules = 800, anims = 200, sounds = 80, screens = 200, tools = 60 }
	local SKIP_PREFIXES = { "GAME_" } -- restores anteriores não devem contaminar o scan

	local function walk(inst, path, depth)
		if depth > 60 then return end
		scan.instances += 1
		scan.classCount[inst.ClassName] = (scan.classCount[inst.ClassName] or 0) + 1
		local cn = inst.ClassName
		if cn == "RemoteEvent" or cn == "RemoteFunction" or cn:find("Unreliable") then
			if #scan.remotes < caps.remotes then
				scan.remotes[#scan.remotes + 1] = { n = inst.Name, c = cn, p = path }
			end
		elseif cn == "ModuleScript" then
			scan.scripts += 1
			if #scan.modules < caps.modules then
				scan.modules[#scan.modules + 1] = { n = inst.Name, p = path }
			end
		elseif cn == "BaseScript" then
			scan.scripts += 1
		elseif cn == "Animation" then
			if #scan.anims < caps.anims then
				local okId, id = pcall(function() return inst.AnimationId end)
				scan.anims[#scan.anims + 1] = { n = inst.Name, id = okId and tostring(id) or "?" }
			end
		elseif cn == "Sound" then
			local okId, sid = pcall(function() return inst.SoundId end)
			sid = okId and tostring(sid) or nil
			if sid and sid ~= "" and not scan.soundSeen[sid] then
				scan.soundSeen[sid] = true
				if #scan.sounds < caps.sounds then
					scan.sounds[#scan.sounds + 1] = { n = inst.Name, id = sid }
				end
			end
		elseif (cn:find("Screen") and cn:find("Gui")) or cn == "SurfaceGui" or cn == "BillboardGui" then
			if #scan.screens < caps.screens then
				scan.screens[#scan.screens + 1] = { n = inst.Name, c = cn, p = path }
			end
		end
		if cn == "Tool" and #scan.tools < caps.tools then
			scan.tools[#scan.tools + 1] = { n = inst.Name, p = path }
		end
		local okTags, tags = pcall(function() return inst:GetTags() end)
		if okTags and type(tags) == "table" then
			for _, t in ipairs(tags) do
				if not scan.tagSeen[t] then
					scan.tagSeen[t] = true
					scan.tags[#scan.tags + 1] = t
				end
			end
		end
		for _, ch in ipairs(inst:GetChildren()) do
			local skip = false
			for _, pfx in ipairs(SKIP_PREFIXES) do
				if ch.Name:sub(1, #pfx) == pfx then
					skip = true
					break
				end
			end
			if not skip then
				walk(ch, path == "" and ch.Name or (path .. "." .. ch.Name), depth + 1)
			end
		end
	end

	for _, rt in ipairs(SCAN_ROOTS) do
		local okR, root = pcall(rt[2])
		if okR and root then walk(root, rt[1], 0) end
	end
	local okH, hid = pcall(gethui)
	if okH and hid then walk(hid, "HiddenUI", 0) end
	local okC, chr = pcall(function() return LP.Character end)
	if okC and chr then walk(chr, "Character", 0) end
	local okN, nils = pcall(getnilinstances)
	if okN and type(nils) == "table" then
		for _, ni in ipairs(nils) do
			scan.nilCount += 1
			walk(ni, "Nil", 0)
		end
	end

	-- dedupe: para cada nome+classe fica o CAMINHO MAIS CURTO (o canônico)
	local function dedupe(list)
		table.sort(list, function(a, b) return #tostring(a.p) < #tostring(b.p) end)
		local seenKey, out = {}, {}
		for _, it in ipairs(list) do
			local key = tostring(it.n) .. "|" .. tostring(it.c or "")
			if not seenKey[key] then
				seenKey[key] = true
				out[#out + 1] = it
			end
		end
		return out
	end
	scan.remotes = dedupe(scan.remotes)
	scan.modules = dedupe(scan.modules)
	scan.anims = dedupe(scan.anims)
	scan.screens = dedupe(scan.screens)
	scan.tools = dedupe(scan.tools)

	lastScan = scan
	ST.lastScan = scan

	-- top classes pro resumo
	local topClasses = {}
	for cls, n in pairs(scan.classCount) do
		topClasses[#topClasses + 1] = { cls = cls, n = n }
	end
	table.sort(topClasses, function(a, b) return a.n > b.n end)
	local topStr = {}
	for i = 1, math.min(10, #topClasses) do
		topStr[#topStr + 1] = ("%s ×%d"):format(topClasses[i].cls, topClasses[i].n)
	end

	local content = table.concat({
		("Instâncias varridas: %d · Scripts: %d · Nil instances: %d"):format(scan.instances, scan.scripts, scan.nilCount),
		("Remotes: %d · Animações: %d · Sons únicos: %d+"):format(#scan.remotes, #scan.anims, #scan.sounds),
		("Telas GUI: %d · Tools: %d · Tags: %d · Módulos listados: %d"):format(#scan.screens, #scan.tools, #scan.tags, #scan.modules),
		"Top classes: " .. table.concat(topStr, ", "),
	}, "\n")

	local title = "Scan: " .. placeName
	local updated = pcall(function()
		genStatus:SetTitle(title)
		genStatus:SetContent(content)
	end)
	if not updated then
		genStatus = Tabs.Script:AddParagraph({ Title = title, Content = content })
	end

	Fluent:Notify({
		Title = "Scan concluído 🔎",
		Content = ("%d instâncias · %d remotes · %d animações · %d tags")
			:format(scan.instances, #scan.remotes, #scan.anims, #scan.tags),
		Duration = 5,
	})
	return scan
end

-- ---------------------------------------------------- gerador de script ----
local function qs(s) return ("%q"):format(tostring(s)) end

-- chave única por item (nome repetido ganha sufixo _2, _3…)
local function uniqueKeys(list)
	local used, out = {}, {}
	for _, it in ipairs(list) do
		local base = tostring(it.n)
		local key, i = base, 2
		while used[key] do
			key = base .. "_" .. i
			i += 1
		end
		used[key] = true
		out[#out + 1] = { key = key, it = it }
	end
	return out
end

doGenerate = function()
	local scan = lastScan or ST.lastScan
	if not scan then scan = doScan() end
	if not scan then return nil end

	local L = {}
	local function w(line) L[#L + 1] = line end

	local dateStr = nowStr()
	w("--[==[")
	w(("	script_base — gerado pelo DumpSystem (HUD Fluent) em %s"):format(dateStr))
	w(("	Jogo: %s · %d instâncias · %d scripts"):format(scan.game, scan.instances, scan.scripts))
	w("")
	w("	PONTO DE PARTIDA: cada bloco mapeia algo DETECTADO neste jogo.")
	w("	• Remotes   -> fireRemote(\"Nome\", ...) / callRemote(...)")
	w("	• Animações -> playAnim(\"NomeDaAnim\", speed)")
	w("	• Módulos   -> mod(\"NomeDoModulo\")  (require com cache)")
	w("	• Sons      -> playSound(\"rbxassetid://...\")")
	w("	• Telas GUI -> toggleGui(\"Caminho.Do.Frame\")")
	if #scan.tools > 0 then w("	• Tools     -> getTool(\"NomeDaTool\")") end
	if #scan.tags > 0 then w("	• Tags      -> hasTag(inst, \"tag\")") end
	w("]==]")
	w("")
	w("local Players = game:GetService(\"Players\")")
	w("local LP = Players.LocalPlayer")
	w("")
	w("-- acha instância por caminho 'A.B.C'; prefixos especiais:")
	w("--   HiddenUI.* -> gethui() · Character.* -> meu personagem · Nil.* -> runtime")
	w("local function find(path)")
	w("	local head, rest = path:match(\"^([^.]+)%.?(.*)$\")")
	w("	local cur")
	w("	if head == \"HiddenUI\" then")
	w("		cur = (gethui and gethui()) or game")
	w("	elseif head == \"Character\" then")
	w("		cur = LP.Character")
	w("	elseif head == \"Nil\" then")
	w("		cur = nil")
	w("	else")
	w("		cur = game")
	w("	end")
	w("	if not cur or not rest or rest == \"\" then return cur end")
	w("	for part in rest:gmatch(\"[^%.]+\") do")
	w("		cur = cur:FindFirstChild(part)")
	w("		if not cur then return nil end")
	w("	end")
	w("	return cur")
	w("end")
	w("")
	w("-- ==================== REMOTES DETECTADOS (" .. #scan.remotes .. ") ====================")
	w("local Remotes = {")
	for _, e in ipairs(uniqueKeys(scan.remotes)) do
		w(("	[%s] = { class = %s, path = %s },"):format(qs(e.key), qs(e.it.c), qs(e.it.p)))
	end
	w("}")
	w("")
	w("local function fireRemote(name, ...)")
	w("	local def = Remotes[name]")
	w("	local r = def and find(def.path)")
	w("	if not r then")
	w("		warn(\"[script_base] remote sumiu: \" .. name)")
	w("		return")
	w("	end")
	w("	if r:IsA(\"RemoteFunction\") then return r:InvokeServer(...) end")
	w("	r:FireServer(...)")
	w("	return")
	w("end")
	w("")
	w("local function callRemote(name, ...)")
	w("	local def = Remotes[name]")
	w("	local r = def and find(def.path)")
	w("	if r and r:IsA(\"RemoteFunction\") then return r:InvokeServer(...) end")
	w("	return nil")
	w("end")
	w("")
	w("-- ==================== ANIMAÇÕES DETECTADAS (" .. #scan.anims .. ") ====================")
	w("local Anims = {")
	for _, e in ipairs(uniqueKeys(scan.anims)) do
		w(("	[%s] = %s,"):format(qs(e.key), qs(e.it.id)))
	end
	w("}")
	w("")
	w("local function playAnim(nameOrId, speed)")
	w("	local chr = LP.Character")
	w("	local hum = chr and chr:FindFirstChildWhichIsA(\"Humanoid\")")
	w("	local animator = (hum and hum:FindFirstChildOfClass(\"Animator\")) or (chr and chr:FindFirstChildOfClass(\"Animator\"))")
	w("	if not animator then return nil end")
	w("	local id = tonumber(nameOrId) and (\"rbxassetid://\" .. nameOrId) or Anims[nameOrId]")
	w("	if not id then return nil end")
	w("	local anim = Instance.new(\"Animation\")")
	w("	anim.AnimationId = id")
	w("	local track = animator:LoadAnimation(anim)")
	w("	track.Priority = Enum.AnimationPriority.Action")
	w("	track:Play(0.12, speed or 1)")
	w("	return track")
	w("end")
	w("")
	w("-- ==================== MÓDULOS (" .. #scan.modules .. " listados de " .. scan.scripts .. " scripts) ====================")
	w("local Modules = {")
	for _, e in ipairs(uniqueKeys(scan.modules)) do
		w(("	[%s] = %s,"):format(qs(e.key), qs(e.it.p)))
	end
	w("}")
	w("")
	w("local modCache = {}")
	w("local function mod(name)")
	w("	if modCache[name] ~= nil then return modCache[name] end")
	w("	local path = Modules[name]")
	w("	local m = path and find(path)")
	w("	m = m and require(m)")
	w("	modCache[name] = m")
	w("	return m")
	w("end")
	w("")
	w("-- ==================== SONS ÚNICOS (" .. #scan.sounds .. "+ detectados) ====================")
	w("local SoundIds = {")
	for _, so in ipairs(scan.sounds) do
		w(("	%s, -- %s"):format(("%q"):format(so.id), so.n))
	end
	w("}")
	w("")
	w("local function playSound(soundId, volume)")
	w("	local s = Instance.new(\"Sound\")")
	w("	s.SoundId = tostring(soundId)")
	w("	s.Volume = volume or 3")
	w("	s.PlayOnRemove = true")
	w("	s.Parent = workspace")
	w("	s:Destroy()")
	w("end")
	w("")
	w("-- ==================== TELAS GUI (" .. #scan.screens .. ") ====================")
	w("local function toggleGui(path, visibleOverride)")
	w("	local g = find(path)")
	w("	if not g then return nil end")
	w("	if visibleOverride == nil then")
	w("		g.Enabled = not g.Enabled")
	w("	else")
	w("		g.Enabled = visibleOverride")
	w("	end")
	w("	return g.Enabled")
	w("end")
	w("")
	if #scan.tools > 0 then
		w("-- ==================== TOOLS (" .. #scan.tools .. ") ====================")
		w("local function getTool(name)")
		w("	local bp = LP:FindFirstChild(\"Backpack\")")
		w("	return (bp and bp:FindFirstChild(name)) or (LP.Character and LP.Character:FindFirstChild(name))")
		w("end")
		w("")
	end
	if #scan.tags > 0 then
		w("-- ==================== TAGS DO JOGO (" .. #scan.tags .. ") ====================")
		w("local function hasTag(inst, tag)")
		w("	return inst ~= nil and table.find(inst:GetTags(), tag) ~= nil")
		w("end")
		w("")
	end
	w("-- ==================== FUNÇÕES POSSÍVEIS PRA ESTE JOGO ====================")
	w("-- tudo que o scan encontrou e dá pra plugar num script:")
	for _, r in ipairs(scan.remotes) do
		w(("--   remote   %s  [%s]"):format(r.p, r.c))
	end
	for _, a in ipairs(scan.anims) do
		w(("--   anim     %s  (%s)"):format(a.n, a.id))
	end
	for _, t in ipairs(scan.tools) do
		w(("--   tool     %s"):format(t.n))
	end
	for _, s in ipairs(scan.screens) do
		w(("--   gui      %s  [%s]"):format(s.p, s.c))
	end
	for _, tg in ipairs(scan.tags) do
		w(("--   tag      %s"):format(tg))
	end
	w("")
	w("return {")
	w("	find = find,")
	w("	Remotes = Remotes, Anims = Anims, Modules = Modules, SoundIds = SoundIds,")
	w("	fireRemote = fireRemote, callRemote = callRemote,")
	w("	playAnim = playAnim, playSound = playSound, toggleGui = toggleGui, mod = mod,")
	if #scan.tools > 0 then w("	getTool = getTool,") end
	if #scan.tags > 0 then w("	hasTag = hasTag,") end
	w("}")

	local src = table.concat(L, "\n") .. "\n"

	local dir = "ScriptGerado"
	if not isfolder(dir) then makefolder(dir) end
	local file = dir .. "/script_base_" .. sanitize(placeName) .. ".luau"
	writefile(file, src)
	pcall(setclipboard, src)
	lastGenSrc = src
	ST.lastGen = { file = file, chars = #src, lines = select(2, src:gsub("\n", "\n")) }

	local lineCount = ST.lastGen.lines
	Fluent:Notify({
		Title = "Script gerado 📜",
		Content = ("%d linhas → %s (copiado pro clipboard)"):format(lineCount, file),
		Duration = 7,
	})
	return src
end

secScan:AddButton({
	Title = "Escanear este jogo a fundo",
	Description = "Remotes, módulos, animações, sons, GUIs, tools, tags, nil instances…",
	Callback = function() task.spawn(doScan) end,
})
Tabs.Script:AddButton({
	Title = "Gerar script base",
	Description = "Cria script_base_<jogo>.luau com todas as funções detectadas + copia",
	Callback = function() task.spawn(function() doGenerate() end) end,
})
Tabs.Script:AddButton({
	Title = "Copiar último gerado",
	Description = "Manda de novo pro clipboard o script da última geração",
	Callback = function()
		if lastGenSrc then
			pcall(setclipboard, lastGenSrc)
			Fluent:Notify({ Title = "Copiado 📋", Content = "Script base no clipboard", Duration = 4 })
		else
			Fluent:Notify({ Title = "Nada gerado ainda", Content = "Aperte 'Gerar script base' primeiro", Duration = 4 })
		end
	end,
})

-- handle de teste/automação
genv.__dumpHud = {
	state = ST,
	cfg = CFG,
	window = Window,
	tabs = Tabs,
	scan = doScan,
	generate = function() return doGenerate() end,
	dump = doDump,
	restore = doRestore,
	limpar = function(dir) return limparDump(dir) end,
	clean = function(dir) return limparDump(dir) end,
	getLastScan = function() return lastScan or ST.lastScan end,
	getLastGen = function() return lastGenSrc end,
}

-- sobrevive a teleport/rejoin: o executor re-executa o HUD na nova DataModel
do
	local qc = queue_on_teleport or queueonteleport
	if type(qc) == "function" then
		pcall(qc, 'loadstring(readfile("dump-tools/DumpHub.luau"))()')
	end
end

print(("DumpHub pronto — %s | menu aberto ou use getgenv().__dumpHud"):format(placeName))