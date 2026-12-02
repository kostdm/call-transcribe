FROM --platform=linux/amd64 python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    OMP_NUM_THREADS=2 \
    MKL_NUM_THREADS=2 \
    OPENBLAS_NUM_THREADS=1 \
    ENGINE=cpu \
    WORK_DIR=/jobs \
    HF_HOME=/models/hf \
    HOME=/models \
    HF_HUB_DISABLE_TELEMETRY=1

RUN apt-get update && apt-get install -y --no-install-recommends ffmpeg libgomp1 libsndfile1 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --create-home --uid 10001 worker \
    && mkdir -p /jobs /models \
    && chown -R worker:worker /jobs /models

WORKDIR /app
RUN python -m pip install --no-cache-dir --upgrade pip \
    && python -m pip install --no-cache-dir torch==2.8.0 torchaudio==2.8.0 --index-url https://download.pytorch.org/whl/cpu
COPY requirements.txt ./worker/requirements.txt
RUN python -m pip install --no-cache-dir -r worker/requirements.txt
COPY . ./worker
RUN chown -R worker:worker /app
USER worker
EXPOSE 8765
HEALTHCHECK --interval=30s --timeout=3s --start-period=10s CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8765/health', timeout=2)"
CMD ["uvicorn", "worker.server:app", "--host", "0.0.0.0", "--port", "8765", "--workers", "1"]
