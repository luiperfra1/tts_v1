# runner/bench_tts.py
from __future__ import annotations

import csv
import hashlib
import os
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Optional, Sequence, Tuple


# =========================
# CONFIG (AJUSTE AQUÍ)
# =========================

USE_COMPOSE = True
SERVICE_PIPER = "piper"
SERVICE_COQUI = "coqui"

IMAGE_PIPER = "rhasspy/piper:latest"
IMAGE_COQUI = "ghcr.io/coqui-ai/tts-cpu:latest"

# Piper (rutas en su repo)
PIPER_MODEL_ONNX = "cache/piper/es_ES-shavard.onnx"         # AJUSTE
PIPER_MODEL_JSON = "cache/piper/es_ES-shavard.onnx.json"    # "" si no existe
PIPER_SPEAKER_ID = ""                                       # "0" si multispeaker
PIPER_LENGTH_SCALE = "1.2"                                  # 1.1–1.3

# Coqui
COQUI_MODEL_NAME = "tts_models/es/css10/vits"
COQUI_TAG = "coqui_es_css10_vits"
COQUI_CACHE_DIR = "cache/coqui"  # se monta a /root/.local/share/tts

# Paths
REPO = Path(__file__).resolve().parents[1]
PROMPTS_PATH = REPO / "data" / "prompts" / "prompts_es.txt"
OUT_ROOT = REPO / "outputs" / "wav"
REPORT_PATH = REPO / "outputs" / "report_long.csv"


# =========================
# UTILIDADES
# =========================

def normalize_for_tts(text: str) -> str:
    t = text
    t = t.replace("¿", "").replace("¡", "")
    t = t.replace("\u201C", '"').replace("\u201D", '"')
    t = t.replace("\u2019", "'")
    return t

def prompt_id_md5_8(text: str) -> str:
    h = hashlib.md5(text.encode("utf-8")).hexdigest()
    return h[:8].lower()

def ensure_parent(path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)

