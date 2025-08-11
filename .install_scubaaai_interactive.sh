#!/usr/bin/env bash
# ==============================================================
# SCUBA AI – Interactive Full Installation (fresh Ubuntu VPS)
# - Prompts for domain, email, and API keys
# - Installs Python, Nginx, Certbot, FastAPI app (Uvicorn)
# - HTTPS w/ automatic HTTP->HTTPS redirect
# - Groq + Google CSE; optional local Hermes (GGUF)
# ==============================================================

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# -------- Interactive prompts --------
echo "=== SCUBA AI interactive installer ==="
read -rp "Domain (e.g. scubaaai.info): " DOMAIN
read -rp "Admin email for Let's Encrypt: " EMAIL

echo "Groq API key (paste, will be hidden):"
read -rs GROQ_API_KEY; echo
echo "Google CSE API key (paste, hidden):"
read -rs GOOGLE_API_KEY; echo
read -rp "Google CSE CX (e.g. a15eaf4f5a58941ad): " GOOGLE_CSE_ID

read -rp "Enable local Hermes GGUF? (y/N): " USE_LOCAL
USE_LOCAL=${USE_LOCAL:-N}
HERMES_GGUF_PATH=""
if [[ "$USE_LOCAL" =~ ^[Yy]$ ]]; then
  read -rp "Absolute path to .gguf (e.g. /var/www/scubaaai/Hermes-2-*.gguf): " HERMES_GGUF_PATH
  echo "Hugging Face token (optional; leave blank if not needed):"
  read -rs HF_TOKEN; echo
else
  HF_TOKEN=""
fi

# -------- Config defaults --------
PYVER="3.10"
APP_USER="scubaaai"
APP_DIR="/var/www/scubaaai"
ENV_FILE="/etc/scubaaai.env"
HOST="127.0.0.1"
PORT="8000"

