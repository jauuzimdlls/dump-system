# Dump System — clone/completo do seu jogo Roblox, com HUD

Sistema de **dump & restore** pra Roblox (executor Real e afins): salva o jogo
inteiro em disco (modelos binários, árvores JSON, todo o código exportado),
reconstrói ele dentro do Roblox quando quiser, e ainda varre o jogo atual pra
gerar um script base com as funções possíveis. Funciona em **qualquer jogo**.

## Como carregar (uma linha, estilo hub)

Com o GitHub (deste repositório):

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/SEU_USUARIO/dump-system/main/MainLoader.luau"))()
```

Offline / local (sem internet — lê do disco):

```lua
loadstring(readfile("dump-tools/MainLoader.luau"))()
```

Automático: copie o `MainLoader.luau` pra pasta **AutoExec** do seu executor
(aqui no Real já está: `autoexec/dump-system-loader.lua`) e ele roda sozinho
toda vez que você entra num jogo. Sobrevive a teleports/rejoins via
`queue_on_teleport`.

## Os arquivos

| Arquivo | O que faz |
|---|---|
| `MainLoader.luau` | loader de uma linha; cacheia/busca os fontes (local ou `BASE_URL`) |
| `GameDumper.luau` | dumpa o jogo pro disco (ver estrutura abaixo) |
| `GameRestorer.luau` | reconstrói o jogo dentro do Roblox a partir do dump |
| `DumpHub.luau` | HUD (Fluent): opções, botões de dump/restore/**limpar**, scanner profundo do jogo e gerador de script base |

O HUD também é chamável por handle: `getgenv().__dumpHud` com `.scan()`,
`.generate()`, `.dump()`, `.restore()`, `.limpar()` e `.cfg` (as opções ao vivo).

## Estrutura do dump gerado (`<Jogo> Dump/`)

```
00_RESUMO.txt      relatório humano (conteúdo + arquivos + como usar)
manifest.json      estatísticas completas em JSON
FULL_GAME.rbxl     o DataModel inteiro (abra no Studio)
01_Modelos/        <Root>.rbxm por serviço (Workspace, Lighting, UI...)
02_Arvores/        <Root>.json por serviço — entrada do Restorer
03_Scripts/        código .luau limpo, espelhando a hierarquia do jogo
03_Scripts/_SemFonte/   scripts opacos: strings do bytecode ou info
90_Restored/       RESTORED.rbxm (escrito depois pelo Restorer)
ScriptGerado/      script_base_<jogo>.luau (saída do "Criar Script")
```

## Opções (CONFIG no topo de cada script)

- `BYPASS_ANTI_DUMP` — nil instances + strings de bytecode dos scripts sem fonte
- `NIL_CAP = 0` — 0 = TUDO (sem limite de nil instances capturadas)
- `PRUNE_ENGINE_JUNK` — poda DataCost/HistoryId/Capabilities... do JSON
- `CLEAN_SOURCE` / `CLEAN_NAMES` — código e nomes limpos (cara de script legítimo)
- `SKIP_NAME_PREFIXES = {"GAME_"}` — não re-dumpar restores anteriores
- `INCLUDE_PLAYERS` / `INCLUDE_ENGINE` / `SAVE_FULL_MODEL` — o que vale peso
- `CLEAN_AFTER` (HUD) — roda o **Limpar Dump** sozinho no fim de cada dump (ligado)

O dump aguenta engine pesada: a árvore JSON tem teto de profundidade (`MAX_DEPTH`)
e laços longos cedem o thread (`task.wait`), então `Incluir engine` não trava nem
fecha o jogo no meio mais.

## Limpar Dump (cara de projeto)

Botão **Limpar Dump** no HUD (ou `__dumpHud.limpar()`): passa na pasta do dump e
tira toda a "cara de dump", pra outra AI (Codex/Claude) ler como o jogo em si:

- reescreve o `00_RESUMO.txt` sem as palavras *dump / anti-dump / nil instances*
- neutraliza o `manifest.json` (`dumpedAt`→`exportedAt`, `dumped`→`captured`, sai `bypass`)
- reescreve os `.info.txt` de `_SemFonte/` como stub neutro
- renomeia a pasta tirando o sufixo `" Dump"` (e corrige os caminhos nas árvores)

Com `CLEAN_AFTER` ligado isso roda automático no fim de cada dump.

## Criar script pra qualquer jogo

Aba **Criar Script** no HUD (ou `__dumpHud.generate()`): escaneia o jogo atual
a fundo (remotes, módulos, animações, sons, GUIs, tools, tags, nil instances,
com dedupe pelo caminho mais curto) e gera `script_base_<jogo>.luau` com
helpers prontos (`fireRemote`, `playAnim`, `mod`, `toggleGui`, ...) + a lista
comentada de tudo que foi encontrado. Copia pro clipboard automaticamente.

---

Feito com [Real MCP](https://github.com) + Fluent UI. Divirta-se clonando jogos.