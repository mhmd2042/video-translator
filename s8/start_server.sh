#!/data/data/com.termux/files/usr/bin/bash
export PATH=/data/data/com.termux/files/usr/bin:$PATH
cd /data/data/com.termux/files/home || exit 1
termux-wake-lock
pkill -f 's8_server[.]py' 2>/dev/null
pkill -f 'watchdog[.]sh' 2>/dev/null
sleep 1
nohup python3 s8_server.py >> server.log 2>&1 < /dev/null &
nohup ./watchdog.sh >> watchdog.log 2>&1 < /dev/null &
nohup python3 control_server.py >> control.log 2>&1 < /dev/null &
disown -a 2>/dev/null || true
echo started
