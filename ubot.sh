#!/usr/bin/env bash
set -euo pipefail

# ===== Config =====
APP_DIR="$HOME/ubot"
VENV_DIR="$APP_DIR/.venv"
SERVICE_NAME="ubot"
PY_FILE="$APP_DIR/ubot.py"
GROUPS_FILE="$APP_DIR/groups.json"
AUTO_FILE="$APP_DIR/autobc.json"
BLACKLIST_FILE="$APP_DIR/blacklist.json"
# ==================

info(){ echo -e "\033[1;32m[INFO]\033[0m $*"; }
warn(){ echo -e "\033[1;33m[WARN]\033[0m $*"; }
err(){  echo -e "\033[1;31m[ERR]\033[0m  $*"; }

need_cmd() { command -v "$1" >/dev/null 2>&1; }

if ! need_cmd sudo; then
  err "sudo tidak ditemukan. Install dulu sudo atau jalankan sebagai root."
  exit 1
fi

info "Update & install dependency (python3, venv, pip)..."
sudo apt update -y
sudo apt install -y python3 python3-venv python3-pip

# Optional swap helper (1GB recommended)
if [[ "$(free -m | awk '/Mem:/ {print $2}')" -le 1100 ]]; then
  warn "RAM terdeteksi ~1GB atau kurang. Disarankan aktifkan swap."
  if [[ ! -f /swapfile ]]; then
    read -r -p "Buat swap 1GB sekarang? (y/n): " SWAP_ANS
    if [[ "${SWAP_ANS,,}" == "y" ]]; then
      info "Membuat swap 1GB..."
      sudo fallocate -l 1G /swapfile || sudo dd if=/dev/zero of=/swapfile bs=1M count=1024
      sudo chmod 600 /swapfile
      sudo mkswap /swapfile
      sudo swapon /swapfile
      if ! grep -q "^/swapfile" /etc/fstab; then
        echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
      fi
      info "Swap aktif. Cek:"
      free -h
    else
      warn "Skip swap."
    fi
  else
    info "Swapfile sudah ada. Cek:"
    free -h
  fi
fi

info "Membuat folder project di: $APP_DIR"
mkdir -p "$APP_DIR"
cd "$APP_DIR"

info "Membuat virtualenv..."
python3 -m venv "$VENV_DIR"

info "Install library Pyrogram + requests..."
"$VENV_DIR/bin/pip" install -U pip
"$VENV_DIR/bin/pip" install pyrogram tgcrypto requests

# Ask API credentials
echo
read -r -p "Masukkan API_ID (angka): " API_ID
read -r -p "Masukkan API_HASH: " API_HASH

if [[ -z "${API_ID}" || -z "${API_HASH}" ]]; then
  err "API_ID / API_HASH kosong."
  exit 1
fi

echo
read -r -p "Masukkan BOT_LOG_TOKEN (token bot perantara): " BOT_LOG_TOKEN
read -r -p "Masukkan BOT_LOG_CHAT_ID (angka, contoh 123 atau -100xxx): " BOT_LOG_CHAT_ID

if [[ -z "${BOT_LOG_TOKEN}" || -z "${BOT_LOG_CHAT_ID}" ]]; then
  err "BOT_LOG_TOKEN / BOT_LOG_CHAT_ID kosong."
  exit 1
fi

info "Menulis ubot.py..."
cat > "$PY_FILE" <<'PY'
import json, asyncio, time
import requests
from pyrogram import Client, filters, idle
from pyrogram.errors import FloodWait

# ====== DIINJECT OLEH INSTALLER ======
API_ID = __API_ID__
API_HASH = "__API_HASH__"
BOT_LOG_TOKEN = "__BOT_LOG_TOKEN__"
BOT_LOG_CHAT_ID = __BOT_LOG_CHAT_ID__
# ====================================

GROUPS_FILE = "groups.json"
AUTO_FILE = "autobc.json"
BLACKLIST_FILE = "blacklist.json"

