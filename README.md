# LLMHUD

LLMHUD é um painel interativo para Termux que integra fluxos de trabalho com `llama.cpp` e arquivos `.modelfile`. O repositório atualmente distribui um instalador/atualizador shell único, [`llmhud-install-1.5.0-config-html-hud.sh`](llmhud-install-1.5.0-config-html-hud.sh), que também contém o código Python do aplicativo.

## Instalação

1. No Termux, baixe o instalador deste repositório e confira o conteúdo antes de executá-lo.
2. Execute-o no Termux (ele verifica o ambiente e instala Python via `pkg` se necessário):

   ```sh
   bash ./llmhud-install-1.5.0-config-html-hud.sh
   ```

O instalador grava o aplicativo em `$PREFIX/share/llmhud`, cria o comando `llmhud` em `$PREFIX/bin` e não substitui um comando `llm` preexistente de outro aplicativo. Se `llm` estiver disponível para o LLMHUD, ele também oferece `llm init` e `llm upd`.

## Uso e requisitos

- Abra o painel com `llmhud init` (ou `llm init`, se o instalador tiver criado o comando auxiliar).
- O modo de terminal original usa `llama-cli`; as interfaces HTML HUD e OG HUD precisam de `llama-server`. Instale/compile o alvo correspondente do `llama.cpp` e deixe o executável no `PATH`.
- O navegador de `.modelfile` pode usar arquivos como prompt ou criar modelos Ollama; essa ação requer o comando `ollama` instalado.
- As configurações e a lista de caminhos salvos ficam em `~/.config/llmhud/` (ou em `$XDG_CONFIG_HOME/llmhud/` quando definido).

## Atualização

`llmhud update` procura em `/storage` instaladores com nomes `llmhud-install*.sh` ou `llmhud-update*.sh` e permite selecionar um para atualizar. O comando auxiliar, se instalado, oferece `llm upd`. O instalador atual registra a versão 1.5.0.

## Organização do código

O script da raiz é hoje um pacote de instalação autocontido: ele incorpora o programa Python em um heredoc e cria os comandos de inicialização/atualização. Este README documenta esse arranjo existente; não move nem separa código, para evitar alterar o comportamento do instalador.