# -------- OS info --------
if ! command -v lsb_release >/dev/null 2>&1; then apt-get update -y; apt-get install -y lsb-release; fi
echo "[INFO] OS: $(lsb_release -sd || true)"
IP=$(curl -fsSL https://ipv4.icanhazip.com || hostname -I | awk '{print $1}')
echo "[INFO] Public IP: ${IP:-unknown}"
echo "[INFO] Make sure your domain's A record points to this IP before continuing."
sleep 1

# -------- Packages --------
apt-get update -y
apt-get install -y software-properties-common curl git build-essential cmake python3-dev python3-venv \
                   nginx snapd pkg-config libssl-dev

if ! command -v python${PYVER} >/dev/null 2>&1; then
  add-apt-repository -y ppa:deadsnakes/ppa
  apt-get update -y
  apt-get install -y python${PYVER} python${PYVER}-venv python${PYVER}-dev
fi
ln -sf /usr/bin/python${PYVER} /usr/local/bin/python3

# -------- App user & folders --------
id -u "$APP_USER" >/dev/null 2>&1 || adduser --system --group --home "$APP_DIR" "$APP_USER"
mkdir -p "$APP_DIR"
chown -R "$APP_USER:$APP_USER" "$APP_DIR"

# -------- Python venv & deps --------
sudo -u "$APP_USER" python3 -m venv "$APP_DIR/venv"
sudo -u "$APP_USER" bash -lc "$APP_DIR/venv/bin/pip install --upgrade pip wheel setuptools"
sudo -u "$APP_USER" bash -lc "$APP_DIR/venv/bin/pip install fastapi uvicorn[standard] requests google-api-python-client python-dotenv"
# Optional local model deps (harmless if unused)
sudo -u "$APP_USER" bash -lc "$APP_DIR/venv/bin/pip install llama-cpp-python huggingface_hub"

# -------- Environment file --------
cat > "$ENV_FILE" <<ENV
# === SCUBA AI runtime env ===
GROQ_API_KEY=$GROQ_API_KEY
GOOGLE_API_KEY=$GOOGLE_API_KEY
GOOGLE_CSE_ID=$GOOGLE_CSE_ID
# Optional local model (GGUF) and HF token
HERMES_GGUF_PATH=$HERMES_GGUF_PATH
HF_TOKEN=$HF_TOKEN
# Groq models
GROQ_MODEL_PRIMARY=llama-3.3-70b-versatile
GROQ_MODEL_FALLBACK=llama-3.1-8b-instant
# Bind
HOST=$HOST
PORT=$PORT
ENV
chmod 640 "$ENV_FILE"
chown root:"$APP_USER" "$ENV_FILE"

# -------- policy_compiler.py --------
cat > "$APP_DIR/policy_compiler.py" <<'PY'
import os, requests
from typing import List, Dict, Optional
from googleapiclient.discovery import build

# -----------------------------
# Optional local model (Hermes via llama.cpp)
# -----------------------------
llm = None
HERMES_PATH = os.environ.get("HERMES_GGUF_PATH", "").strip()
try:
    if HERMES_PATH:
        from llama_cpp import Llama
        llm = Llama(model_path=HERMES_PATH, n_ctx=8192, n_threads=2, verbose=False, chat_format="mistral-instruct")
        print("[DEBUG] ✓ LOCAL MODEL LOADED")
    else:
        print("[DEBUG] LOCAL MODEL DISABLED (Groq-only)")
except Exception as e:
    print(f"[DEBUG] Local model failed, using Groq only: {str(e)[:180]}")
    llm = None

# -----------------------------
# Groq API
# -----------------------------
API_URL = "https://api.groq.com/openai/v1/chat/completions"
API_KEY = os.environ.get("GROQ_API_KEY", "")
MODEL_LLAMA = os.environ.get("GROQ_MODEL_PRIMARY", "llama-3.3-70b-versatile")
MODEL_MISTRAL = os.environ.get("GROQ_MODEL_FALLBACK", "llama-3.1-8b-instant")

# -----------------------------
# Google CSE
# -----------------------------
GOOGLE_API_KEY = os.environ.get("GOOGLE_API_KEY", "")
GOOGLE_CSE_ID  = os.environ.get("GOOGLE_CSE_ID", "")

# -----------------------------
# Behaviour / Prompting
# -----------------------------
GENIUS_DIRECTIVE = (
    "Provide expert, structured answers. "
    "If the user specifies a format, count, order, or separators, obey them exactly. "
    "Keep responses concise unless detail is explicitly requested. "
    "No boilerplate disclaimers; answer the task directly."
)

# -----------------------------
# Google Search Agent
# -----------------------------
class GoogleSearchAgent:
    def __init__(self):
        try:
            self.service = build("customsearch","v1", developerKey=GOOGLE_API_KEY, cache_discovery=False)
            self.available = True
            print("[DEBUG] ✓ GOOGLE SEARCH INITIALISED")
        except Exception as e:
            self.available = False
            print(f"[DEBUG] Google Search failed: {e}")

    def needs_search(self, q: str) -> bool:
        keys = [
            "latest","today","current","recent","news","price","weather","stock","breaking",
            "playlist","youtube music","youtubemusic","tracklist","songs","tracks"
        ]
        t = (q or "").lower()
        return any(k in t for k in keys)

    def search_web(self, q: str, num_results: int = 8) -> Optional[List[Dict[str, str]]]:
        if not self.available: return None
        try:
            clean_query = (q or "").replace('"','').replace("'","").strip()
            if not clean_query: return None
            res = self.service.cse().list(q=clean_query, cx=GOOGLE_CSE_ID, num=max(1, min(10, num_results))).execute()
            items = res.get("items", []) or []
            return [{"title": i.get('title',''), "snippet": i.get('snippet',''), "link": i.get('link','')} for i in items]
        except Exception as e:
            print(f"[DEBUG] Search error: {e}")
            return None

    def format_results(self, results: List[Dict[str,str]]) -> str:
        if not results: return ""
        s = "🔎 REAL SEARCH RESULTS\n"
        for i, r in enumerate(results, 1):
            s += f"{i}. {r.get('title','')}\n   {r.get('snippet','')}\n   Source: {r.get('link','')}\n"
        return s

google_search = GoogleSearchAgent()

# -----------------------------
# Model callers
# -----------------------------
def extract_openai_content(resp_json: dict) -> str:
    try:
        return resp_json.get("choices", [{}])[0].get("message", {}).get("content", "") or ""
    except Exception:
        return ""

def call_groq_model(prompt: str, model: str, context: Optional[str] = None, sys_prompt_override: Optional[str] = None) -> str:
    sys_prompt = sys_prompt_override if sys_prompt_override is not None else ""
    if context:
        sys_prompt += f"\n\n{context}"
    body = {
        "model": model,
        "messages": [
            {"role": "system", "content": sys_prompt},
            {"role": "user", "content": prompt}
        ],
        "temperature": 0.6,
        "max_completion_tokens": 4096
    }
    headers = {"Authorization": f"Bearer {API_KEY}", "Content-Type": "application/json"}
    try:
        r = requests.post(API_URL, headers=headers, json=body, timeout=45)
        if r.status_code == 200:
            return extract_openai_content(r.json())
        print(f"[GROQ ERROR] {r.status_code} {r.text[:200]}")
    except Exception as e:
        print(f"[GROQ EXCEPTION] {str(e)[:180]}")
    return ""

def call_hermes_model(prompt: str, context: Optional[str] = None, sys_prompt_override: Optional[str] = None) -> str:
    if not llm: return ""
    sys_prompt = sys_prompt_override if sys_prompt_override is not None else ""
    if context:
        sys_prompt += f"\n\n{context}"
    try:
        response = llm.create_chat_completion(
            messages=[{"role":"system","content":sys_prompt},{"role":"user","content":prompt}],