def run_cmd(
    args: Sequence[str],
    *,
    stdin_text: Optional[str] = None,
    check: bool = True,
) -> subprocess.CompletedProcess:
    # En Windows, conviene no usar shell=True
    inp = None
    if stdin_text is not None:
        inp = stdin_text.encode("utf-8")

    p = subprocess.run(
        list(args),
        input=inp,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if check and p.returncode != 0:
        msg = (
            f"Command failed (exit={p.returncode}): {' '.join(args)}\n"
            f"STDOUT:\n{p.stdout.decode('utf-8', errors='replace')}\n"
            f"STDERR:\n{p.stderr.decode('utf-8', errors='replace')}\n"
        )
        raise RuntimeError(msg)
    return p


def wav_duration_seconds_riff(wav_path: Path) -> float:
    """
    Duración WAV leyendo RIFF chunks (fmt/data) para evitar problemas con WAVs raros.
    """
    import struct

    with wav_path.open("rb") as f:
        def read(n: int) -> bytes:
            b = f.read(n)
            if len(b) != n:
                raise RuntimeError(f"WAV truncado: {wav_path}")
            return b

        riff = read(4)
        if riff != b"RIFF":
            raise RuntimeError(f"No es RIFF/WAV: {wav_path}")
        _riff_size = struct.unpack("<I", read(4))[0]
        wave = read(4)
        if wave != b"WAVE":
            raise RuntimeError(f"No es WAVE: {wav_path}")

        sample_rate = None
        channels = None
        bits_per_sample = None
        data_size = None

        # iter chunks
        while True:
            hdr = f.read(8)
            if len(hdr) == 0:
                break
            if len(hdr) != 8:
                raise RuntimeError(f"Chunk header truncado: {wav_path}")

            chunk_id, chunk_size = struct.unpack("<4sI", hdr)
            chunk_id_str = chunk_id.decode("ascii", errors="replace")

            if chunk_id_str == "fmt ":
                fmt = read(chunk_size)
                if len(fmt) < 16:
                    raise RuntimeError(f"fmt chunk inválido: {wav_path}")
                # <HHIIHH = audio_format, channels, sample_rate, byte_rate, block_align, bits_per_sample
                audio_format, ch, sr, _byte_rate, _block_align, bps = struct.unpack("<HHIIHH", fmt[:16])
                channels = ch
                sample_rate = sr
                bits_per_sample = bps

            elif chunk_id_str == "data":
                data_size = chunk_size
                # saltar data si hubiese más (no hace falta)
                f.seek(chunk_size, os.SEEK_CUR)

            else:
                # skip
                f.seek(chunk_size, os.SEEK_CUR)

            # padding a múltiplo de 2
            if chunk_size % 2 == 1:
                f.seek(1, os.SEEK_CUR)

        if sample_rate is None or channels is None or bits_per_sample is None:
            raise RuntimeError(f"WAV sin fmt válido: {wav_path}")
        if data_size is None or data_size <= 0:
            raise RuntimeError(f"WAV sin data válido: {wav_path}")

        bytes_per_second = sample_rate * channels * (bits_per_sample / 8.0)
        if bytes_per_second <= 0:
            raise RuntimeError(f"bytesPerSecond inválido en {wav_path}")

        return float(data_size / bytes_per_second)


@dataclass
class ResultRow:
    engine: str
    model: str
    prompt_id: str
    wall_time_s: float
    audio_duration_s: float
    rtf: float
    wav_path: str
    text: str


# =========================
# RUNNERS
# =========================

def docker_prefix_for_service(service: str) -> list[str]:
    # docker compose run --rm -T <service> ...
    return ["docker", "compose", "run", "--rm", "-T", service]

def docker_prefix_for_image(image: str) -> list[str]:
    # docker run --rm -i -v <repo>:/work <image> ...
    return ["docker", "run", "--rm", "-i", "-v", f"{REPO.as_posix()}:/work", image]


def run_piper(text: str, wav_rel: str) -> None:
    onnx_abs = REPO / PIPER_MODEL_ONNX
    if not onnx_abs.exists():
        raise RuntimeError(f"No encuentro el modelo Piper ONNX: {onnx_abs} (ajuste PIPER_MODEL_ONNX).")

    json_abs = None
    if PIPER_MODEL_JSON.strip():
        tmp = REPO / PIPER_MODEL_JSON
        if not tmp.exists():
            raise RuntimeError(f"PIPER_MODEL_JSON está puesto pero no existe: {tmp}")
        json_abs = tmp

    wav_container = f"/work/{wav_rel.replace('\\', '/')}"
    onnx_container = f"/work/{PIPER_MODEL_ONNX.replace('\\', '/')}"
    args = ["piper", "--model", onnx_container, "--output_file", wav_container, "--length_scale", PIPER_LENGTH_SCALE]
    if PIPER_SPEAKER_ID.strip():
        args += ["--speaker", PIPER_SPEAKER_ID.strip()]
    if json_abs is not None:
        args += ["--config", f"/work/{PIPER_MODEL_JSON.replace('\\', '/')}"]

    if USE_COMPOSE:
        cmd = docker_prefix_for_service(SERVICE_PIPER) + args
    else:
        cmd = docker_prefix_for_image(IMAGE_PIPER) + args

    run_cmd(cmd, stdin_text=text)


def run_coqui(text: str, wav_rel: str) -> None:
    wav_container = f"/work/{wav_rel.replace('\\', '/')}"
    cache_abs = REPO / COQUI_CACHE_DIR
    cache_abs.mkdir(parents=True, exist_ok=True)

    if USE_COMPOSE:
        # Se asume que el servicio coqui ya tiene imagen y volúmenes.
        cmd = docker_prefix_for_service(SERVICE_COQUI) + [
            "tts",
            "--model_name", COQUI_MODEL_NAME,
            "--text", text,
            "--out_path", wav_container
        ]
        run_cmd(cmd)
    else:
        cmd = [
            "docker", "run", "--rm",
            "-v", f"{REPO.as_posix()}:/work",
            "-v", f"{cache_abs.as_posix()}:/root/.local/share/tts",
            "--entrypoint", "tts",
            IMAGE_COQUI,
            "--model_name", COQUI_MODEL_NAME,
            "--text", text,
            "--out_path", wav_container
        ]
        run_cmd(cmd)


# =========================
# MAIN
# =========================

def read_prompts(path: Path) -> list[str]:
    if not path.exists():
        raise RuntimeError(
            f"No existe el fichero de prompts: {path}\n"
            f"Cree 'data/prompts/prompts_es.txt' (UTF-8) con una frase por línea."
        )
    lines = path.read_text(encoding="utf-8").splitlines()
    prompts = [ln.strip() for ln in lines if ln.strip()]
    if not prompts:
        raise RuntimeError(f"El fichero de prompts está vacío: {path}")
    return prompts


def write_csv_header(path: Path) -> None:
    ensure_parent(path)
    with path.open("w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(["engine", "model", "prompt_id", "wall_time_s", "audio_duration_s", "rtf", "wav_path", "text"])


def append_row(path: Path, row: ResultRow) -> None:
    with path.open("a", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow([
            row.engine,
            row.model,
            row.prompt_id,
            f"{row.wall_time_s:.4f}",
            f"{row.audio_duration_s:.4f}",
            f"{row.rtf:.4f}",
            row.wav_path,
            row.text
        ])


def main() -> int:
    prompts = read_prompts(PROMPTS_PATH)

    # dirs
    (OUT_ROOT / "piper").mkdir(parents=True, exist_ok=True)
    (OUT_ROOT / COQUI_TAG).mkdir(parents=True, exist_ok=True)
    write_csv_header(REPORT_PATH)

    results: list[ResultRow] = []

    for raw in prompts:
        t_norm = normalize_for_tts(raw)
        pid = prompt_id_md5_8(raw)

        print(f"[PROMPT][{pid}] {raw}")

        # Piper
        wav_piper_rel = f"outputs/wav/piper/{pid}.wav"
        wav_piper_abs = REPO / wav_piper_rel
        ensure_parent(wav_piper_abs)

        t0 = time.perf_counter()
        run_piper(t_norm, wav_piper_rel)
        wall = time.perf_counter() - t0

        if not wav_piper_abs.exists():
            raise RuntimeError(f"Piper no generó WAV: {wav_piper_abs}")

        dur = wav_duration_seconds_riff(wav_piper_abs)
        rtf = wall / dur if dur > 0 else float("inf")

        rr = ResultRow(
            engine="piper",
            model=PIPER_MODEL_ONNX,
            prompt_id=pid,
            wall_time_s=wall,
            audio_duration_s=dur,
            rtf=rtf,
            wav_path=str(wav_piper_abs),
            text=raw,
        )
        results.append(rr)
        append_row(REPORT_PATH, rr)

        # Coqui
        wav_coqui_rel = f"outputs/wav/{COQUI_TAG}/{pid}.wav"
        wav_coqui_abs = REPO / wav_coqui_rel
        ensure_parent(wav_coqui_abs)

        t0 = time.perf_counter()
        run_coqui(t_norm, wav_coqui_rel)
        wall = time.perf_counter() - t0

        if not wav_coqui_abs.exists():
            raise RuntimeError(f"Coqui no generó WAV: {wav_coqui_abs}")

        dur = wav_duration_seconds_riff(wav_coqui_abs)
        rtf = wall / dur if dur > 0 else float("inf")

        rr = ResultRow(
            engine="coqui",
            model=COQUI_MODEL_NAME,
            prompt_id=pid,
            wall_time_s=wall,
            audio_duration_s=dur,
            rtf=rtf,
            wav_path=str(wav_coqui_abs),
            text=raw,
        )
        results.append(rr)
        append_row(REPORT_PATH, rr)

    # Resumen rápido por engine/model
    print("\n=== RESUMEN ===")
    by_key: dict[Tuple[str, str], list[ResultRow]] = {}
    for r in results:
        by_key.setdefault((r.engine, r.model), []).append(r)

    for (engine, model), rows in by_key.items():
        avg_rtf = sum(r.rtf for r in rows) / len(rows)
        avg_wall = sum(r.wall_time_s for r in rows) / len(rows)
        avg_dur = sum(r.audio_duration_s for r in rows) / len(rows)
        print(f"- {engine} | {model}")
        print(f"  prompts: {len(rows)} | avg wall: {avg_wall:.3f}s | avg dur: {avg_dur:.3f}s | avg RTF: {avg_rtf:.3f}")

    print(f"\nWAVs en: {OUT_ROOT}")
    print(f"Reporte CSV: {REPORT_PATH}")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        print("\nInterrumpido.")
        raise
