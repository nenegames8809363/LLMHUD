#!/system/bin/sh
# LLMHUD_VERSION=1.5.0
# Instalador/atualizador do LLMHUD para Termux.
set -eu

PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
APP_DIR="$PREFIX/share/llmhud"
BIN_DIR="$PREFIX/bin"

if [ ! -d "$PREFIX" ] || [ ! -d "$BIN_DIR" ]; then
  echo "Erro: este instalador precisa ser executado dentro do Termux." >&2
  exit 1
fi

if [ ! -x "$PREFIX/bin/python" ]; then
  if command -v pkg >/dev/null 2>&1; then
    echo "Python não encontrado. Instalando pelo pkg..."
    pkg install -y python
  else
    echo "Erro: Python não está instalado. Execute: pkg install python" >&2
    exit 1
  fi
fi

mkdir -p "$APP_DIR" "$BIN_DIR"
cat > "$APP_DIR/llmhud.py" <<'__LLMHUD_PYTHON__'
#!/usr/bin/env python3
"""LLMHUD 1.5.0 - launcher de llama.cpp e gerenciador de Modelfiles."""
from __future__ import annotations

import json
import hashlib
import os
import re
import math
import signal
import select
import shlex
import shutil
import subprocess
import sys
import termios
import time
import tty
import socket
import urllib.request
import urllib.error
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from dataclasses import dataclass
from pathlib import Path
from typing import Optional

VERSION = "1.5.0"
RESET = "\033[0m"
BOLD = "\033[1m"
CYAN = "\033[96m"
GREEN = "\033[92m"
YELLOW = "\033[93m"
RED = "\033[91m"
DIM = "\033[2m"
REVERSE = "\033[7m"
SELECT_BG = "\033[48;5;24m\033[97m"
MODEL_MEDIA_TYPE = "application/vnd.ollama.image.model"


@dataclass
class Model:
    name: str
    path: Path
    size: int


def human_size(size: int) -> str:
    value = float(size)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if value < 1024 or unit == "TB":
            return f"{value:.1f} {unit}"
        value /= 1024
    return f"{value:.1f} TB"


def config_dir() -> Path:
    return Path(os.environ.get("XDG_CONFIG_HOME", str(Path.home() / ".config"))).expanduser() / "llmhud"


def saved_modelfiles_path() -> Path:
    return config_dir() / "saved_modelfiles.json"


def load_saved_modelfiles() -> list[str]:
    path = saved_modelfiles_path()
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(data, list):
            return [str(item) for item in data if isinstance(item, str)]
    except (OSError, UnicodeError, json.JSONDecodeError):
        pass
    return []


