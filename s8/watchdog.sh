#!/data/data/com.termux/files/usr/bin/bash
export PATH=/data/data/com.termux/files/usr/bin:$PATH
cd /data/data/com.termux/files/home || exit 1
while true; do
  if ! pgrep -f "python3 s8_server.py" > /dev/null; then
    echo "[watchdog $(date +%H:%M:%S)] process dead, restarting" >> watchdog.log
    nohup python3 s8_server.py >> server.log 2>&1 < /dev/null &
    sleep 2
  fi
  sleep 15
done
