#!/data/data/com.termux/files/usr/bin/sh
export PATH=/data/data/com.termux/files/usr/bin:$PATH
cd /data/data/com.termux/files/home || exit 1
pkill -f control_server.py 2>/dev/null
sleep 1
nohup python3 control_server.py >> control.log 2>&1 < /dev/null &
disown -a 2>/dev/null || true
echo control-started
