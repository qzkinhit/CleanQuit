# CleanQuit Windows Offline ASR One-Click Installer
# Installs sherpa-onnx (static-MT x64) + SenseVoiceSmall (int8) + Silero VAD into:
#   %LOCALAPPDATA%\CleanQuit\asr\
# Zero resident RAM when idle; invoked on-demand only after interview recording stops.

$ErrorActionPreference = "Stop"
$AsrDir = Join-Path $env:LOCALAPPDATA "CleanQuit\asr"
New-Item -ItemType Directory -Force -Path $AsrDir | Out-Null
Set-Location $AsrDir

$SherpaName = "sherpa-onnx-v2.0.3-win-x64-static-MT-Release-no-tts"
$SherpaUrl  = "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/$SherpaName.tar.bz2"
$ModelName  = "sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09"
$ModelUrl   = "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/$ModelName.tar.bz2"
$VadUrl     = "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx"

Write-Host "==> Target Directory: $AsrDir"

if (Test-Path "$AsrDir\silero_vad.onnx") {
    Write-Host "[1/3] Silero VAD already exists, skipping."
} else {
    Write-Host "[1/3] Downloading Silero VAD (~0.6 MB)..."
    & curl.exe -fL --retry 5 --retry-all-errors --connect-timeout 15 -o "silero_vad.onnx.part" $VadUrl
    if ($LASTEXITCODE -ne 0) { throw "Failed to download silero_vad.onnx" }
    Move-Item -Force "silero_vad.onnx.part" "silero_vad.onnx"
}

$SherpaExe = Join-Path $AsrDir "$SherpaName\bin\sherpa-onnx-vad-with-offline-asr.exe"
if (Test-Path $SherpaExe) {
    Write-Host "[2/3] sherpa-onnx runtime already exists, skipping."
} else {
    Write-Host "[2/3] Downloading sherpa-onnx static-MT Windows x64 runtime (~15 MB)..."
    & curl.exe -fL --retry 5 --retry-all-errors --connect-timeout 15 -o "$SherpaName.tar.bz2.part" $SherpaUrl
    if ($LASTEXITCODE -ne 0) { throw "Failed to download sherpa-onnx runtime" }
    Move-Item -Force "$SherpaName.tar.bz2.part" "$SherpaName.tar.bz2"
    & tar.exe -xjf "$SherpaName.tar.bz2"
    if ($LASTEXITCODE -ne 0) { throw "Failed to extract sherpa-onnx runtime" }
    Remove-Item -Force "$SherpaName.tar.bz2" -ErrorAction SilentlyContinue
}

$ModelFile = Join-Path $AsrDir "$ModelName\model.int8.onnx"
if (Test-Path $ModelFile) {
    Write-Host "[3/3] SenseVoiceSmall (int8) model already exists, skipping."
} else {
    Write-Host "[3/3] Downloading SenseVoiceSmall (int8) multilingual offline model (~156 MB)..."
    & curl.exe -fL --retry 5 --retry-all-errors --connect-timeout 15 -o "$ModelName.tar.bz2.part" $ModelUrl
    if ($LASTEXITCODE -ne 0) { throw "Failed to download SenseVoiceSmall model" }
    Move-Item -Force "$ModelName.tar.bz2.part" "$ModelName.tar.bz2"
    & tar.exe -xjf "$ModelName.tar.bz2"
    if ($LASTEXITCODE -ne 0) { throw "Failed to extract SenseVoiceSmall model" }
    Remove-Item -Force "$ModelName.tar.bz2" -ErrorAction SilentlyContinue
}

Write-Host "Done! SenseVoiceSmall + Silero VAD offline ASR engine is ready (0 MB idle RAM)."
