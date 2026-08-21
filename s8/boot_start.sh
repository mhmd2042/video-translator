#!/data/data/com.termux/files/usr/bin/bash
# Auto-start translation server + watchdog + control panel + tunnel at boot.
# Runs from Termux:Boot (~/.termux/boot/). Uses setsid so processes survive
# when Termux:Boot exits after boot.
B=/data/data/com.termux/files/home/boot.log
echo "[boot $(date '+%H:%M:%S')] script started" >> "$B"
sleep 8
export PATH=/data/data/com.termux/files/usr/bin:$PATH
cd /data/data/com.termux/files/home || exit 1
echo "[boot $(date '+%H:%M:%S')] starting services" >> "$B"
pkill -f 's8_server[.]py' 2>/dev/null
pkill -f 'watchdog[.]sh' 2>/dev/null
pkill -f 'control_server[.]py' 2>/dev/null
pkill -x cloudflared 2>/dev/null
sleep 1
setsid nohup python3 s8_server.py >> server.log 2>&1 < /dev/null &
setsid nohup ./watchdog.sh >> watchdog.log 2>&1 < /dev/null &
setsid nohup python3 control_server.py >> control.log 2>&1 < /dev/null &
setsid nohup bash tunnel.sh start >> boot.log 2>&1 < /dev/null &
echo "[boot $(date '+%H:%M:%S')] launched pids: $(pgrep -f 's8_server[.]py' | tr '\n' ' ')" >> "$B"
exit 0
