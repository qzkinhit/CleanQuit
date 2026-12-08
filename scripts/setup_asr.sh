#!/usr/bin/env bash
set -euo pipefail

# One-click offline ASR model installer for CleanQuit
# Installs sherpa-onnx + SenseVoiceSmall (int8) + Silero VAD into:
#   ~/Library/Application Support/CleanQuit/asr/
# Zero resident RAM when idle; invoked on-demand only after interview recording stops.

ASR_DIR="$HOME/Library/Application Support/CleanQuit/asr"
mkdir -p "$ASR_DIR"
cd "$ASR_DIR"

ARCH="$(uname -m)"
if [[ "$ARCH" == "arm64" ]]; then
    SHERPA_ARCHIVE="sherpa-onnx-v2.0.3-osx-arm64-shared-no-tts"
else
    SHERPA_ARCHIVE="sherpa-onnx-v2.0.3-osx-universal2-shared-no-tts"
fi

SHERPA_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/${SHERPA_ARCHIVE}.tar.bz2"
MODEL_NAME="sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09"
MODEL_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/${MODEL_NAME}.tar.bz2"
VAD_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx"

echo "==> 目标目录 (Target Directory): $ASR_DIR"

# 1. Silero VAD (~0.6 MB)
if [[ -s "$ASR_DIR/silero_vad.onnx" ]]; then
    echo "[1/3] Silero VAD 已存在，跳过下载。"
else
    echo "[1/3] 正在下载 Silero VAD 语音活动检测模型 (~0.6 MB)..."
    curl -fL --retry 5 --retry-all-errors --connect-timeout 15 -o "silero_vad.onnx.part" "$VAD_URL"
    mv "silero_vad.onnx.part" "silero_vad.onnx"
fi

# 2. sherpa-onnx runtime (~22 MB)
if [[ -x "$ASR_DIR/$SHERPA_ARCHIVE/bin/sherpa-onnx-vad-with-offline-asr" ]]; then
    echo "[2/3] sherpa-onnx 离线推理引擎已存在，跳过下载。"
else
    echo "[2/3] 正在下载 sherpa-onnx ($ARCH) 离线推理引擎 (~22 MB)..."
    curl -fL --retry 5 --retry-all-errors --connect-timeout 15 -o "${SHERPA_ARCHIVE}.tar.bz2.part" "$SHERPA_URL"
    mv "${SHERPA_ARCHIVE}.tar.bz2.part" "${SHERPA_ARCHIVE}.tar.bz2"
    tar -xjf "${SHERPA_ARCHIVE}.tar.bz2"
    rm -f "${SHERPA_ARCHIVE}.tar.bz2"
    xattr -dr com.apple.quarantine "$ASR_DIR/$SHERPA_ARCHIVE" 2>/dev/null || true
fi

# 3. SenseVoiceSmall int8 model (~156 MB)
if [[ -s "$ASR_DIR/$MODEL_NAME/model.int8.onnx" && -s "$ASR_DIR/$MODEL_NAME/tokens.txt" ]]; then
    echo "[3/3] SenseVoiceSmall (int8) 离线语音大模型已存在，跳过下载。"
else
    echo "[3/3] 正在下载 SenseVoiceSmall (int8) 多语种高精度离线模型 (~156 MB)..."
    curl -fL --retry 5 --retry-all-errors --connect-timeout 15 -o "${MODEL_NAME}.tar.bz2.part" "$MODEL_URL"
    mv "${MODEL_NAME}.tar.bz2.part" "${MODEL_NAME}.tar.bz2"
    tar -xjf "${MODEL_NAME}.tar.bz2"
    rm -f "${MODEL_NAME}.tar.bz2"
    xattr -dr com.apple.quarantine "$ASR_DIR/$MODEL_NAME" 2>/dev/null || true
fi

echo "✅ SenseVoiceSmall + Silero VAD 离线转写引擎配置完成（平时 0 内存驻留，停录后自动按需调用）！"
