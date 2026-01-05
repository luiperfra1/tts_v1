$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

# --- UTF-8 consola ---
try {
  chcp 65001 | Out-Null
  [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
} catch {}

# =========================
# CONFIG (AJUSTE AQUÍ)
# =========================

# Opción A (recomendada): usar docker compose (servicios)
# Ponga aquí los nombres de servicio tal como están en su docker-compose.yml
$USE_COMPOSE = $true
$SERVICE_PIPER = "piper"
$SERVICE_ESPEAK = "espeak"
$SERVICE_COQUI = "coqui"     # si no tiene service coqui, ponga $USE_COMPOSE = $false

# Opción B: usar docker run directo (imágenes)
$IMAGE_PIPER = "rhasspy/piper:latest"
$IMAGE_ESPEAK = "ghcr.io/espeak-ng/espeak-ng:latest"
$IMAGE_COQUI = "ghcr.io/coqui-ai/tts-cpu:latest"

# Piper (ajuste rutas reales en su repo)
# - modelo ONNX y (opcional) config json
$PIPER_MODEL_ONNX = "cache/piper/es_ES-voice.onnx"
$PIPER_MODEL_JSON = "cache/piper/es_ES-voice.onnx.json"  # deje vacío "" si no existe
$PIPER_SPEAKER_ID = ""   # ej: "0" si su modelo es multispeaker; si no, ""
$PIPER_LENGTH_SCALE = "1.2"  # calmado: 1.1–1.3 típicamente

# eSpeak (voz es, velocidad)
$ESPEAK_VOICE = "es"
$ESPEAK_SPEED = "140"

# Coqui models (como usted ya tenía)
$COQUI_MODELS = @(
  @{ tag = "coqui_es_css10_vits";    model = "tts_models/es/css10/vits" },
  @{ tag = "coqui_es_mai_tacotron2"; model = "tts_models/es/mai/tacotron2-DDC" }
)
$COQUI_CACHE_DIR = "cache/coqui" # se monta en /root/.local/share/tts

# =========================
# PATHS
# =========================
$repo = (Resolve-Path ".").Path
$promptsPath = Join-Path $repo "data/prompts/prompts_es.txt"
$outRoot = Join-Path $repo "outputs/wav"
$tmpText = Join-Path $repo "runner/_tmp_text_utf8.txt"
$report = Join-Path $repo "outputs/report_all.csv"

# --- Ensure dirs ---
New-Item -ItemType Directory -Force -Path (Split-Path $promptsPath -Parent) | Out-Null
New-Item -ItemType Directory -Force -Path $outRoot | Out-Null
New-Item -ItemType Directory -Force -Path (Split-Path $tmpText -Parent) | Out-Null
New-Item -ItemType Directory -Force -Path (Split-Path $report -Parent) | Out-Null

if (-not (Test-Path -LiteralPath $promptsPath)) {
  throw "No existe el fichero de prompts: $promptsPath`nCree 'data/prompts/prompts_es.txt' (UTF-8) con una frase por línea."
}

$prompts = Get-Content -LiteralPath $promptsPath -Encoding UTF8 | Where-Object { $_.Trim().Length -gt 0 }
if (-not $prompts -or $prompts.Count -eq 0) { throw "El fichero de prompts está vacío: $promptsPath" }

# --- Normalización mínima ---
function Normalize-ForTTS([string]$text) {
  $t = $text
  $t = $t.Replace('¿','').Replace('¡','')
  $t = $t.Replace([char]0x201C, '"').Replace([char]0x201D, '"')
  $t = $t.Replace([char]0x2019, "'")
  return $t
}

# --- Stable prompt id (MD5) ---
function Get-PromptId([string]$raw) {
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($raw)
  $ms = [System.IO.MemoryStream]::new($bytes, 0, $bytes.Length, $false, $true)
  try {
    return (Get-FileHash -Algorithm MD5 -InputStream $ms).Hash.Substring(0,8).ToLower()
  } finally {
    $ms.Dispose()
  }
}

# --- WAV duration robust (fmt/data chunks) ---
function Get-WavDurationSeconds([string]$wavPath) {
  $fs = [System.IO.File]::OpenRead($wavPath)
  $br = [System.IO.BinaryReader]::new($fs)
  try {
    $riff = [System.Text.Encoding]::ASCII.GetString($br.ReadBytes(4))
    if ($riff -ne "RIFF") { throw "No es RIFF/WAV: $wavPath" }
    $null = $br.ReadInt32()
    $wave = [System.Text.Encoding]::ASCII.GetString($br.ReadBytes(4))
    if ($wave -ne "WAVE") { throw "No es WAVE: $wavPath" }

    $sampleRate = $null; $channels = $null; $bitsPerSample = $null; $dataSize = $null

    while ($fs.Position -lt $fs.Length) {
      $chunkIdBytes = $br.ReadBytes(4)
      if ($chunkIdBytes.Count -lt 4) { break }
      $chunkId = [System.Text.Encoding]::ASCII.GetString($chunkIdBytes)
      $chunkSize = $br.ReadInt32()

      if ($chunkId -eq "fmt ") {
        $audioFormat = $br.ReadInt16()
        $channels = $br.ReadInt16()
        $sampleRate = $br.ReadInt32()
        $byteRate = $br.ReadInt32()
        $blockAlign = $br.ReadInt16()
        $bitsPerSample = $br.ReadInt16()
        $remaining = $chunkSize - 16
        if ($remaining -gt 0) { $fs.Seek($remaining, [System.IO.SeekOrigin]::Current) | Out-Null }
      }
      elseif ($chunkId -eq "data") {
        $dataSize = $chunkSize
        break
      }
      else {
        if ($chunkSize -gt 0) { $fs.Seek($chunkSize, [System.IO.SeekOrigin]::Current) | Out-Null }
      }

      if (($chunkSize % 2) -eq 1) { $fs.Seek(1, [System.IO.SeekOrigin]::Current) | Out-Null }
    }

    if ($null -eq $sampleRate -or $null -eq $channels -or $null -eq $bitsPerSample) {
      throw "WAV sin fmt válido: $wavPath"
    }
    if ($null -eq $dataSize -or $dataSize -le 0) {
      throw "WAV sin data válido: $wavPath"
    }

    $bytesPerSecond = $sampleRate * $channels * ($bitsPerSample / 8.0)
    if ($bytesPerSecond -le 0) { throw "bytesPerSecond inválido en $wavPath" }
    return [double]($dataSize / $bytesPerSecond)
  }
  finally {
    $br.Dispose()
    $fs.Dispose()
  }
}

# --- CSV header ---
"engine,model,prompt_id,wall_time_s,audio_duration_s,rtf,wav_path,text" | Set-Content -Encoding UTF8 -LiteralPath $report

# --- Helper: run docker compose / run ---
function Invoke-TTSCommand([string[]]$args) {
  if ($USE_COMPOSE) {
    & docker compose @args
  } else {
    & docker @args
  }
  if ($LASTEXITCODE -ne 0) { throw "Docker command failed (exit=$LASTEXITCODE): $($args -join ' ')" }
}

# =========================
# RUNNERS
# =========================

function Run-Piper([string]$text, [string]$wavInRepo) {
  $modelOnnxAbs = Join-Path $repo $PIPER_MODEL_ONNX
  if (-not (Test-Path -LiteralPath $modelOnnxAbs)) {
    throw "No encuentro el modelo Piper ONNX: $modelOnnxAbs (ajuste PIPER_MODEL_ONNX)."
  }
  $modelJsonAbs = ""
  if ($PIPER_MODEL_JSON -and $PIPER_MODEL_JSON.Trim().Length -gt 0) {
    $modelJsonAbs = Join-Path $repo $PIPER_MODEL_JSON
    if (-not (Test-Path -LiteralPath $modelJsonAbs)) {
      throw "PIPER_MODEL_JSON está puesto pero no existe: $modelJsonAbs"
    }
  }

  $wavContainer = "/work/$($wavInRepo.Replace('\','/'))"
  $onnxContainer = "/work/$($PIPER_MODEL_ONNX.Replace('\','/'))"

  $baseArgs = @()
  if ($USE_COMPOSE) {
    $baseArgs = @("run","--rm","-T",$SERVICE_PIPER)
  } else {
    $baseArgs = @("run","--rm","-i","-v","${repo}:/work",$IMAGE_PIPER)
  }

  # Construir comando piper
  $piperArgs = @("piper","--model",$onnxContainer,"--output_file",$wavContainer,"--length_scale",$PIPER_LENGTH_SCALE)
  if ($PIPER_SPEAKER_ID -and $PIPER_SPEAKER_ID.Trim().Length -gt 0) {
    $piperArgs += @("--speaker",$PIPER_SPEAKER_ID)
  }
  if ($modelJsonAbs) {
    $jsonContainer = "/work/$($PIPER_MODEL_JSON.Replace('\','/'))"
    $piperArgs += @("--config",$jsonContainer)
  }

  # Enviar texto por stdin
  $full = $baseArgs + $piperArgs
  $text | Invoke-TTSCommand $full
}

function Run-Espeak([string]$text, [string]$wavInRepo) {
  $wavContainer = "/work/$($wavInRepo.Replace('\','/'))"

  $baseArgs = @()
  if ($USE_COMPOSE) {
    $baseArgs = @("run","--rm","-T",$SERVICE_ESPEAK)
  } else {
    $baseArgs = @("run","--rm","-v","${repo}:/work",$IMAGE_ESPEAK)
  }

  # Nota: en muchos contenedores espeak-ng el binario es "espeak-ng"
  # Si en el suyo es "espeak", cambie aquí.
  $cmd = @("espeak-ng","-v",$ESPEAK_VOICE,"-s",$ESPEAK_SPEED,"-w",$wavContainer,$text)

  Invoke-TTSCommand ($baseArgs + $cmd)
}

function Run-Coqui([string]$text, [string]$coquiModelName, [string]$wavInRepo) {
  $wavContainer = "/work/$($wavInRepo.Replace('\','/'))"
  $cacheAbs = Join-Path $repo $COQUI_CACHE_DIR
  New-Item -ItemType Directory -Force -Path $cacheAbs | Out-Null

  if ($USE_COMPOSE) {
    # Compose: asumo que su servicio "coqui" ya tiene la imagen y el volumen configurado.
    # Si no lo tiene, use $USE_COMPOSE = $false.
    Invoke-TTSCommand @("run","--rm","-T",$SERVICE_COQUI,"tts","--model_name",$coquiModelName,"--text",$text,"--out_path",$wavContainer)
  } else {
    Invoke-TTSCommand @(
      "run","--rm",
      "-v","${repo}:/work",
      "-v","${cacheAbs}:/root/.local/share/tts",
      "--entrypoint","tts",
      $IMAGE_COQUI,
      "--model_name",$coquiModelName,
      "--text",$text,
      "--out_path",$wavContainer
    )
  }
}

# =========================
# MAIN LOOP
# =========================
foreach ($raw in $prompts) {
  $tNorm = Normalize-ForTTS $raw
  $id = Get-PromptId $raw
  [System.IO.File]::WriteAllText($tmpText, $tNorm, [System.Text.Encoding]::UTF8)
  $T = Get-Content -LiteralPath $tmpText -Raw -Encoding UTF8

  # Salidas por motor (mismo id)
  $wavPiperRel  = "outputs/wav/piper/$id.wav"
  $wavEspeakRel = "outputs/wav/espeak/$id.wav"

  New-Item -ItemType Directory -Force -Path (Join-Path $outRoot "piper") | Out-Null
  New-Item -ItemType Directory -Force -Path (Join-Path $outRoot "espeak") | Out-Null

  Write-Host "[PROMPT][$id] $raw"

  # ---- PIPER ----
  $wavPiper = Join-Path $repo $wavPiperRel
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  Run-Piper -text $T -wavInRepo $wavPiperRel
  $sw.Stop()
  $wall = [Math]::Round($sw.Elapsed.TotalSeconds, 4)
  if (-not (Test-Path -LiteralPath $wavPiper)) { throw "Piper no generó WAV: $wavPiper" }
  $dur = [Math]::Round((Get-WavDurationSeconds $wavPiper), 4)
  $rtf = [Math]::Round(($wall / $dur), 4)
  $textCsv = $raw -replace '"','""'
  $wavCsv  = $wavPiper -replace '"','""'
  "piper,$PIPER_MODEL_ONNX,$id,$wall,$dur,$rtf,""$wavCsv"",""$textCsv""" | Add-Content -Encoding UTF8 -LiteralPath $report

  # ---- ESPEAK ----
  $wavEspeak = Join-Path $repo $wavEspeakRel
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  Run-Espeak -text $T -wavInRepo $wavEspeakRel
  $sw.Stop()
  $wall = [Math]::Round($sw.Elapsed.TotalSeconds, 4)
  if (-not (Test-Path -LiteralPath $wavEspeak)) { throw "eSpeak no generó WAV: $wavEspeak" }
  $dur = [Math]::Round((Get-WavDurationSeconds $wavEspeak), 4)
  $rtf = [Math]::Round(($wall / $dur), 4)
  $wavCsv  = $wavEspeak -replace '"','""'
  "espeak,$ESPEAK_VOICE,$id,$wall,$dur,$rtf,""$wavCsv"",""$textCsv""" | Add-Content -Encoding UTF8 -LiteralPath $report

  # ---- COQUI (cada modelo) ----
  foreach ($m in $COQUI_MODELS) {
    $tag = $m.tag
    $modelName = $m.model

    $outDir = Join-Path $outRoot $tag
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    $wavCoqui = Join-Path $outDir "$id.wav"
    $wavCoquiRel = "outputs/wav/$tag/$id.wav"

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
      Run-Coqui -text $T -coquiModelName $modelName -wavInRepo $wavCoquiRel
    } catch {
      throw "Fallo ejecutando Coqui '$modelName' (tag '$tag'). Detalle: $($_.Exception.Message)"
    }
    $sw.Stop()

    $wall = [Math]::Round($sw.Elapsed.TotalSeconds, 4)
    if (-not (Test-Path -LiteralPath $wavCoqui)) { throw "Coqui no generó WAV: $wavCoqui" }
    $dur = [Math]::Round((Get-WavDurationSeconds $wavCoqui), 4)
    $rtf = [Math]::Round(($wall / $dur), 4)

    $wavCsv = $wavCoqui -replace '"','""'
    "coqui,$modelName,$id,$wall,$dur,$rtf,""$wavCsv"",""$textCsv""" | Add-Content -Encoding UTF8 -LiteralPath $report
  }
}

Write-Host "Listo."
Write-Host "WAVs en: outputs/wav/"
Write-Host "Reporte CSV (todos): $report"
