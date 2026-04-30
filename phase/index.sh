#!/bin/bash
echo "🚀 Starting setup for ph command"

BASE_URL="https://raw.githubusercontent.com/KYLabKR/setup/main"
curl -fsSL "$BASE_URL/phase/ph.zsh" -o /tmp/ph.zsh
mv /tmp/ph.zsh ~/.local/bin/ph
chmod +x ~/.local/bin/ph

echo "✅ ph command setup complete. You can now use 'ph' in your terminal."
 
