#!/data/data/com.termux/files/usr/bin/bash
# Tunnel control for the S8 translation server (Cloudflare quick tunnel).
# Usage: tunnel.sh start|stop|restart
export PATH=/data/data/com.termux/files/usr/bin:$PATH
export HOME=/data/data/com.termux/files/home
cd "$HOME" || exit 1

LOG="$HOME/tunnel.log"
URL_FILE="$HOME/tunnel.url"

stop() {
    pkill -x cloudflared 2>/dev/null
    rm -f "$URL_FILE"
    echo "tunnel stopped"
}

start() {
    pkill -x cloudflared 2>/dev/null
    sleep 1
    setsid nohup cloudflared tunnel --url http://127.0.0.1:8001 > "$LOG" 2>&1 < /dev/null &
    echo "tunnel starting..."
}

case "$1" in
    stop)   stop ;;
    restart) start ;;
    *)      start ;;
esac
