--[[
	MainLoader — carrega o DumpSystem do jeito que hub se carrega
	(estilo zekehub), só que funcionando OFFLINE também.

	COMO USAR (as 3 formas):
	  1) Linha estilo zekehub (se você hospedar os arquivos):
	       loadstring(game:HttpGet("https://SEU-SITE/scripts/dumpsystem/MainLoader.lua"))()
	     -> preencha BASE_URL abaixo com "https://SEU-SITE/scripts/dumpsystem/"
	  2) Local (Real executor), sem internet:
	       loadstring(readfile("dump-tools/MainLoader.lua"))()
	  3) Automático: o Real já tem este arquivo no AutoExec —
	     ele roda sozinho toda vez que você entra em um jogo.

	O que ele faz:
	  • Baixa/lê o DumpHub.luau (o HUD) — é ele quem depois usa
	    GameDumper.luau e GameRestorer.luau via readfile.
	  • Evita carregar duas vezes na mesma sessão (âncora no Workspace).
	  • Expõe getgenv().MainLoader.recarregar() pra recarregar na mão.
]]

local PASTA_LOCAL = "dump-tools/"
-- GitHub: deste repo, os arquivos são buscados por HTTP como fallback/rede
local BASE_URL = "https://raw.githubusercontent.com/jauuzimdlls/dump-system/main/"

local function obter(nome)
	-- 1) disco local (rápido e offline)
	if isfile(PASTA_LOCAL .. nome) then
		local ok, s = pcall(readfile, PASTA_LOCAL .. nome)
		if ok and type(s) == "string" and #s > 0 then
			return s
		end
	end
	-- 2) fallback HTTP
	if BASE_URL then
		local ok, s = pcall(function()
			return game:HttpGet(BASE_URL .. nome)
		end)
		if ok and type(s) == "string" and #s > 0 then
			return s
		end
	end
	return nil
end

local function executar(nome)
	local src = obter(nome)
	if not src then
		warn("[MainLoader] não achei nem em disco nem na URL: " .. nome)
		return nil
	end
	local fn, err = loadstring(src, "@" .. nome)
	if not fn then
		warn("[MainLoader] erro de sintaxe em " .. nome .. ": " .. tostring(err))
		return nil
	end
	return fn()
end

-- âncora anti-duplicidade: morre junto com o DataModel no rejoin/teleport
local function ancorar(stamp)
	local anchor = workspace:FindFirstChild("MCP_DumpAnchors")
	if not anchor then
		anchor = Instance.new("Folder")
		anchor.Name = "MCP_DumpAnchors"
		anchor.Parent = workspace
	end
	return anchor
end

local srcHub = obter("DumpHub.luau")
if srcHub then
	local stamp = game.JobId .. "|" .. #srcHub
	local anchor = ancorar(stamp)
	if anchor:GetAttribute("lastStamp") ~= stamp then
		anchor:SetAttribute("lastStamp", stamp)
		executar("DumpHub.luau")
	else
		-- já carregado nesta sessão exata; nada a fazer
	end
else
	warn("[MainLoader] DumpHub.luau ausente — copie os fontes pra " .. PASTA_LOCAL)
end

getgenv().MainLoader = getgenv().MainLoader or {}
getgenv().MainLoader.recarregar = function()
	return executar("DumpHub.luau")
end
getgenv().MainLoader.executar = executar
getgenv().MainLoader.obter = obter

return true