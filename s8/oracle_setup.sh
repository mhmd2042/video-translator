#!/bin/bash
# Oracle Cloud Free Tier setup for Video Translator Server
# Ubuntu 22.04 ARM (Ampere A1)
set -e

echo "=== 1. System updates ==="
sudo apt-get update -y
sudo apt-get upgrade -y

echo "=== 2. Install Python 3.12 + pip ==="
sudo apt-get install -y python3.12 python3.12-venv python3-pip
sudo update-alternatives --install /usr/bin/python3 python3 /usr/bin/python3.12 1

echo "=== 3. Install ffmpeg ==="
sudo apt-get install -y ffmpeg

echo "=== 4. Install tesseract + Arabic language ==="
sudo apt-get install -y tesseract-ocr tesseract-ocr-ara tesseract-ocr-eng
sudo apt-get install -y libtesseract-dev libleptonica-dev

echo "=== 5. Install fonts ==="
sudo apt-get install -y fonts-noto-cjk fonts-noto-core

echo "=== 6. Create project directory ==="
mkdir -p ~/translator/data/{uploads,outputs,doc_inputs,doc_outputs,raw_en}
cd ~/translator

echo "=== 7. Create Python venv + install packages ==="
python3.12 -m venv venv
source venv/bin/activate

# Core
pip install --upgrade pip

# Translation backends
pip install argostranslate
pip install deep-translator
pip install requests beautifulsoup4

# Manga/doc OCR
pip install Pillow

echo "=== 8. Install NLLB offline ==="
pip install ctranslate2 transformers sentencepiece protobuf

echo "=== 9. Download NLLB-200 model (600M params, ~1.2GB) ==="
python3 -c "
import ctranslate2
import sentencepiece as spm
print('NLLB dependencies OK')
"

echo "=== 10. Create systemd service ==="
sudo tee /etc/systemd/system/translator.service > /dev/null << 'EOF'
[Unit]
Description=Video Translator Server
After=network.target

[Service]
Type=simple
User=$USER
WorkingDirectory=/home/$USER/translator
ExecStart=/home/$USER/translator/venv/bin/python s8_server.py
Restart=always
RestartSec=5
Environment=PORT=8001
Environment=DATA_DIR=/home/$USER/translator/data
Environment=AUTH_TOKEN=changeme_set_before_cloud_deploy

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable translator
sudo systemctl start translator

echo "=== 11. Open firewall ==="
sudo ufw allow 8001/tcp || true
sudo ufw allow 22/tcp || true

echo "=== DONE ==="
echo "Server IP: $(curl -s ifconfig.me)"
echo "Test: curl http://$(curl -s ifconfig.me):8001/health"