def send_bot_log(text: str):
    try:
        url = f"https://api.telegram.org/bot{BOT_LOG_TOKEN}/sendMessage"
        requests.post(
            url,
            json={
                "chat_id": BOT_LOG_CHAT_ID,
                "text": text,
                "parse_mode": "Markdown"
            },
            timeout=10
        )
    except Exception:
        pass

def load_groups() -> set[int]:
    try:
        with open(GROUPS_FILE, "r", encoding="utf-8") as f:
            return set(json.load(f))
    except Exception:
        return set()

def save_groups(groups_set: set[int]) -> None:
    with open(GROUPS_FILE, "w", encoding="utf-8") as f:
        json.dump(sorted(list(groups_set)), f, ensure_ascii=False, indent=2)

def load_blacklist() -> set[int]:
    try:
        with open(BLACKLIST_FILE, "r", encoding="utf-8") as f:
            return set(json.load(f))
    except Exception:
        return set()

def save_blacklist(bl_set: set[int]) -> None:
    with open(BLACKLIST_FILE, "w", encoding="utf-8") as f:
        json.dump(sorted(list(bl_set)), f, ensure_ascii=False, indent=2)

def load_auto() -> dict:
    try:
        with open(AUTO_FILE, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {"enabled": False, "interval_sec": 21600, "delay_sec": 2, "text": "", "last_run": 0}

def save_auto(cfg: dict) -> None:
    with open(AUTO_FILE, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)

app = Client("ubot_session", api_id=API_ID, api_hash=API_HASH)

async def broadcast_once(text: str, delay_sec: float) -> tuple[int, int]:
    whitelist = load_groups()
    blacklist = load_blacklist()
    targets = sorted(list(whitelist - blacklist))

    sent, failed = 0, 0
    for gid in targets:
        try:
            await app.send_message(gid, text)
            sent += 1
        except FloodWait as e:
            await asyncio.sleep(int(e.value) + 1)
            try:
                await app.send_message(gid, text)
                sent += 1
            except Exception:
                failed += 1
        except Exception:
            failed += 1

        await asyncio.sleep(delay_sec)

    return sent, failed

async def worker():
    while True:
        cfg = load_auto()
        if not cfg.get("enabled"):
            await asyncio.sleep(2)
            continue

        now = time.time()
        interval = int(cfg.get("interval_sec", 21600))
        last_run = float(cfg.get("last_run", 0))

        if now - last_run < interval:
            await asyncio.sleep(2)
            continue

        groups = load_groups()
        bl = load_blacklist()
        targets_count = len(groups - bl)

        text = (cfg.get("text") or "").strip()
        delay = float(cfg.get("delay_sec", 2))

        if targets_count <= 0 or not text:
            cfg["enabled"] = False
            save_auto(cfg)
            await asyncio.sleep(2)
            continue

        sent, failed = await broadcast_once(text, delay)

        cfg["last_run"] = time.time()
        save_auto(cfg)

        send_bot_log(
            f"📤 *Broadcast selesai*\n"
            f"✅ Berhasil: `{sent}`\n"
            f"❌ Gagal: `{failed}`\n"
            f"👥 Target (wl-bl): `{targets_count}`\n"
            f"⛔ Blacklist: `{len(bl)}`\n"
            f"⏱ Interval: `{interval/3600:g} jam` | Delay: `{delay:g} detik/grup`"
        )

        try:
            await app.send_message(
                "me",
                f"✅ AutoBC selesai\nTerkirim: {sent}\nGagal: {failed}\n"
                f"Target: {targets_count} | Blacklist: {len(bl)}\n"
                f"Interval: {interval/3600:g} jam | Delay: {delay:g} detik/grup"
            )
        except Exception:
            pass

        await asyncio.sleep(2)

# ===== Commands =====

@app.on_message(filters.me & filters.command("id", prefixes="."))
async def cmd_id(_, msg):
    await msg.reply(f"🆔 Chat ID: `{msg.chat.id}`")

@app.on_message(filters.me & filters.command("addgc", prefixes="."))
async def cmd_addgc(_, msg):
    parts = msg.text.split(maxsplit=1)
    if len(parts) < 2:
        return await msg.reply("Pakai: `.addgc -100xxxxxxxxxx`")
    try:
        gid = int(parts[1].strip())
    except Exception:
        return await msg.reply("ID harus angka. Contoh: `-1001234567890`")

    groups = load_groups()
    groups.add(gid)
    save_groups(groups)
    await msg.reply(f"✅ Ditambah whitelist: `{gid}`\nTotal whitelist: {len(groups)}")

@app.on_message(filters.me & filters.command("rmgc", prefixes="."))
async def cmd_rmgc(_, msg):
    parts = msg.text.split(maxsplit=1)
    if len(parts) < 2:
        return await msg.reply("Pakai: `.rmgc -100xxxxxxxxxx`")
    try:
        gid = int(parts[1].strip())
    except Exception:
        return await msg.reply("ID harus angka. Contoh: `-1001234567890`")

    groups = load_groups()
    if gid in groups:
        groups.remove(gid)
        save_groups(groups)
        return await msg.reply(f"🗑️ Dihapus dari whitelist: `{gid}`\nTotal whitelist: {len(groups)}")
    await msg.reply("ID itu belum ada di whitelist.")

@app.on_message(filters.me & filters.command("listgc", prefixes="."))
async def cmd_listgc(_, msg):
    groups = sorted(list(load_groups()))
    if not groups:
        return await msg.reply("Whitelist kosong. Tambah pakai `.addgc <id>`")
    await msg.reply("📌 Whitelist grup:\n" + "\n".join([f"- `{g}`" for g in groups]))

# ---- Blacklist commands ----

@app.on_message(filters.me & filters.command("bladd", prefixes="."))
async def cmd_bladd(_, msg):
    parts = msg.text.split(maxsplit=1)
    if len(parts) < 2:
        return await msg.reply("Pakai: `.bladd -100xxxxxxxxxx`")
    try:
        gid = int(parts[1].strip())
    except Exception:
        return await msg.reply("ID harus angka. Contoh: `-1001234567890`")

    bl = load_blacklist()
    bl.add(gid)
    save_blacklist(bl)
    await msg.reply(f"⛔ Ditambah blacklist: `{gid}`\nTotal blacklist: {len(bl)}")

@app.on_message(filters.me & filters.command("blrm", prefixes="."))
async def cmd_blrm(_, msg):
    parts = msg.text.split(maxsplit=1)
    if len(parts) < 2:
        return await msg.reply("Pakai: `.blrm -100xxxxxxxxxx`")
    try:
        gid = int(parts[1].strip())
    except Exception:
        return await msg.reply("ID harus angka. Contoh: `-1001234567890`")

    bl = load_blacklist()
    if gid in bl:
        bl.remove(gid)
        save_blacklist(bl)
        return await msg.reply(f"✅ Dihapus dari blacklist: `{gid}`\nTotal blacklist: {len(bl)}")
    await msg.reply("ID itu tidak ada di blacklist.")

@app.on_message(filters.me & filters.command("bllist", prefixes="."))
async def cmd_bllist(_, msg):
    bl = sorted(list(load_blacklist()))
    if not bl:
        return await msg.reply("Blacklist kosong.")
    await msg.reply("⛔ Blacklist:\n" + "\n".join([f"- `{g}`" for g in bl]))

# ---- AutoBC ----

@app.on_message(filters.me & filters.command("autobc", prefixes="."))
async def cmd_autobc(_, msg):
    parts = msg.text.split(maxsplit=4)

    if len(parts) >= 2 and parts[1].lower() == "status":
        cfg = load_auto()
        interval_h = cfg.get("interval_sec", 0) / 3600
        delay = cfg.get("delay_sec", 0)
        enabled = cfg.get("enabled", False)
        last_run = int(cfg.get("last_run", 0))
        wl = len(load_groups())
        bl = len(load_blacklist())
        return await msg.reply(
            f"📡 AutoBC: {'ON' if enabled else 'OFF'}\n"
            f"Interval: {interval_h:g} jam\n"
            f"Delay/grup: {delay:g} detik\n"
            f"Whitelist: {wl} | Blacklist: {bl} | Target: {wl - bl}\n"
            f"Last run (epoch): {last_run}"
        )

    if len(parts) >= 2 and parts[1].lower() == "off":
        cfg = load_auto()
        cfg["enabled"] = False
        save_auto(cfg)
        return await msg.reply("🛑 AutoBC dimatikan.")

    if len(parts) < 5 or parts[1].lower() != "on":
        return await msg.reply(
            "Pakai:\n"
            "`.autobc on <jam> <delay_detik> <pesan>`\n"
            "`.autobc off`\n"
            "`.autobc status`\n\n"
            "Contoh: `.autobc on 6 2.5 Halo semua...`"
        )

    try:
        hours = float(parts[2])
        delay_sec = float(parts[3])
    except Exception:
        return await msg.reply("Jam & delay harus angka. Contoh: `.autobc on 6 2.5 Halo...`")

    text = parts[4].strip()
    if hours < 0.5:
        return await msg.reply("Biar aman, minimal interval 0.5 jam (30 menit).")
    if delay_sec < 1:
        return await msg.reply("Biar aman, delay antar grup minimal 1 detik.")
    if not text:
        return await msg.reply("Pesan gak boleh kosong.")

    cfg = load_auto()
    cfg.update({
        "enabled": True,
        "interval_sec": int(hours * 3600),
        "delay_sec": delay_sec,
        "text": text,
    })
    save_auto(cfg)
    await msg.reply(f"✅ AutoBC ON\nInterval: {hours:g} jam\nDelay: {delay_sec:g} detik/grup")

async def main():
    await app.start()
    app.loop.create_task(worker())
    await idle()

if __name__ == "__main__":
    app.run(main)
PY

# Inject credentials safely
sed -i "s/__API_ID__/${API_ID}/g" "$PY_FILE"
sed -i "s/__API_HASH__/${API_HASH}/g" "$PY_FILE"
sed -i "s/__BOT_LOG_TOKEN__/${BOT_LOG_TOKEN}/g" "$PY_FILE"
sed -i "s/__BOT_LOG_CHAT_ID__/${BOT_LOG_CHAT_ID}/g" "$PY_FILE"

# Create default json files if not exist
[[ -f "$GROUPS_FILE" ]] || echo "[]" > "$GROUPS_FILE"
[[ -f "$BLACKLIST_FILE" ]] || echo "[]" > "$BLACKLIST_FILE"
if [[ ! -f "$AUTO_FILE" ]]; then
  cat > "$AUTO_FILE" <<'JSON'
{
  "enabled": false,
  "interval_sec": 21600,
  "delay_sec": 2,
  "text": "",
  "last_run": 0
}
JSON
fi

info "Membuat systemd service..."
USER_NAME="$(id -un)"
SERVICE_PATH="/etc/systemd/system/${SERVICE_NAME}.service"

sudo tee "$SERVICE_PATH" >/dev/null <<SERVICE
[Unit]
Description=Telegram Ubot (Pyrogram)
After=network.target

[Service]
User=${USER_NAME}
WorkingDirectory=${APP_DIR}
ExecStart=${VENV_DIR}/bin/python3 ${PY_FILE}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
SERVICE

sudo systemctl daemon-reload
sudo systemctl enable "${SERVICE_NAME}.service"

echo
info "Install selesai ✅"
echo "Langkah berikutnya (WAJIB): login session pertama kali."
echo "1) Stop service dulu:"
echo "   sudo systemctl stop ${SERVICE_NAME}.service"
echo "2) Jalankan manual biar bisa input OTP:"
echo "   cd ${APP_DIR} && ${VENV_DIR}/bin/python3 ubot.py"
echo "3) Setelah login sukses, start service:"
echo "   sudo systemctl start ${SERVICE_NAME}.service"
echo
echo "Perintah di Telegram:"
echo "  .id              -> lihat Chat ID"
echo "  .addgc <id>      -> whitelist grup"
echo "  .listgc          -> list whitelist"
echo "  .bladd <id>      -> tambah blacklist"
echo "  .blrm <id>       -> hapus blacklist"
echo "  .bllist          -> list blacklist"
echo "  .autobc on <jam> <delay_detik> <pesan>"
echo "  .autobc off"
echo "  .autobc status"