def save_modelfile_path(path: Path) -> bool:
    try:
        resolved = str(path.expanduser().resolve(strict=True))
        config_dir().mkdir(parents=True, exist_ok=True)
        saved = load_saved_modelfiles()
        if resolved not in saved:
            saved.append(resolved)
        saved_modelfiles_path().write_text(json.dumps(saved, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        return True
    except (OSError, RuntimeError):
        return False


def remove_saved_modelfile(path_text: str) -> bool:
    try:
        saved = [item for item in load_saved_modelfiles() if item != path_text]
        config_dir().mkdir(parents=True, exist_ok=True)
        saved_modelfiles_path().write_text(json.dumps(saved, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        return True
    except OSError:
        return False



SETTINGS_DEFAULTS = {"language": "pt", "sound": True}


def settings_path() -> Path:
    return config_dir() / "settings.json"


def load_settings() -> dict:
    data = dict(SETTINGS_DEFAULTS)
    try:
        saved = json.loads(settings_path().read_text(encoding="utf-8"))
        if isinstance(saved, dict):
            if saved.get("language") in {"pt", "en"}:
                data["language"] = saved["language"]
            if isinstance(saved.get("sound"), bool):
                data["sound"] = saved["sound"]
    except (OSError, UnicodeError, json.JSONDecodeError):
        pass
    return data


def save_settings() -> bool:
    try:
        config_dir().mkdir(parents=True, exist_ok=True)
        settings_path().write_text(json.dumps(SETTINGS, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        return True
    except OSError:
        return False


SETTINGS = load_settings()

# Traduções da interface. O conteúdo produzido pelo modelo não passa por esta função.
TRANSLATIONS = {
    "LLMHUD • Painel principal": "LLMHUD • Main panel",
    "Iniciar llama.cpp": "Start llama.cpp",
    "Navegar pelos .modelfile (usar como prompt ou criar modelo)": "Browse .modelfile (use as prompt or create model)",
    "Modelfiles salvos": "Saved Modelfiles",
    "Configurações": "Settings",
    "Sair": "Exit",
    "Idioma": "Language",
    "Som": "Sound",
    "Português": "Portuguese",
    "Inglês": "English",
    "Ativado": "On",
    "Desativado": "Off",
    "Voltar": "Back",
    "Escolha o idioma": "Choose language",
    "Som de navegação": "Navigation sound",
    "↑/↓ navega • Enter seleciona • Ctrl+C sai": "↑/↓ move • Enter selects • Ctrl+C exits",
    "Use ↑/↓ e Enter. Q ou Esc volta.": "Use ↑/↓ and Enter. Q or Esc goes back.",
    "Use ↑/↓ e Enter. Q ou Esc para cancelar.": "Use ↑/↓ and Enter. Q or Esc to cancel.",
    "Não usar System Prompt": "Do not use a System Prompt",
    "Navegar em /storage e escolher um .modelfile": "Browse /storage and choose a .modelfile",
    "Substituir (parâmetros)?": "Replace (parameters)?",
    "Sim • substituir os valores do comando": "Yes • replace command values",
    "Não • manter os valores padrão": "No • keep default values",
    "Somente parâmetros compatíveis com llama-cli aparecem nesta lista.": "Only parameters compatible with llama-cli appear in this list.",
    "1/2 • Escolha o modelo": "1/2 • Choose model",
    "Escolha a interface": "Choose interface",
    "llama.cpp HUD • terminal original": "llama.cpp HUD • original terminal",
    "HTML HUD • navegador": "HTML HUD • browser",
    "LLMHUD OG HUD • terminal personalizado": "LLMHUD OG HUD • custom terminal",
    "Configurações do LLMHUD": "LLMHUD settings",
    "Idioma atual": "Current language",
    "Som dos menus": "Menu sounds",
    "Idioma alterado.": "Language changed.",
    "Som atualizado.": "Sound setting updated.",
    "LLMHUD • llama.cpp": "LLMHUD • llama.cpp",
    "Perfil Turbo": "Turbo profile",
    "Abrindo navegador...": "Opening browser...",
    "Digite /exit para sair da conversa.": "Type /exit to leave the conversation.",
    "Texto entre ** ** aparece em cinza. Texto entre parênteses permanece normal.": "Text between ** ** appears gray. Text inside parentheses stays normal.",
    "HTML HUD disponível em: ": "HTML HUD available at: ",
    "Pressione Ctrl+C aqui para encerrar o HUD e o servidor.": "Press Ctrl+C here to close the HUD and server.",
    "Iniciando llama-server... isso pode levar um pouco enquanto o modelo carrega.": "Starting llama-server... loading the model may take a little while.",
    "Instale/compile o alvo llama-server do llama.cpp para usar HTML HUD e OG HUD.": "Install/build the llama-server target from llama.cpp to use HTML HUD and OG HUD.",
    "Pressione Enter para continuar...": "Press Enter to continue...",
    "Você": "You",
    "IA": "AI",
    "Servidor encerrado.": "Server stopped.",
    "Texto entre ** ** aparece em cinza. Texto entre parênteses permanece normal.": "Text between ** ** appears gray. Text inside parentheses stays normal.",
    "Digite /exit para sair da conversa.": "Type /exit to leave the conversation.",
    "Texto entre ** ** aparece em cinza. Texto entre parênteses permanece normal.": "Text between ** ** appears gray. Text inside parentheses stays normal.",
    "HTML HUD disponível em: ": "HTML HUD available at: ",
    "Pressione Ctrl+C aqui para encerrar o HUD e o servidor.": "Press Ctrl+C here to close the HUD and server.",
    "Iniciando llama-server... isso pode levar um pouco enquanto o modelo carrega.": "Starting llama-server... loading the model may take a little while.",
    "Instale/compile o alvo llama-server do llama.cpp para usar HTML HUD e OG HUD.": "Install/build the llama-server target from llama.cpp to use HTML HUD and OG HUD.",
    "Pressione Enter para continuar...": "Press Enter to continue...",
    "Procurando modelos instalados pelo Ollama...\n": "Looking for Ollama models...\n",
    "Parâmetros detectados no Modelfile": "Parameters detected in Modelfile",
    "Somente parâmetros compatíveis com llama-cli aparecem nesta lista.": "Only parameters compatible with llama-cli are listed.",
    "Pasta atual: ": "Current folder: ",
    "↑/↓ navegar • Enter abrir/selecionar": "↑/↓ browse • Enter open/select",
    "Confirmar criação?": "Confirm creation?",
    "Criar modelo agora": "Create model now",
    "Modelfile selecionado": "Selected Modelfile",
    "Usar como System Prompt no llama.cpp": "Use as System Prompt in llama.cpp",
    "Criar um modelo Ollama com este Modelfile": "Create an Ollama model with this Modelfile",
    "Salvar caminho para usar depois": "Save path for later",
    "Remover dos salvos": "Remove from saved list",
    "O que vamos fazer?": "What should we do?",
    "Executar llama-cli agora": "Run llama-cli now",
    "Copiar comando (Termux:API)": "Copy command (Termux:API)",
    "Voltar ao menu": "Back to menu",
    "Personalize idioma e sons do HUD.": "Customize HUD language and sounds.",
    "Não encontrei o comando ollama no PATH.": "Could not find ollama in PATH.",
    "Arquivo não encontrado ou sem permissão de leitura.": "File not found or unreadable.",
    "Comando copiado!": "Command copied!",
    "Não encontrei termux-clipboard-set. Instale o Termux:API se quiser copiar.": "Could not find termux-clipboard-set. Install Termux:API to copy.",
    "Não encontrei llama-server no PATH.": "Could not find llama-server in PATH.",
    "O servidor não iniciou corretamente. Veja o log:": "The server did not start correctly. Check the log:",
    "Não consegui abrir o navegador automaticamente.": "Could not open the browser automatically.",
    "Acesse manualmente:": "Open manually:",
    "Parâmetros do Modelfile": "Modelfile parameters",
    "A interface HTML usa llama-server; o modo original usa llama-cli.": "The HTML interface uses llama-server; original mode uses llama-cli.",
    "Navegador de Modelfiles": "Modelfile browser",
    "Confirmar criação?": "Confirm creation?",
    "Criar modelo agora": "Create model now",
    "Modelfile selecionado": "Selected Modelfile",
    "Usar como System Prompt no llama.cpp": "Use as System Prompt in llama.cpp",
    "Criar um modelo Ollama com este Modelfile": "Create an Ollama model with this Modelfile",
    "Salvar caminho para usar depois": "Save path for later",
    "Modelfiles salvos": "Saved Modelfiles",
    "Usar salvo": "Use saved",
    "Remover dos salvos": "Remove from saved list",
    "System Prompt": "System Prompt",
    "Arquivos .modelfile podem ser usados como prompt ou como receita Ollama.": "Modelfiles can be used as a prompt or as an Ollama recipe.",
    "O que vamos fazer?": "What should we do?",
    "Executar llama-cli agora": "Run llama-cli now",
    "Copiar comando (Termux:API)": "Copy command (Termux:API)",
    "Voltar ao menu": "Back to menu",
    "Iniciando o modelo... Ctrl+C interrompe.": "Starting model... Ctrl+C interrupts.",
    "Personalize idioma e sons do HUD.": "Customize the HUD language and sounds.",
    "Som dos menus • ": "Menu sounds • ",
    "Idioma • ": "Language • ",
    "Texto entre ** ** aparece em cinza. Texto entre parênteses permanece normal.": "Text between ** ** appears gray. Text in parentheses stays normal.",
    "Digite /exit para sair da conversa.\n": "Type /exit to leave the conversation.\n",
    "Procurando modelos instalados pelo Ollama...\n": "Looking for Ollama models...\n",
    "Selecionar um arquivo GGUF manualmente...": "Select a GGUF file manually...",
    "Caminho completo do arquivo GGUF (vazio cancela): ": "Full GGUF file path (empty cancels): ",
    "Escolha como deseja conversar com o modelo.": "Choose how you want to chat with the model.",
    "↑/↓ navegar • Enter abrir/selecionar": "↑/↓ browse • Enter open/select",
    "Pasta atual: ": "Current folder: ",
    "No Termux, execute 'termux-setup-storage' e permita o acesso aos arquivos.": "In Termux, run 'termux-setup-storage' and allow file access.",
    "Não consigo abrir ": "Cannot open ",
    "Arquivo não encontrado ou sem permissão de leitura.": "File not found or unreadable.",
    "Não encontrei o comando ollama no PATH.": "Could not find ollama in PATH.",
    "Nome do novo modelo Ollama (ex.: meu-bot:latest; vazio cancela): ": "New Ollama model name (e.g. my-bot:latest; empty cancels): ",
    "Ollama vai construir um modelo novo usando esse Modelfile.": "Ollama will build a new model using this Modelfile.",
    "Criando ": "Creating ",
    "Caminho salvo!": "Path saved!",
    "Não consegui salvar o caminho.": "Could not save the path.",
    "Escolha um arquivo salvo para usar como prompt, criar modelo ou remover.": "Choose a saved file to use as a prompt, create a model, or remove it.",
    "Esse arquivo não existe mais.": "This file no longer exists.",
    "Não encontrei llama-cli no PATH. Confira sua instalação do llama.cpp.": "Could not find llama-cli in PATH. Check your llama.cpp installation.",
    "Não encontrei termux-clipboard-set. Instale o Termux:API se quiser copiar.": "Could not find termux-clipboard-set. Install Termux:API to copy.",
    "Comando copiado!": "Command copied!",
    "Falha ao copiar: ": "Copy failed: ",
    "LLMHUD • Atualizador": "LLMHUD • Updater",
    "Procurando instaladores em /storage/...\n": "Looking for installers in /storage...\n",
    "Não encontrei llmhud-install*.sh nem llmhud-update*.sh.": "Could not find llmhud-install*.sh or llmhud-update*.sh.",
    "Baixe o instalador atualizado para a pasta Download e execute 'llm upd' novamente.": "Download the updated installer to Download and run 'llm upd' again.",
    "Caso ainda não tenha dado permissão, execute: termux-setup-storage": "If storage permission is not enabled, run: termux-setup-storage",
    "Executando instalador selecionado...": "Running selected installer...",
    "Atualização interrompida.": "Update interrupted.",
    "Falha ao iniciar o servidor: ": "Failed to start server: ",
    "Servidor encerrado.": "Server stopped.",
    "Texto entre ** ** aparece em cinza. Texto entre parênteses permanece normal.": "Text between ** ** appears gray. Text inside parentheses stays normal.",
    "Digite /exit para sair da conversa.": "Type /exit to leave the conversation.",
    "Texto entre ** ** aparece em cinza. Texto entre parênteses permanece normal.": "Text between ** ** appears gray. Text inside parentheses stays normal.",
    "HTML HUD disponível em: ": "HTML HUD available at: ",
    "Pressione Ctrl+C aqui para encerrar o HUD e o servidor.": "Press Ctrl+C here to close the HUD and server.",
    "Iniciando llama-server... isso pode levar um pouco enquanto o modelo carrega.": "Starting llama-server... loading the model may take a little while.",
    "Instale/compile o alvo llama-server do llama.cpp para usar HTML HUD e OG HUD.": "Install/build the llama-server target from llama.cpp to use HTML HUD and OG HUD.",
    "Pressione Enter para continuar...": "Press Enter to continue...",
    "Procurando modelos instalados pelo Ollama...\n": "Looking for Ollama models...\n",
    "Parâmetros detectados no Modelfile": "Parameters detected in Modelfile",
    "Somente parâmetros compatíveis com llama-cli aparecem nesta lista.": "Only parameters compatible with llama-cli are listed.",
    "Pasta atual: ": "Current folder: ",
    "↑/↓ navegar • Enter abrir/selecionar": "↑/↓ browse • Enter open/select",
    "Confirmar criação?": "Confirm creation?",
    "Criar modelo agora": "Create model now",
    "Modelfile selecionado": "Selected Modelfile",
    "Usar como System Prompt no llama.cpp": "Use as System Prompt in llama.cpp",
    "Criar um modelo Ollama com este Modelfile": "Create an Ollama model with this Modelfile",
    "Salvar caminho para usar depois": "Save path for later",
    "Remover dos salvos": "Remove from saved list",
    "O que vamos fazer?": "What should we do?",
    "Executar llama-cli agora": "Run llama-cli now",
    "Copiar comando (Termux:API)": "Copy command (Termux:API)",
    "Voltar ao menu": "Back to menu",
    "Personalize idioma e sons do HUD.": "Customize HUD language and sounds.",
    "Não encontrei o comando ollama no PATH.": "Could not find ollama in PATH.",
    "Arquivo não encontrado ou sem permissão de leitura.": "File not found or unreadable.",
    "Comando copiado!": "Command copied!",
    "Não encontrei termux-clipboard-set. Instale o Termux:API se quiser copiar.": "Could not find termux-clipboard-set. Install Termux:API to copy.",
    "Texto entre ** ** aparece em cinza. Texto entre parênteses permanece normal.": "Text between ** ** appears gray. Text in parentheses stays normal.",
    "Digite /exit para sair da conversa.": "Type /exit to leave the conversation.",
    "Texto entre ** ** aparece em cinza. Texto entre parênteses permanece normal.": "Text between ** ** appears gray. Text inside parentheses stays normal.",
    "HTML HUD disponível em: ": "HTML HUD available at: ",
    "Pressione Ctrl+C aqui para encerrar o HUD e o servidor.": "Press Ctrl+C here to close the HUD and server.",
    "Iniciando llama-server... isso pode levar um pouco enquanto o modelo carrega.": "Starting llama-server... loading the model may take a little while.",
    "Instale/compile o alvo llama-server do llama.cpp para usar HTML HUD e OG HUD.": "Install/build the llama-server target from llama.cpp to use HTML HUD and OG HUD.",
    "Pressione Enter para continuar...": "Press Enter to continue...",
    "HTML HUD disponível em: ": "HTML HUD available at: ",
    "Pressione Ctrl+C aqui para encerrar o HUD e o servidor.": "Press Ctrl+C here to close the HUD and server.",
    "Cancelar": "Cancel",
    "[atualizar lista]": "[refresh list]",
    "[cancelar]": "[cancel]",
    "../  [pasta anterior]": "../  [parent folder]",
    "Escolha um número (ou Q): ": "Choose a number (or Q): ",
    " selecionado": " selected",
    " acima": " above",
    " abaixo": " below",
    " ↑/↓ mover   Enter selecionar   Q/Esc voltar": " ↑/↓ move   Enter select   Q/Esc back",
    "Não consigo abrir ": "Cannot open ",
    "No Termux, execute 'termux-setup-storage' e permita o acesso aos arquivos.": "In Termux, run 'termux-setup-storage' and allow file access.",
    "Não consegui atualizar a lista.": "Could not update the list.",
    "Caminho salvo!": "Path saved!",

}


def tr(value: str) -> str:
    if SETTINGS.get("language", "pt") != "en":
        return value
    if value in TRANSLATIONS:
        return TRANSLATIONS[value]
    # Translate known fragments in dynamic labels while leaving paths/model names intact.
    for pt, en in sorted(TRANSLATIONS.items(), key=lambda item: len(item[0]), reverse=True):
        if pt and pt in value:
            value = value.replace(pt, en)
    return value


def play_beep() -> None:
    if SETTINGS.get("sound", True):
        try:
            sys.stdout.write("\a")
            sys.stdout.flush()
        except OSError:
            pass


def ui_print(*args, **kwargs):
    # Traduz mensagens de interface conhecidas sem alterar texto livre da IA.
    translated = []
    for arg in args:
        if isinstance(arg, str):
            val = arg
            if SETTINGS.get("language") == "en":
                # Prefixos usados em mensagens dinâmicas.
                prefixes = {
                    "Modelo:": "Model:", "Arquivo:": "File:", "Tamanho:": "Size:",
                    "Perfil:": "Profile:", "System Prompt:": "System Prompt:",
                    "System Prompt original:": "Original System Prompt:",
                    "Substituições do Modelfile:": "Modelfile overrides:",
                    "Comando montado:": "Built command:", "Caminho atual:": "Current folder:",
                    "Criando ": "Creating ", "Modelo '": "Model '",
                }
                for old, new in prefixes.items():
                    if val.startswith(old):
                        val = new + val[len(old):]
                        break
                val = tr(val)
            translated.append(val)
        else:
            translated.append(arg)
    __import__("builtins").print(*translated, **kwargs)


def ui_input(prompt: str = "") -> str:
    return __import__("builtins").input(tr(prompt))


# As funções existentes usam print/input para mensagens da interface.
print = ui_print
input = ui_input

def ollama_models_dir() -> Path:
    configured = os.environ.get("OLLAMA_MODELS")
    return Path(configured).expanduser() if configured else Path.home() / ".ollama" / "models"


def display_name_from_manifest(manifest_path: Path, manifests_dir: Path) -> str:
    parts = manifest_path.relative_to(manifests_dir).parts
    if len(parts) >= 4 and parts[1] == "library":
        repo_parts = parts[2:-1]
    elif len(parts) >= 4:
        repo_parts = parts[1:-1]
    else:
        repo_parts = parts[:-1]
    repo = "/".join(repo_parts) or manifest_path.parent.name
    return f"{repo}:{manifest_path.name}"


def discover_ollama_models() -> list[Model]:
    root = ollama_models_dir()
    manifests_dir, blobs_dir = root / "manifests", root / "blobs"
    if not manifests_dir.is_dir() or not blobs_dir.is_dir():
        return []
    found: list[Model] = []
    for manifest_path in manifests_dir.rglob("*"):
        if not manifest_path.is_file():
            continue
        try:
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        except (OSError, UnicodeError, json.JSONDecodeError):
            continue
        digest = next((layer.get("digest") for layer in manifest.get("layers", [])
                       if layer.get("mediaType") == MODEL_MEDIA_TYPE), None)
        if not digest:
            config = manifest.get("config", {})
            if config.get("mediaType") == MODEL_MEDIA_TYPE:
                digest = config.get("digest")
        if not isinstance(digest, str) or not digest.startswith("sha256:"):
            continue
        blob_path = blobs_dir / ("sha256-" + digest.split(":", 1)[1])
        if not blob_path.is_file():
            continue
        try:
            size = blob_path.stat().st_size
        except OSError:
            size = 0
        found.append(Model(display_name_from_manifest(manifest_path, manifests_dir), blob_path, size))
    unique = {(item.name, str(item.path)): item for item in found}
    return sorted(unique.values(), key=lambda item: item.name.lower())


def clear_screen() -> None:
    sys.stdout.write("\033[2J\033[H")
    sys.stdout.flush()


def read_key() -> str:
    fd = sys.stdin.fileno()
    first = os.read(fd, 1).decode("utf-8", errors="ignore")
    if first in ("\r", "\n"):
        return "ENTER"
    if first in ("q", "Q"):
        return "QUIT"
    if first in ("j", "J"):
        return "DOWN"
    if first in ("k", "K"):
        return "UP"
    if first != "\x1b":
        return first
    sequence = ""
    while select.select([fd], [], [], 0.06)[0] and len(sequence) < 4:
        sequence += os.read(fd, 1).decode("utf-8", errors="ignore")
    if sequence.endswith("A"):
        return "UP"
    if sequence.endswith("B"):
        return "DOWN"
    return "ESC"


def fit_terminal(text: str, width: int) -> str:
    """Corta texto para caber em uma linha do terminal."""
    if width <= 0:
        return ""
    if len(text) <= width:
        return text
    if width <= 1:
        return text[:width]
    return text[:width - 1] + "…"


def menu(title: str, options: list[str], subtitle: str = "Use ↑/↓ e Enter. Q ou Esc volta.") -> Optional[int]:
    """Menu com viewport rolável: o cursor fica visível mesmo em listas grandes."""
    title = tr(title)
    subtitle = tr(subtitle)
    options = [tr(option) for option in options]
    if not options:
        return None
    selected = 0
    fd = sys.stdin.fileno()
    if not sys.stdin.isatty():
        print(title)
        for index, option in enumerate(options, 1):
            print(f"  {index}. {option}")
        while True:
            raw = input("Escolha um número (ou Q): ").strip().lower()
            if raw == "q":
                return None
            if raw.isdigit() and 1 <= int(raw) <= len(options):
                return int(raw) - 1
            print("Opção inválida.")

    old_settings = termios.tcgetattr(fd)
    try:
        tty.setcbreak(fd)
        while True:
            terminal = shutil.get_terminal_size((80, 24))
            width = max(24, terminal.columns)
            rows = max(10, terminal.lines)
            inner = width - 4

            # Cabeçalho: 4 linhas. Rodapé: 4 linhas. Deixa uma linha de folga
            # para evitar que o terminal role a tela quando o teclado Android abre.
            visible_count = max(1, rows - 9)
            visible_count = min(visible_count, len(options))

            # Mantém a seleção aproximadamente no centro enquanto ela avança.
            first = max(0, selected - visible_count // 2)
            first = min(first, max(0, len(options) - visible_count))
            last = min(len(options), first + visible_count)

            top = "╭" + "─" * (width - 2) + "╮"
            divider = "├" + "─" * (width - 2) + "┤"
            bottom = "╰" + "─" * (width - 2) + "╯"
            title_text = fit_terminal(f" LLMHUD {VERSION}  /  {title}", inner)
            subtitle_text = fit_terminal(" " + subtitle, inner)

            lines = [
                f"{CYAN}{BOLD}{top}{RESET}",
                f"{CYAN}│{RESET} {BOLD}{title_text:<{inner}}{RESET} {CYAN}│{RESET}",
                f"{CYAN}│{RESET} {DIM}{subtitle_text:<{inner}}{RESET} {CYAN}│{RESET}",
                f"{CYAN}{divider}{RESET}",
            ]

            for index in range(first, last):
                item = fit_terminal(options[index], inner - 4)
                if index == selected:
                    label = f" ❯  {item}"
                    content = fit_terminal(label, inner)
                    lines.append(
                        f"{CYAN}│{RESET} {SELECT_BG}{content:<{inner}}{RESET} {CYAN}│{RESET}"
                    )
                else:
                    label = f"    {item}"
                    lines.append(f"{CYAN}│{RESET} {label:<{inner}} {CYAN}│{RESET}")

            above = first
            below = len(options) - last
            scroll = [f"{selected + 1}/{len(options)}{tr(' selecionado')}"]
            if above:
                scroll.append(f"↑ {above}{tr(' acima')}")
            if below:
                scroll.append(f"↓ {below}{tr(' abaixo')}")
            hint = "  " + "   •   ".join(scroll)
            lines.extend([
                f"{CYAN}{divider}{RESET}",
                f"{CYAN}│{RESET} {DIM}{fit_terminal(hint, inner):<{inner}}{RESET} {CYAN}│{RESET}",
                f"{CYAN}│{RESET} {GREEN}{fit_terminal(tr(' ↑/↓ mover   Enter selecionar   Q/Esc voltar'), inner):<{inner}}{RESET} {CYAN}│{RESET}",
                f"{CYAN}{bottom}{RESET}",
            ])

            clear_screen()
            sys.stdout.write("\n".join(lines) + "\033[J")
            sys.stdout.flush()

            key = read_key()
            if key in ("UP", "DOWN", "ENTER"):
                play_beep()
            if key == "UP":
                selected = (selected - 1) % len(options)
            elif key == "DOWN":
                selected = (selected + 1) % len(options)
            elif key == "ENTER":
                return selected
            elif key in ("QUIT", "ESC"):
                return None
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, old_settings)
        clear_screen()



def settings_menu() -> None:
    while True:
        lang_label = "Português" if SETTINGS.get("language") == "pt" else "English"
        sound_label = "Ativado" if SETTINGS.get("sound") else "Desativado"
        choice = menu("Configurações do LLMHUD", [
            f"Idioma • {lang_label}",
            f"Som dos menus • {sound_label}",
            "Voltar",
        ], "Personalize idioma e sons do HUD.")
        if choice is None or choice == 2:
            return
        if choice == 0:
            lang = menu("Escolha o idioma", ["Português", "Inglês"])
            if lang is not None:
                SETTINGS["language"] = "pt" if lang == 0 else "en"
                save_settings()
                print("Idioma alterado.")
                pause()
        elif choice == 1:
            SETTINGS["sound"] = not SETTINGS.get("sound", True)
            save_settings()
            print("Som atualizado.")
            play_beep()
            pause()

def storage_start() -> Path:
    """Começa em /storage para permitir navegar por emulated/0/Download etc."""
    candidates = [Path("/storage"), Path("/sdcard"), Path.home() / "storage" / "shared"]
    for candidate in candidates:
        if not candidate.is_dir():
            continue
        try:
            with os.scandir(candidate) as iterator:
                next(iterator, None)
            return candidate
        except OSError:
            continue
    return Path("/storage")


def is_modelfile(path: Path) -> bool:
    return path.is_file() and (path.suffix.lower() == ".modelfile" or path.name.lower() == "modelfile")


def browse_modelfile() -> Optional[Path]:
    """Navegação interativa por uma pasta de cada vez; nunca varre a árvore toda."""
    root = storage_start()
    current = root
    while True:
        try:
            entries: list[tuple[str, Path]] = []
            with os.scandir(current) as iterator:
                for entry in iterator:
                    if entry.name.startswith("."):
                        continue
                    try:
                        path = Path(entry.path)
                        # Segue diretórios vinculados do Android, como /storage/emulated.
                        if entry.is_dir(follow_symlinks=True):
                            entries.append(("dir", path))
                        elif entry.is_file(follow_symlinks=True) and is_modelfile(path):
                            entries.append(("file", path))
                    except OSError:
                        continue
            entries.sort(key=lambda pair: (pair[0] != "dir", pair[1].name.casefold()))
        except OSError as exc:
            clear_screen()
            print(f"{RED}Não consigo abrir {current}: {exc}{RESET}")
            print("No Termux, execute 'termux-setup-storage' e permita o acesso aos arquivos.")
            pause()
            if current == root:
                return None
            current = current.parent
            continue

        options: list[str] = []
        actions: list[tuple[str, Optional[Path]]] = []
        if current != root:
            options.append("../  [pasta anterior]")
            actions.append(("up", current.parent))
        for kind, path in entries:
            # Ícones simples de uma coluna para não quebrar o alinhamento do terminal.
            marker = "▸ " if kind == "dir" else "◇ "
            options.append(marker + path.name + ("/" if kind == "dir" else ""))
            actions.append((kind, path))
        options.extend(["[atualizar lista]", "[cancelar]"])
        actions.extend([("refresh", None), ("cancel", None)])
        location = str(current).rstrip("/") + "/"
        choice = menu("Navegador de Modelfiles", options, f"Pasta atual: {location}  |  ↑/↓ navegar • Enter abrir/selecionar")
        if choice is None:
            return None
        action, path = actions[choice]
        if action == "cancel":
            return None
        if action == "refresh":
            continue
        if action in ("up", "dir") and path is not None:
            current = path
        elif action == "file" and path is not None:
            return path.resolve()


def extract_system_prompt_file(source: Path) -> Optional[Path]:
    """Se for um Modelfile Ollama, extrai seu bloco SYSTEM para llama.cpp.

    Se não houver SYSTEM num Modelfile com diretivas, não inventa um prompt.
    Arquivos simples de texto continuam podendo ser usados como prompt.
    """
    try:
        content = source.read_text(encoding="utf-8")
    except (OSError, UnicodeError):
        return source

    lines = content.splitlines()
    for index, line in enumerate(lines):
        match = re.match(r"^\s*SYSTEM\s+(.*)$", line, flags=re.IGNORECASE)
        if not match:
            continue
        first = match.group(1)
        if first.startswith('"""'):
            body = first[3:]
            collected: list[str] = []
            if '"""' in body:
                collected.append(body.split('"""', 1)[0])
            else:
                collected.append(body)
                for following in lines[index + 1:]:
                    if '"""' in following:
                        collected.append(following.split('"""', 1)[0])
                        break
                    collected.append(following)
            prompt = "\n".join(collected).strip("\n")
        else:
            # Forma simples: SYSTEM seguido do texto na mesma linha.
            prompt = first.strip()
        digest = hashlib.sha256((str(source.resolve()) + "\0" + prompt).encode("utf-8")).hexdigest()[:16]
        cache_dir = config_dir() / "prompt_cache"
        try:
            cache_dir.mkdir(parents=True, exist_ok=True)
            cached = cache_dir / f"{source.stem}-{digest}.system.txt"
            cached.write_text(prompt + "\n", encoding="utf-8")
            return cached
        except OSError:
            return source

    # Se o arquivo é um Modelfile com diretivas, mas não tem SYSTEM, não inventa
    # um prompt com FROM/PARAMETER/TEMPLATE. Arquivos de texto simples continuam válidos.
    if re.search(r"^\s*(FROM|PARAMETER|TEMPLATE|ADAPTER|LICENSE|MESSAGE)\b", content, flags=re.IGNORECASE | re.MULTILINE):
        return None
    return source


def ask_model_name() -> Optional[str]:
    while True:
        name = input("Nome do novo modelo Ollama (ex.: meu-bot:latest; vazio cancela): ").strip()
        if not name:
            return None
        if "\n" in name or "\r" in name:
            print(f"{RED}Nome inválido.{RESET}")
            continue
        return name


def create_from_modelfile(path: Path) -> int:
    ollama = shutil.which("ollama")
    if not ollama:
        print(f"{RED}Não encontrei o comando ollama no PATH.{RESET}")
        pause()
        return 127
    name = ask_model_name()
    if not name:
        return 0
    command = [ollama, "create", name, "-f", str(path)]
    print(f"\n{BOLD}Comando:{RESET} {shlex.join(command)}")
    print(f"{YELLOW}Ollama vai construir um modelo novo usando esse Modelfile.{RESET}")
    confirm = menu("Confirmar criação?", ["Criar modelo agora", "Cancelar"])
    if confirm != 0:
        return 0
    print(f"\n{GREEN}Criando {name}...{RESET}\n")
    try:
        result = subprocess.run(command, check=False)
        if result.returncode == 0:
            print(f"\n{GREEN}Modelo '{name}' criado com sucesso!{RESET}")
        else:
            print(f"\n{RED}ollama create terminou com código {result.returncode}.{RESET}")
        pause()
        return result.returncode
    except KeyboardInterrupt:
        print("\nCriação interrompida pelo usuário.")
        return 130
    except OSError as exc:
        print(f"\n{RED}Falha ao executar Ollama: {exc}{RESET}")
        pause()
        return 1


def use_modelfile_as_system_prompt(path: Path) -> int:
    if not save_modelfile_path(path):
        print(f"{YELLOW}Aviso: não consegui salvar o caminho, mas vou tentar usar o arquivo mesmo assim.{RESET}")
        pause()
    return launch_llama(system_prompt_source=path)


def handle_modelfile(path: Path) -> None:
    while True:
        action = menu("Modelfile selecionado", [
            "Usar como System Prompt no llama.cpp",
            "Criar um modelo Ollama com este Modelfile",
            "Salvar caminho para usar depois",
            "Voltar",
        ], str(path))
        if action is None or action == 3:
            return
        if action == 0:
            use_modelfile_as_system_prompt(path)
        elif action == 1:
            create_from_modelfile(path)
        elif action == 2:
            if save_modelfile_path(path):
                print(f"{GREEN}Caminho salvo!{RESET}\n{path}")
            else:
                print(f"{RED}Não consegui salvar o caminho.{RESET}")
            pause()


def saved_modelfiles_menu() -> None:
    while True:
        saved = load_saved_modelfiles()
        labels = []
        for item in saved:
            exists = Path(item).is_file()
            labels.append(f"{Path(item).name}  •  {item}" if exists else f"[não encontrado] {item}")
        labels.append("Voltar")
        choice = menu("Modelfiles salvos", labels, "Escolha um arquivo salvo para usar como prompt, criar modelo ou remover.")
        if choice is None or choice == len(saved):
            return
        path_text = saved[choice]
        path = Path(path_text)
        action = menu(f"Modelfile: {path.name}", [
            "Usar como System Prompt no llama.cpp",
            "Criar modelo Ollama usando este arquivo",
            "Remover dos salvos",
            "Voltar",
        ], str(path))
        if action == 0 and path.is_file():
            use_modelfile_as_system_prompt(path)
        elif action == 1 and path.is_file():
            create_from_modelfile(path)
        elif action == 2:
            if remove_saved_modelfile(path_text):
                print(f"{GREEN}Caminho removido da lista.{RESET}")
            else:
                print(f"{RED}Não consegui atualizar a lista.{RESET}")
            pause()
        elif action in (0, 1) and not path.is_file():
            print(f"{RED}Esse arquivo não existe mais.{RESET}")
            pause()


def ask_path(raw_prompt: str) -> Optional[Path]:
    while True:
        raw = input(raw_prompt).strip()
        if not raw:
            return None
        try:
            parts = shlex.split(raw)
            cleaned = parts[0] if len(parts) == 1 else raw
        except ValueError:
            cleaned = raw
        candidate = Path(cleaned).expanduser()
        if candidate.is_file() and os.access(candidate, os.R_OK):
            return candidate.resolve()
        print(f"{RED}Arquivo não encontrado ou sem permissão de leitura.{RESET}")


# Perfil avançado solicitado: afinidade de CPU, Flash Attention e modo conversa.
BASE_LLAMA_ARGS = [
    "-c", "2048",
    "-b", "512",
    "-ub", "256",
    "-t", "2",
    "-Cr", "6-7",
    "--cpu-strict", "1",
    "-tb", "8",
    "-Crb", "0-7",
    "--prio", "2",
    "--poll", "100",
    "--mmap",
    "-ngl", "0",
    "-fa", "on",
    "-ctk", "q8_0",
    "-ctv", "q8_0",
    "--temp", "0.65",
    "--repeat-penalty", "1.12",
    "-cnv",
]

# Somente parâmetros com equivalência clara no llama-cli são traduzidos.
# Diretivas como stop, template e num_gpu não são convertidas automaticamente.
PARAMETER_MAP = {
    "num_ctx": ("-c", "int", 1, 1048576),
    "num_batch": ("-b", "int", 1, 1048576),
    "num_thread": ("-t", "int", 1, 256),
    "temperature": ("--temp", "float", 0.0, 10.0),
    "repeat_penalty": ("--repeat-penalty", "float", 0.0, 10.0),
    "repeat_last_n": ("--repeat-last-n", "int", 0, 1048576),
    "top_k": ("--top-k", "int", 0, 1000000),
    "top_p": ("--top-p", "float", 0.0, 1.0),
    "min_p": ("--min-p", "float", 0.0, 1.0),
    "seed": ("-s", "int", -1, 2147483647),
    "num_predict": ("-n", "int", -1, 2147483647),
    "num_keep": ("--keep", "int", -1, 1048576),
    "presence_penalty": ("--presence-penalty", "float", -10.0, 10.0),
    "frequency_penalty": ("--frequency-penalty", "float", -10.0, 10.0),
    "typical_p": ("--typical-p", "float", 0.0, 1.0),
}


def read_modelfile_parameters(source: Optional[Path]) -> list[dict[str, str]]:
    """Lê PARAMETERs válidos e traduzíveis de um Modelfile do Ollama."""
    if source is None or not source.is_file():
        return []
    latest: dict[str, dict[str, str]] = {}
    try:
        lines = source.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError):
        return []

    for line in lines:
        if not re.match(r"^\s*PARAMETER\s+", line, flags=re.IGNORECASE):
            continue
        try:
            parts = shlex.split(line, comments=True, posix=True)
        except ValueError:
            continue
        if len(parts) != 3 or parts[0].upper() != "PARAMETER":
            continue
        key = parts[1].lower()
        spec = PARAMETER_MAP.get(key)
        if spec is None:
            continue
        flag, kind, minimum, maximum = spec
        raw_value = parts[2]
        try:
            if kind == "int":
                number = int(raw_value, 10)
                if number < minimum or number > maximum:
                    continue
                value = str(number)
            else:
                number = float(raw_value)
                if not math.isfinite(number) or number < minimum or number > maximum:
                    continue
                value = format(number, ".8g")
        except (TypeError, ValueError, OverflowError):
            continue
        latest[key] = {"key": key, "flag": flag, "value": value}

    return list(latest.values())


def apply_modelfile_parameters(command: list[str], overrides: list[dict[str, str]]) -> list[str]:
    """Substitui flags-base existentes ou acrescenta flags opcionais."""
    result = list(command)
    for item in overrides:
        flag, value = item["flag"], item["value"]
        try:
            index = result.index(flag)
        except ValueError:
            result.extend([flag, value])
        else:
            if index + 1 < len(result):
                result[index + 1] = value
            else:
                result.extend([flag, value])
    return result


def build_llama_command(model: Model, system_prompt: Optional[Path], overrides: Optional[list[dict[str, str]]] = None) -> list[str]:
    command = ["llama-cli", "-m", str(model.path), *BASE_LLAMA_ARGS]
    if overrides:
        command = apply_modelfile_parameters(command, overrides)
    if system_prompt is not None:
        command.extend(["--system-prompt-file", str(system_prompt)])
    return command


def shell_preview(command: list[str], wake_lock_available: bool) -> str:
    llama = "OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 " + shlex.join(command)
    if wake_lock_available:
        return "termux-wake-lock && (\n  trap 'termux-wake-unlock' EXIT\n  trap 'exit 130' INT\n  trap 'exit 143' TERM\n  " + llama + "\n)"
    return llama


def run_llama_process(command: list[str]) -> int:
    """Aplica env vars, segura o aparelho quando possível e sempre libera o wake-lock."""
    executable = shutil.which("llama-cli")
    if not executable:
        print(f"{RED}Não encontrei llama-cli no PATH. Confira sua instalação do llama.cpp.{RESET}")
        pause()
        return 127

    command = list(command)
    command[0] = executable
    env = os.environ.copy()
    env["OMP_NUM_THREADS"] = "1"
    env["OPENBLAS_NUM_THREADS"] = "1"

    wake_lock = shutil.which("termux-wake-lock")
    wake_unlock = shutil.which("termux-wake-unlock")
    locked = False
    if wake_lock and wake_unlock:
        try:
            lock_result = subprocess.run([wake_lock], check=False)
            locked = lock_result.returncode == 0
        except OSError:
            locked = False
    if not locked:
        print(f"{YELLOW}Aviso: termux-wake-lock não está disponível; continuando sem manter a tela/CPU acordada.{RESET}")

    process = None
    try:
        print(f"\n{GREEN}Iniciando o modelo... Ctrl+C interrompe.{RESET}\n")
        process = subprocess.Popen(command, env=env)
        return process.wait()
    except KeyboardInterrupt:
        if process is not None and process.poll() is None:
            try:
                process.send_signal(signal.SIGINT)
            except OSError:
                pass
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                process.terminate()
                try:
                    process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
        print("\nExecução interrompida pelo usuário.")
        return 130
    except OSError as exc:
        print(f"{RED}Não foi possível iniciar llama-cli: {exc}{RESET}")
        pause()
        return 1
    finally:
        if locked and wake_unlock:
            try:
                subprocess.run([wake_unlock], check=False)
            except OSError:
                print(f"{YELLOW}Aviso: não consegui liberar o wake-lock automaticamente.{RESET}")

def pause(message: str = "Pressione Enter para continuar...") -> None:
    input(f"\n{DIM}{message}{RESET}")


def choose_system_prompt() -> Optional[Path]:
    saved = [Path(item) for item in load_saved_modelfiles() if Path(item).is_file()]
    options = ["Não usar System Prompt", "Navegar em /storage e escolher um .modelfile"]
    options.extend([f"Usar salvo: {path.name}  •  {path.parent}" for path in saved])
    choice = menu("System Prompt", options, "Arquivos .modelfile podem ser usados como prompt ou como receita Ollama.")
    if choice is None or choice == 0:
        return None
    if choice == 1:
        path = browse_modelfile()
        if path is not None:
            save_modelfile_path(path)
        return path
    path = saved[choice - 2]
    return path



def render_action_markup(text: str) -> str:
    """Mostra trechos entre ** ** em cinza; o restante permanece normal."""
    out = []
    position = 0
    for match in re.finditer(r"\*\*(.+?)\*\*", text, flags=re.DOTALL):
        out.append(text[position:match.start()])
        out.append("\033[90m" + match.group(1) + RESET)
        position = match.end()
    out.append(text[position:])
    return "".join(out)


def reserve_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def server_args(model: Model, overrides: list[dict[str, str]], port: int) -> list[str]:
    # Flags comuns aceitas por llama-server. Afinidade exclusiva do CLI (-Cr/-Crb)
    # e modo conversa (-cnv) ficam de fora do servidor.
    command = [
        "llama-server", "-m", str(model.path),
        "-c", "2048", "-b", "512", "-ub", "256",
        "-t", "2", "-tb", "8", "--mmap", "-ngl", "0",
        "-fa", "on", "-ctk", "q8_0", "-ctv", "q8_0",
        "--temp", "0.65", "--repeat-penalty", "1.12",
        "--host", "127.0.0.1", "--port", str(port),
    ]
    # O mapa de parâmetros inclui flags presentes nesta lista e acrescenta outras compatíveis.
    return apply_modelfile_parameters(command, overrides) if overrides else command


def acquire_wake_lock() -> tuple[bool, Optional[str]]:
    wake = shutil.which("termux-wake-lock")
    unlock = shutil.which("termux-wake-unlock")
    if not wake or not unlock:
        return False, unlock
    try:
        result = subprocess.run([wake], check=False)
        return result.returncode == 0, unlock
    except OSError:
        return False, unlock


def release_wake_lock(locked: bool, unlock: Optional[str]) -> None:
    if locked and unlock:
        try:
            subprocess.run([unlock], check=False)
        except OSError:
            print("Aviso: não consegui liberar o wake-lock automaticamente.")


def wait_server_ready(process: subprocess.Popen, port: int, log_path: Path, timeout: int = 180) -> bool:
    url = f"http://127.0.0.1:{port}/health"
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if process.poll() is not None:
            return False
        try:
            with urllib.request.urlopen(url, timeout=2) as response:
                if response.status == 200:
                    return True
        except (urllib.error.URLError, TimeoutError, OSError):
            pass
        time.sleep(0.5)
    return False


def open_browser(url: str) -> bool:
    opener = shutil.which("termux-open-url")
    if opener:
        try:
            return subprocess.run([opener, url], check=False).returncode == 0
        except OSError:
            pass
    am = shutil.which("am")
    if am:
        try:
            return subprocess.run([am, "start", "-a", "android.intent.action.VIEW", "-d", url], check=False).returncode == 0
        except OSError:
            pass
    return False


def stream_chat(api_url: str, messages: list[dict[str, str]]):
    payload = json.dumps({
        "messages": messages,
        "stream": True,
    }).encode("utf-8")
    request = urllib.request.Request(
        api_url + "/v1/chat/completions", data=payload,
        headers={"Content-Type": "application/json"}, method="POST"
    )
    with urllib.request.urlopen(request, timeout=3600) as response:
        for raw_line in response:
            line = raw_line.decode("utf-8", errors="replace").strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                break
            try:
                obj = json.loads(data)
            except json.JSONDecodeError:
                continue
            choices = obj.get("choices", [])
            if not choices:
                continue
            delta = choices[0].get("delta", {})
            content = delta.get("content")
            if isinstance(content, str) and content:
                yield content


def terminal_chat_loop(api_url: str, system_prompt: Optional[str]) -> int:
    history: list[dict[str, str]] = []
    clear_screen()
    print(f"{BOLD}{CYAN}LLMHUD OG HUD{RESET}")
    print("Texto entre ** ** aparece em cinza. Texto entre parênteses permanece normal.")
    print("Digite /exit para sair da conversa.\n")
    while True:
        try:
            user_text = input("Você > ").strip()
        except EOFError:
            return 0
        if user_text.lower() in {"/exit", "/quit", "/sair"}:
            return 0
        if not user_text:
            continue
        history.append({"role": "user", "content": user_text})
        messages = ([{"role": "system", "content": system_prompt}] if system_prompt else []) + history
        print("\n" + GREEN + "IA > " + RESET, end="", flush=True)
        answer_parts: list[str] = []
        in_action = False
        pending_star = False
        try:
            for chunk in stream_chat(api_url, messages):
                answer_parts.append(chunk)
                out = []
                for char in chunk:
                    if char == "*":
                        if pending_star:
                            in_action = not in_action
                            out.append("\033[90m" if in_action else RESET)
                            pending_star = False
                        else:
                            pending_star = True
                        continue
                    if pending_star:
                        out.append("*")
                        pending_star = False
                    out.append(char)
                if out:
                    sys.stdout.write("".join(out))
                    sys.stdout.flush()
            if pending_star:
                sys.stdout.write("*")
            if in_action:
                sys.stdout.write(RESET)
            sys.stdout.write("\n")
            sys.stdout.flush()
            answer = "".join(answer_parts)
            history.append({"role": "assistant", "content": answer})
        except (urllib.error.URLError, OSError, TimeoutError) as exc:
            sys.stdout.write(RESET + "\n")
            print(f"{RED}Falha na comunicação com llama-server: {exc}{RESET}")
            history.pop()
        print()

def html_page() -> bytes:
    page = r"""<!doctype html>
<html lang="pt-BR"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>LLMHUD HTML</title><style>
:root{color-scheme:dark}*{box-sizing:border-box}body{margin:0;background:#090d14;color:#e7edf7;font:16px system-ui,sans-serif;display:flex;min-height:100vh;justify-content:center}
main{width:min(900px,100%);display:flex;flex-direction:column;padding:18px;gap:14px}.top{display:flex;align-items:center;justify-content:space-between;border:1px solid #263448;background:#101925;border-radius:18px;padding:14px 18px}.brand{font-weight:800;letter-spacing:.08em;color:#7dd3fc}.status{font-size:12px;color:#86efac}.chat{flex:1;min-height:55vh;display:flex;flex-direction:column;gap:12px}.bubble{white-space:pre-wrap;overflow-wrap:anywhere;line-height:1.55;padding:14px 16px;border-radius:16px;max-width:94%;background:#121d2b;border:1px solid #25364b}.user{align-self:flex-end;background:#123047}.assistant{align-self:flex-start}.action{color:#8b95a5}.composer{display:flex;gap:10px;position:sticky;bottom:0;background:#090d14;padding:8px 0}.composer textarea{flex:1;resize:vertical;min-height:52px;max-height:160px;border-radius:14px;border:1px solid #334155;background:#101925;color:#fff;padding:14px;font:inherit}.composer button{border:0;border-radius:14px;background:#0ea5e9;color:#001521;font-weight:800;padding:0 22px}.hint{color:#91a0b4;font-size:12px;text-align:center}
</style></head><body><main><header class="top"><div><div class="brand">LLMHUD / HTML HUD</div><small>Local inference • device only</small></div><span class="status" id="status">● conectado</span></header><section class="chat" id="chat"><div class="bubble assistant">Olá! Seu HUD HTML está pronto. ✨</div></section><form class="composer" id="form"><textarea id="message" placeholder="Digite sua mensagem..." required></textarea><button id="send">Enviar</button></form><div class="hint">**texto entre asteriscos duplos** aparece em cinza • Enter envia • Shift+Enter quebra linha</div></main>
<script>
const chat=document.getElementById('chat'),form=document.getElementById('form'),box=document.getElementById('message'),send=document.getElementById('send'),status=document.getElementById('status');let history=[];
function esc(s){return s.replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));}
function fmt(s){return esc(s).split(/\*\*(.*?)\*\*/gs).map((p,i)=>i%2?'<span class="action">'+p+'</span>':p).join('');}
function bubble(role,text){let d=document.createElement('div');d.className='bubble '+role;d.innerHTML=fmt(text);chat.appendChild(d);chat.scrollTop=chat.scrollHeight;return d;}
form.addEventListener('submit',async e=>{e.preventDefault();let text=box.value.trim();if(!text)return;box.value='';bubble('user',text);history.push({role:'user',content:text});let target=bubble('assistant','');send.disabled=true;status.textContent='● gerando';try{let res=await fetch('/chat',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({messages:history})});if(!res.ok)throw new Error(await res.text());let reader=res.body.getReader(),decoder=new TextDecoder(),buf='';while(true){let {value,done}=await reader.read();if(done)break;buf+=decoder.decode(value,{stream:true});let lines=buf.split('\n');buf=lines.pop();for(let line of lines){if(!line.startsWith('data:'))continue;let data=line.slice(5).trim();if(data==='[DONE]')continue;try{let obj=JSON.parse(data),delta=obj.choices?.[0]?.delta?.content;if(delta){target.dataset.raw=(target.dataset.raw||'')+delta;target.innerHTML=fmt(target.dataset.raw);chat.scrollTop=chat.scrollHeight;}}catch(_){}}}history.push({role:'assistant',content:target.dataset.raw||''});}catch(err){target.textContent='Erro: '+err.message;status.textContent='● erro';}finally{send.disabled=false;if(status.textContent!=='● erro')status.textContent='● connected';box.focus();}});
box.addEventListener('keydown',e=>{if(e.key==='Enter'&&!e.shiftKey){e.preventDefault();form.requestSubmit();}});
</script></body></html>"""
    if SETTINGS.get("language") == "en":
        replacements = {
            '<html lang="pt-BR">': '<html lang="en">',
            '<small>Local inference • device only</small>': '<small>Local inference • this device</small>',
            '● conectado': '● connected',
            '● gerando': '● generating',
            '● erro': '● error',
            "status.textContent!=='● erro'": "status.textContent!=='● error'",
            'Olá! Seu HUD HTML está pronto. ✨': 'Hello! Your HTML HUD is ready. ✨',
            'Digite sua mensagem...': 'Type your message...',
            '>Enviar</button>': '>Send</button>',
            '**texto entre asteriscos duplos** aparece em cinza • Enter envia • Shift+Enter quebra linha': '**text between double asterisks** appears gray • Enter sends • Shift+Enter makes a new line',
            "'Erro: '": "'Error: '",
        }
        for old, new in replacements.items():
            page = page.replace(old, new)
    return page.encode("utf-8")


def run_html_hud(api_url: str, system_prompt: Optional[str]) -> int:
    handler_prompt = system_prompt
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            return
        def do_GET(self):
            if self.path not in {"/", "/index.html"}:
                self.send_error(404)
                return
            body = html_page()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
        def do_POST(self):
            if self.path != "/chat":
                self.send_error(404)
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if length <= 0 or length > 2_000_000:
                    raise ValueError("Tamanho de requisição inválido.")
                data = json.loads(self.rfile.read(length).decode("utf-8"))
                messages = data.get("messages", [])
                if not isinstance(messages, list):
                    raise ValueError("Formato de conversa inválido.")
                if handler_prompt:
                    messages = [{"role": "system", "content": handler_prompt}] + messages
                payload = json.dumps({"messages": messages, "stream": True}).encode("utf-8")
                req = urllib.request.Request(api_url + "/v1/chat/completions", data=payload, headers={"Content-Type": "application/json"}, method="POST")
                with urllib.request.urlopen(req, timeout=3600) as upstream:
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                    self.send_header("Cache-Control", "no-cache")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    for chunk in upstream:
                        self.wfile.write(chunk)
                        self.wfile.flush()
            except (ValueError, UnicodeError, json.JSONDecodeError) as exc:
                body = json.dumps({"error": str(exc)}).encode("utf-8")
                self.send_response(400); self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
            except (urllib.error.URLError, OSError, TimeoutError) as exc:
                try:
                    body = json.dumps({"error": str(exc)}).encode("utf-8")
                    self.send_response(502); self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
                except OSError:
                    pass

    web_port = reserve_port()
    httpd = ThreadingHTTPServer(("127.0.0.1", web_port), Handler)
    url = f"http://127.0.0.1:{web_port}/"
    print(f"\n{GREEN}HTML HUD disponível em: {url}{RESET}")
    if not open_browser(url):
        print("Não consegui abrir o navegador automaticamente.")
        print(f"Acesse manualmente: {url}")
    print("Pressione Ctrl+C aqui para encerrar o HUD e o servidor.")
    try:
        httpd.serve_forever(poll_interval=0.25)
    except KeyboardInterrupt:
        print("\nServidor HTML encerrado.")
    finally:
        httpd.shutdown()
        httpd.server_close()
    return 0


def run_server_hud(model: Model, system_prompt_file: Optional[Path], overrides: list[dict[str, str]], mode: str) -> int:
    server_exe = shutil.which("llama-server")
    if not server_exe:
        print("Não encontrei llama-server no PATH.")
        print("Instale/compile o alvo llama-server do llama.cpp para usar HTML HUD e OG HUD.")
        pause()
        return 127
    port = reserve_port()
    command = server_args(model, overrides, port)
    command[0] = server_exe
    env = os.environ.copy()
    env["OMP_NUM_THREADS"] = "1"
    env["OPENBLAS_NUM_THREADS"] = "1"
    locked, unlock = acquire_wake_lock()
    log_dir = config_dir()
    log_dir.mkdir(parents=True, exist_ok=True)
    log_path = log_dir / "llama-server.log"
    process = None
    try:
        with log_path.open("wb") as log:
            print(f"\n{GREEN}Iniciando llama-server... isso pode levar um pouco enquanto o modelo carrega.{RESET}")
            process = subprocess.Popen(command, env=env, stdout=log, stderr=subprocess.STDOUT)
            if not wait_server_ready(process, port, log_path):
                print("O servidor não iniciou corretamente. Veja o log:")
                print(log_path)
                try:
                    tail = log_path.read_text(encoding="utf-8", errors="replace").splitlines()[-15:]
                    for line in tail:
                        print(line)
                except OSError:
                    pass
                return 1
            api_url = f"http://127.0.0.1:{port}"
            if mode == "html":
                prompt_text = None
                if system_prompt_file and system_prompt_file.is_file():
                    try:
                        prompt_text = system_prompt_file.read_text(encoding="utf-8")
                    except (OSError, UnicodeError):
                        prompt_text = None
                return run_html_hud(api_url, prompt_text)
            prompt_text = None
            if system_prompt_file and system_prompt_file.is_file():
                try:
                    prompt_text = system_prompt_file.read_text(encoding="utf-8")
                except (OSError, UnicodeError):
                    prompt_text = None
            return terminal_chat_loop(api_url, prompt_text)
    except KeyboardInterrupt:
        print("\nHUD encerrado pelo usuário.")
        return 130
    except OSError as exc:
        print(f"Falha ao iniciar o servidor: {exc}")
        pause()
        return 1
    finally:
        if process is not None and process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
        release_wake_lock(locked, unlock)
        print("Servidor encerrado.")


def launch_llama(system_prompt_source: Optional[Path] = None) -> int:
    clear_screen()
    print(f"{BOLD}{CYAN}LLMHUD {VERSION} • llama.cpp{RESET}")
    print("Procurando modelos instalados pelo Ollama...\n")
    models = discover_ollama_models()
    options = [f"{item.name}  •  {human_size(item.size)}" for item in models]
    options.append("Selecionar um arquivo GGUF manualmente...")
    index = menu("1/2 • Escolha o modelo", options)
    if index is None:
        return 0
    if index == len(models):
        model_path = ask_path("Caminho completo do arquivo GGUF (vazio cancela): ")
        if model_path is None:
            return 0
        model = Model(model_path.name, model_path, model_path.stat().st_size)
    else:
        model = models[index]

    if system_prompt_source is None:
        system_prompt_source = choose_system_prompt()
    elif system_prompt_source.is_file():
        save_modelfile_path(system_prompt_source)

    system_prompt = extract_system_prompt_file(system_prompt_source) if system_prompt_source else None
    detected = read_modelfile_parameters(system_prompt_source)
    applied: list[dict[str, str]] = []
    if detected:
        labels = [f"{item['key']}  →  {item['flag']} {item['value']}" for item in detected]
        clear_screen()
        print(f"{BOLD}{CYAN}Parâmetros detectados no Modelfile{RESET}\n")
        for label in labels:
            print("  • " + label)
        choice = menu("Substituir (parâmetros)?", [
            "Sim • substituir os valores do comando",
            "Não • manter os valores padrão",
        ], "Somente parâmetros compatíveis com llama-cli aparecem nesta lista.")
        if choice == 0:
            applied = detected

    mode = menu("Escolha a interface", [
        "llama.cpp HUD • terminal original",
        "HTML HUD • navegador",
        "LLMHUD OG HUD • terminal personalizado",
    ], "Escolha como deseja conversar com o modelo.")
    if mode is None:
        return 0
    if mode == 0:
        command = build_llama_command(model, system_prompt, applied)
        command_text = shell_preview(command, bool(shutil.which("termux-wake-lock") and shutil.which("termux-wake-unlock")))
        while True:
            clear_screen()
            print(f"{BOLD}{CYAN}LLMHUD {VERSION} • Revisão{RESET}\n")
            print(f"Modelo: {model.name}")
            print(f"Arquivo: {model.path}")
            print("Perfil: Turbo • llama.cpp original")
            print(f"System Prompt: {system_prompt_source or 'Nenhum'}")
            print(f"Substituições do Modelfile: {len(applied)} aplicadas")
            print(f"\nComando montado:\n{command_text}")
            action = menu("O que vamos fazer?", ["Executar llama-cli agora", "Copiar comando (Termux:API)", "Voltar ao menu"])
            if action is None or action == 2:
                return 0
            if action == 1:
                clipboard = shutil.which("termux-clipboard-set")
                if not clipboard:
                    print("Não encontrei termux-clipboard-set. Instale o Termux:API se quiser copiar.")
                else:
                    try:
                        subprocess.run([clipboard], input=command_text, text=True, check=True)
                        print("Comando copiado!")
                    except (OSError, subprocess.CalledProcessError) as exc:
                        print(f"Falha ao copiar: {exc}")
                pause()
                continue
            return run_llama_process(command)
    return run_server_hud(model, system_prompt, applied, "html" if mode == 1 else "og")

def create_modelfile_flow() -> None:
    path = browse_modelfile()
    if path is None:
        return
    handle_modelfile(path)


def find_update_installers() -> list[Path]:
    """Procura pacotes do LLMHUD em /storage sem seguir links simbólicos."""
    roots = [Path("/storage")]
    if not roots[0].is_dir():
        roots = [Path("/sdcard")]
    found: dict[str, Path] = {}
    for root in roots:
        if not root.is_dir():
            continue
        root_depth = len(root.parts)
        for current, dirs, files in os.walk(root, topdown=True, followlinks=False):
            current_path = Path(current)
            depth = len(current_path.parts) - root_depth
            if depth >= 12:
                dirs[:] = []
            else:
                dirs[:] = [d for d in dirs if not d.startswith(".")]
                if current_path.name == "Android":
                    dirs[:] = [d for d in dirs if d not in {"data", "obb"}]
            for filename in files:
                low = filename.casefold()
                if low.endswith(".sh") and (low.startswith("llmhud-install") or low.startswith("llmhud-update")):
                    candidate = current_path / filename
                    if candidate.is_file() and os.access(candidate, os.R_OK):
                        try:
                            found[str(candidate.resolve())] = candidate.resolve()
                        except OSError:
                            continue
    return sorted(found.values(), key=lambda p: p.stat().st_mtime if p.exists() else 0, reverse=True)


def update_self() -> int:
    clear_screen()
    print(f"{BOLD}{CYAN}LLMHUD • Atualizador{RESET}")
    print("Procurando instaladores em /storage/...\n")
    candidates = find_update_installers()
    if not candidates:
        print(f"{YELLOW}Não encontrei llmhud-install*.sh nem llmhud-update*.sh.{RESET}")
        print("Baixe o instalador atualizado para a pasta Download e execute 'llm upd' novamente.")
        print("Caso ainda não tenha dado permissão, execute: termux-setup-storage")
        pause()
        return 1
    labels = []
    for path in candidates:
        try:
            stamp = time.strftime("%d/%m/%Y %H:%M", time.localtime(path.stat().st_mtime))
        except OSError:
            stamp = "data desconhecida"
        labels.append(f"{path.name} • {stamp} • {path.parent}")
    labels.append("Cancelar")
    choice = menu("Instaladores encontrados", labels, "Escolha o pacote que deseja usar para atualizar o LLMHUD.")
    if choice is None or choice == len(candidates):
        return 0
    installer = candidates[choice]
    confirm = menu("Confirmar atualização?", [f"Executar {installer.name}", "Cancelar"], str(installer))
    if confirm != 0:
        return 0
    print(f"\n{GREEN}Executando instalador selecionado...{RESET}\n")
    try:
        result = subprocess.run(["sh", str(installer)], check=False)
        return result.returncode
    except KeyboardInterrupt:
        print("\nAtualização interrompida.")
        return 130
    except OSError as exc:
        print(f"{RED}Não foi possível executar o instalador: {exc}{RESET}")
        pause()
        return 1


def main() -> int:
    if len(sys.argv) > 1 and sys.argv[1] in {"upd", "update", "updater"}:
        return update_self()
    while True:
        choice = menu("LLMHUD • Painel principal", [
            "Iniciar llama.cpp",
            "Navegar pelos .modelfile (usar como prompt ou criar modelo)",
            "Modelfiles salvos",
            "Configurações",
            "Sair",
        ], "↑/↓ navega • Enter seleciona • Ctrl+C sai")
        if choice is None or choice == 4:
            return 0
        if choice == 0:
            result = launch_llama()
            if result != 0:
                return result
        elif choice == 1:
            create_modelfile_flow()
        elif choice == 2:
            saved_modelfiles_menu()
        elif choice == 3:
            settings_menu()


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        print("\nLLMHUD encerrado.")
        raise SystemExit(130)

__LLMHUD_PYTHON__

cat > "$BIN_DIR/llmhud" <<'__LLMHUD_COMMAND__'
#!/system/bin/sh
# LLMHUD_COMMAND
set -eu
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
PYTHON="$PREFIX/bin/python"
APP="$PREFIX/share/llmhud/llmhud.py"
case "${1:-}" in
  init)
    shift
    exec "$PYTHON" "$APP" "$@"
    ;;
  upd|update)
    exec "$PYTHON" "$APP" updater
    ;;
  help|-h|--help|"")
    echo "LLMHUD • painel interativo para llama.cpp e Modelfiles"
    echo "Uso: llmhud init     Abre o painel"
    echo "     llmhud update   Procura um instalador em /storage e atualiza"
    echo "     llmhud version  Mostra a versão"
    ;;
  version|-v|--version)
    echo "LLMHUD 1.5.0"
    ;;
  *)
    echo "Comando desconhecido: $1" >&2
    echo "Use: llmhud init" >&2
    exit 2
    ;;
