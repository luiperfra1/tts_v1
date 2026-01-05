# run_coqui.ps1
$ErrorActionPreference = "Stop"

# 1) Crear carpetas de salida
New-Item -ItemType Directory -Force -Path "out\coqui\es_css10_vits" | Out-Null
New-Item -ItemType Directory -Force -Path "out\coqui\es_mai_tacotron2" | Out-Null

# 2) Leer prompts
$prompts = Get-Content ".\prompts_es.txt" | Where-Object { $_.Trim().Length -gt 0 }

foreach ($t in $prompts) {
  # ID estable por texto (8 chars)
  $bytes = [Text.Encoding]::UTF8.GetBytes($t)
  $ms = New-Object IO.MemoryStream(,$bytes)
  $id = (Get-FileHash -Algorithm MD5 -InputStream $ms).Hash.Substring(0,8).ToLower()

  Write-Host "Generando [$id] $t"

  # Modelo 1: VITS (css10)
    docker run --rm `
    -v "${PWD}:/work" `
    -v "${PWD}/cache/coqui:/root/.local/share/tts" `
    --entrypoint tts `
    ghcr.io/coqui-ai/tts-cpu:latest `
    --model_name "tts_models/es/css10/vits" `
    --text "$t" `
    --out_path "/work/out/coqui/es_css10_vits/$id.wav"


  # Modelo 2: Tacotron2 (mai)
    docker run --rm `
    -v "${PWD}:/work" `
    -v "${PWD}/cache/coqui:/root/.local/share/tts" `
    --entrypoint tts `
    ghcr.io/coqui-ai/tts-cpu:latest `
    --model_name "tts_models/es/mai/tacotron2-DDC" `
    --text "$t" `
    --out_path "/work/out/coqui/es_mai_tacotron2/$id.wav"

}

Write-Host "Listo. Revise: out\coqui\es_css10_vits y out\coqui\es_mai_tacotron2"