esac
__LLMHUD_COMMAND__
chmod 755 "$BIN_DIR/llmhud"
chmod 644 "$APP_DIR/llmhud.py"

# Cria `llm upd` sem sobrescrever um comando `llm` que já pertença a outro app.
if [ ! -e "$BIN_DIR/llm" ] || grep -q 'LLMHUD_UPDATER' "$BIN_DIR/llm" 2>/dev/null; then
  cat > "$BIN_DIR/llm" <<'__LLMHUD_UPDATER__'
#!/system/bin/sh
# LLMHUD_UPDATER
set -eu
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
PYTHON="$PREFIX/bin/python"
APP="$PREFIX/share/llmhud/llmhud.py"
case "${1:-}" in
  init)
    shift
    exec "$PYTHON" "$APP" "$@"
    ;;
  upd|update)
    exec "$PYTHON" "$APP" updater
    ;;
  help|-h|--help|"")
    echo "Uso: llm init    Abre o painel LLMHUD"
    echo "     llm upd     Procura o instalador do LLMHUD em /storage e atualiza"
    ;;
  *)
    echo "Comando desconhecido: $1" >&2
    echo "Use: llm init ou llm upd" >&2
    exit 2
    ;;
esac
__LLMHUD_UPDATER__
  chmod 755 "$BIN_DIR/llm"
  echo "Comando de atualização instalado: llm upd"
else
  echo "Aviso: já existe um comando 'llm' de outro aplicativo; não o sobrescrevi."
  echo "Use 'llmhud update' para atualizar o LLMHUD."
fi

printf '\nLLMHUD 1.5.0 instalado/atualizado com sucesso!\n'
printf 'Abra o painel com: llmhud init (ou llm init, se o alias estiver disponível)\n'
printf 'Atualize com: llm upd (ou llmhud update)\n'
printf 'O atualizador procura llmhud-install*.sh/llmhud-update*.sh em /storage.\n'
