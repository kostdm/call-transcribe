#!/usr/bin/env bash
#
# setup.sh — quick-start installer for call-transcribe (macOS and Linux).
#
# Prepares one of two deployments:
#   local   native services: web (Next.js) → api (NestJS) → worker (FastAPI)
#           engines: mlx (Apple Silicon GPU) | cpu | cuda (Linux + NVIDIA)
#   docker  containers via `docker compose` (CPU engine), gateway on WEB_PORT
#
# Usage:
#   ./setup.sh                 interactive (first question: script language)
#   ./setup.sh --yes           non-interactive: defaults / env overrides;
#                              missing dependencies installed with consent
#   ./setup.sh --lang ru|en    script language (same as SCRIPT_LANG env)
#   ./setup.sh --help          localized help
#
# Env overrides (used as prompt defaults; see --help):
#   SCRIPT_LANG=ru|en  RUN_MODE=local|docker  USE_GPU=1|0  ENGINE=mlx|cpu|cuda
#   WHISPER_LANGUAGE=ru|en|auto ("ru+en" = alias for auto)  MODEL_SIZE
#   WEB_PORT API_PORT WORKER_PORT  PRECACHE_MODEL=0|1  START_SERVICES=0|1
#
# Model weights are never stored in git — they download at runtime
# (local: ~/.cache/huggingface ; docker: the compose `model-cache` volume).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

# ---------------------------------------------------------------------------
# Flags
# ---------------------------------------------------------------------------
ASSUME_YES=0
HELP=0
LANG_FLAG=""
SCRIPT_LANG="${SCRIPT_LANG:-}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes) ASSUME_YES=1; shift ;;
    --lang)
      if [[ $# -lt 2 ]]; then
        echo "setup.sh: --lang requires a value (ru|en) / --lang требует значение (ru|en)" >&2
        exit 2
      fi
      LANG_FLAG="$2"; shift 2 ;;
    --lang=*) LANG_FLAG="${1#--lang=}"; shift ;;
    -h|--help) HELP=1; shift ;;
    *) echo "setup.sh: unknown argument '$1' / неизвестный аргумент '$1' (see ./setup.sh --help)" >&2; exit 2 ;;
  esac
done

# ---------------------------------------------------------------------------
# Language resolution: --lang > SCRIPT_LANG env > ru if $LANG starts with ru
# ---------------------------------------------------------------------------
if [[ -n "$LANG_FLAG" ]]; then
  SCRIPT_LANG="$LANG_FLAG"
elif [[ -z "$SCRIPT_LANG" ]]; then
  case "${LANG:-}" in ru*) SCRIPT_LANG=ru ;; *) SCRIPT_LANG=en ;; esac
fi
case "$(printf '%s' "$SCRIPT_LANG" | tr '[:upper:]' '[:lower:]')" in
  ru*) SCRIPT_LANG=ru ;;
  *)   SCRIPT_LANG=en ;;
esac

# ---------------------------------------------------------------------------
# Bilingual message catalog (bash 3.2 compatible: case tables, no assoc. arrays)
# Usage: msg KEY [args...]  ->  prints the localized message
# ---------------------------------------------------------------------------
msg() {
  local key="$1"; shift
  if [[ "$SCRIPT_LANG" == "ru" ]]; then msg_ru "$key" "$@"; else msg_en "$key" "$@"; fi
}

msg_en() {
  case "$1" in
    lang_q)            printf 'Script language / Язык скрипта (ru/en)' ;;
    configuring)       printf 'Configuring call-transcribe (%s mode)' "$2" ;;
    runmode_q)         printf 'Run mode (local = native services, docker = containers)' ;;
    runmode_bad)       printf 'invalid run mode %s (choose local or docker)' "$2" ;;
    platform)          printf 'Detected platform: %s' "$2" ;;
    platform_bad)      printf 'unsupported platform %s for the local (native) mode. Supported: macOS (Intel / Apple Silicon), Linux (x86_64/aarch64). Try RUN_MODE=docker or see README.md.' "$2" ;;
    gpu_q_mac)         printf 'Use GPU acceleration? (Apple Silicon Metal via MLX Whisper)' ;;
    gpu_q_linux)       printf 'Use GPU acceleration? (requires an NVIDIA GPU with a working driver; AMD/Intel GPUs are not supported)' ;;
    engine_sel)        printf 'Engine: %s — %s' "$2" "$3" ;;
    mlx_note)          printf 'Apple Silicon GPU (Metal) via MLX Whisper' ;;
    cpu_note)          printf 'CPU inference via faster-whisper (int8)' ;;
    cuda_note)         printf 'NVIDIA GPU (CUDA) via faster-whisper (float16)' ;;
    intel_mac_gpu)     printf 'GPU acceleration is unavailable on Intel macOS (MLX needs Apple Silicon; CUDA does not exist for macOS). Using the CPU engine.' ;;
    nvidia_ok)         printf 'NVIDIA driver detected (nvidia-smi works).' ;;
    nvidia_missing)    printf 'nvidia-smi not found or failing: CUDA needs a working NVIDIA driver. AMD/Intel GPUs are not supported.' ;;
    fallback_cpu)      printf 'Falling back to the CPU engine.' ;;
    fallback_q)        printf 'Fall back to the CPU engine?' ;;
    cancelled)         printf 'Cancelled. Install the NVIDIA driver and re-run, or use RUN_MODE=docker.' ;;
    engine_env_bad)    printf 'ENGINE=%s is not possible on this platform (%s); ignoring the override.' "$2" "$3" ;;
    engine_bad)        printf 'invalid ENGINE %s (valid: mlx, cpu, cuda); ignoring.' "$2" ;;
    whisper_q)         printf 'Recognition language (ru, en, ru+en = mixed with auto-detection)' ;;
    whisper_bad)       printf 'invalid recognition language %s (choose ru, en or ru+en)' "$2" ;;
    model_q)           printf 'Whisper model size (%s)' "$2" ;;
    model_bad_retry)   printf 'invalid model size %s, please pick one of the listed options.' "$2" ;;
    model_bad_die)     printf 'invalid MODEL_SIZE %s (valid: %s)' "$2" "$3" ;;
    port_q)            printf 'Port for %s' "$2" ;;
    port_bad)          printf '%s must be a number, got %s' "$2" "$3" ;;
    precache_q)        printf 'Pre-download the Whisper model now? (large models are ~1.6 GB; if skipped, weights download on the first job)' ;;
    start_q)           printf 'Start services after setup?' ;;
    step_deps)         printf 'Checking dependencies' ;;
    deps_missing)      printf 'Missing dependencies: %s' "$2" ;;
    consent_brew)      printf 'Install the missing dependencies now (via Homebrew)?' ;;
    consent_pkg)       printf 'Install the missing dependencies now (system package manager, uses sudo)?' ;;
    declined)          printf 'Declined. Install manually and re-run ./setup.sh:' ;;
    brew_missing)      printf 'Homebrew not found. Install it from https://brew.sh, then re-run ./setup.sh' ;;
    python_old)        printf 'python3 >= 3.11 is required, but the system python3 is %s. Upgrade Python (Ubuntu/Debian: deadsnakes PPA; Fedora: a newer python3 package), then re-run ./setup.sh' "$2" ;;
    intel_py_notice)   printf 'Intel macOS: worker/requirements.txt pins torch==2.2.2/torchaudio==2.2.2, whose macOS x86_64 wheels exist only for Python 3.11–3.12; resolving a compatible interpreter.' ;;
    intel_py_consent)  printf 'Install python@3.12 via Homebrew? (torch==2.2.2 has no macOS x86_64 wheels for Python >= 3.13)' ;;
    intel_py_found)    printf 'worker/.venv will use Python %s' "$2" ;;
    intel_py_die)      printf 'no Python 3.11/3.12 interpreter found and none could be installed. torch==2.2.2 (pinned in worker/requirements.txt) ships macOS x86_64 wheels only for cp38–cp312, so Python %s cannot be used on Intel macOS. Install python@3.12 manually (brew install python@3.12), then re-run ./setup.sh.' "$2" ;;
    venv_too_new_die)  printf 'the existing worker/.venv uses Python %s, but Intel macOS needs Python 3.11/3.12 (torch==2.2.2 wheel limit). Remove the worker/.venv directory and re-run ./setup.sh (this script does not delete it automatically).' "$2" ;;
    still_missing)     printf '%s is still missing after install.' "$2" ;;
    pkgmgr_missing)    printf 'no supported package manager found (apt-get, dnf, pacman). Install manually: ffmpeg, python3 >= 3.11 (with venv+pip), node >= 22, corepack; then re-run ./setup.sh' ;;
    need_sudo)         printf 'sudo is required to install packages (or re-run as root).' ;;
    sudo_note)         printf 'Some packages are installed via sudo — you may be prompted for your password.' ;;
    toolchain)         printf 'Toolchain:' ;;
    step_worker)       printf 'Worker: python venv + dependencies' ;;
    venv_created)      printf 'created worker/.venv' ;;
    venv_reused)       printf 'reusing worker/.venv' ;;
    torch_cpu_step)    printf 'Installing CPU-only torch before the worker requirements (Linux, mirrors worker/Dockerfile)' ;;
    cuda_deps_step)    printf 'Installing CUDA torch + nvidia-cublas-cu12 + nvidia-cudnn-cu12 into the venv' ;;
    step_api)          printf 'API: npm ci (if needed) + build' ;;
    api_reused)        printf 'reusing api/node_modules (delete it to force npm ci)' ;;
    step_web)          printf 'Web: pnpm install + build' ;;
    step_env)          printf 'Writing .env and creating .data directories' ;;
    precache_step)     printf 'Pre-downloading %s (may take a while)' "$2" ;;
    precache_skip_engine) printf 'Model pre-cache is supported for ENGINE=mlx only; %s weights download automatically on the first job.' "$2" ;;
    precache_skip_env) printf 'Skipping model pre-download (PRECACHE_MODEL=0); it will download on the first job.' ;;
    docker_step)       printf 'Checking Docker' ;;
    docker_install_q)  printf 'Docker was not found. Install it now (%s)?' "$2" ;;
    docker_desktop_start) printf 'Starting Docker Desktop — the first launch may need your interaction in the GUI (accept the terms / grant privileges). Waiting up to %ss for the daemon...' "$2" ;;
    docker_daemon_wait) printf 'Waiting for the Docker daemon (up to %ss)...' "$2" ;;
    docker_svc_note)   printf 'Enabling and starting the docker system service.' ;;
    docker_dead)       printf 'the Docker daemon is unreachable. Start Docker manually (macOS: open Docker Desktop; Linux: sudo systemctl start docker), then re-run ./setup.sh. On "permission denied" add your user to the docker group: sudo usermod -aG docker %s, then log out and back in.' "$2" ;;
    docker_perm_warn)  printf 'Note: to run docker without sudo your user must be in the "docker" group: sudo usermod -aG docker %s (then log out and back in).' "$2" ;;
    compose_up)        printf 'Building and starting containers: docker compose up --build -d (the linux/amd64 build under emulation can take 10–20 minutes)' ;;
    compose_health)    printf 'Waiting for http://127.0.0.1:%s/api/health (up to %ss)...' "$2" "$3" ;;
    compose_healthy)   printf 'The service is up and answering.' ;;
    compose_dead)      printf 'the service did not become healthy in time. Inspect logs: docker compose logs --tail 50 (especially worker), then retry ./start.sh' ;;
    compose_logs_hint) printf 'Watch logs: docker compose logs -f worker' ;;
    setup_done)        printf 'Setup complete.' ;;
    open_url)          printf 'Open the app at %s' "$2" ;;
    start_later)       printf 'Start later with ./start.sh ; stop with ./stop.sh' ;;
    docker_start_later) printf 'Build and start the containers later with ./start.sh ; stop with ./stop.sh' ;;
    *)                 printf '%s' "$1" ;;
  esac
}

msg_ru() {
  case "$1" in
    lang_q)            printf 'Язык скрипта / Script language (ru/en)' ;;
    configuring)       printf 'Настраиваю call-transcribe (режим %s)' "$2" ;;
    runmode_q)         printf 'Режим запуска (local = нативные сервисы, docker = контейнеры)' ;;
    runmode_bad)       printf 'неверный режим запуска %s (выберите local или docker)' "$2" ;;
    platform)          printf 'Обнаруженная платформа: %s' "$2" ;;
    platform_bad)      printf 'платформа %s не поддерживается в режиме local. Поддерживаются: macOS (Intel / Apple Silicon), Linux (x86_64/aarch64). Попробуйте RUN_MODE=docker или смотрите README.md.' "$2" ;;
    gpu_q_mac)         printf 'Использовать GPU? (Apple Silicon Metal через MLX Whisper)' ;;
    gpu_q_linux)       printf 'Использовать GPU? (нужна видеокарта NVIDIA с рабочим драйвером; AMD/Intel не поддерживаются)' ;;
    engine_sel)        printf 'Движок: %s — %s' "$2" "$3" ;;
    mlx_note)          printf 'GPU Apple Silicon (Metal) через MLX Whisper' ;;
    cpu_note)          printf 'вычисления на CPU через faster-whisper (int8)' ;;
    cuda_note)         printf 'GPU NVIDIA (CUDA) через faster-whisper (float16)' ;;
    intel_mac_gpu)     printf 'На Intel macOS ускорение на GPU недоступно (MLX требует Apple Silicon; CUDA для macOS не существует). Использую движок CPU.' ;;
    nvidia_ok)         printf 'Драйвер NVIDIA обнаружен (nvidia-smi работает).' ;;
    nvidia_missing)    printf 'nvidia-smi не найден или не работает: для CUDA нужен рабочий драйвер NVIDIA. Видеокарты AMD/Intel не поддерживаются.' ;;
    fallback_cpu)      printf 'Переключаюсь на движок CPU.' ;;
    fallback_q)        printf 'Переключиться на движок CPU?' ;;
    cancelled)         printf 'Отменено. Установите драйвер NVIDIA и повторите запуск, либо используйте RUN_MODE=docker.' ;;
    engine_env_bad)    printf 'ENGINE=%s невозможен на этой платформе (%s); переопределение игнорируется.' "$2" "$3" ;;
    engine_bad)        printf 'неверный ENGINE %s (допустимые: mlx, cpu, cuda); игнорирую.' "$2" ;;
    whisper_q)         printf 'Язык распознавания (ru, en, ru+en = смешанный с автоопределением)' ;;
    whisper_bad)       printf 'неверный язык распознавания %s (выберите ru, en или ru+en)' "$2" ;;
    model_q)           printf 'Размер модели Whisper (%s)' "$2" ;;
    model_bad_retry)   printf 'неверный размер модели %s; выберите один из перечисленных вариантов.' "$2" ;;
    model_bad_die)     printf 'неверный MODEL_SIZE %s (допустимые: %s)' "$2" "$3" ;;
    port_q)            printf 'Порт для %s' "$2" ;;
    port_bad)          printf '%s должен быть числом, получено %s' "$2" "$3" ;;
    precache_q)        printf 'Скачать модель Whisper заранее? (большие модели ~1,6 ГБ; если пропустить, веса скачаются при первой задаче)' ;;
    start_q)           printf 'Запустить сервисы после настройки?' ;;
    step_deps)         printf 'Проверяю зависимости' ;;
    deps_missing)      printf 'Отсутствующие зависимости: %s' "$2" ;;
    consent_brew)      printf 'Установить недостающие зависимости сейчас (через Homebrew)?' ;;
    consent_pkg)       printf 'Установить отсутствующие зависимости сейчас (системный пакетный менеджер, используется sudo)?' ;;
    declined)          printf 'Отказ. Установите вручную и запустите ./setup.sh заново:' ;;
    brew_missing)      printf 'Homebrew не найден. Установите его с https://brew.sh, затем запустите ./setup.sh заново' ;;
    python_old)        printf 'Требуется python3 >= 3.11, но системный python3 — %s. Обновите Python (Ubuntu/Debian: PPA deadsnakes; Fedora: более свежий пакет python3), затем запустите ./setup.sh заново' "$2" ;;
    intel_py_notice)   printf 'Intel macOS: worker/requirements.txt фиксирует torch==2.2.2/torchaudio==2.2.2 — их macOS x86_64-сборки существуют только для Python 3.11–3.12; подбираю совместимый интерпретатор.' ;;
    intel_py_consent)  printf 'Установить python@3.12 через Homebrew? (у torch==2.2.2 нет macOS x86_64-сборок для Python >= 3.13)' ;;
    intel_py_found)    printf 'worker/.venv будет использовать Python %s' "$2" ;;
    intel_py_die)      printf 'не найден интерпретатор Python 3.11/3.12 и установить его не удалось. torch==2.2.2 (зафиксирован в worker/requirements.txt) имеет macOS x86_64-колеса только для cp38–cp312, поэтому Python %s не подходит для Intel macOS. Установите python@3.12 вручную (brew install python@3.12) и запустите ./setup.sh заново.' "$2" ;;
    venv_too_new_die)  printf 'существующий worker/.venv использует Python %s, но на Intel macOS нужен Python 3.11/3.12 (ограничение колес torch==2.2.2). Удалите каталог worker/.venv и запустите ./setup.sh заново (скрипт не удаляет его автоматически).' "$2" ;;
    still_missing)     printf '%s всё ещё отсутствует после установки.' "$2" ;;
    pkgmgr_missing)    printf 'не найден поддерживаемый пакетный менеджер (apt-get, dnf, pacman). Установите вручную: ffmpeg, python3 >= 3.11 (с venv и pip), node >= 22, corepack; затем запустите ./setup.sh заново' ;;
    need_sudo)         printf 'Для установки пакетов нужен sudo (или запустите от root).' ;;
    sudo_note)         printf 'Часть пакетов устанавливается через sudo — может быть запрошен пароль.' ;;
    toolchain)         printf 'Инструменты:' ;;
    step_worker)       printf 'Worker: venv Python + зависимости' ;;
    venv_created)      printf 'создан worker/.venv' ;;
    venv_reused)       printf 'использую существующий worker/.venv' ;;
    torch_cpu_step)    printf 'Устанавливаю CPU-версию torch перед зависимостями worker (Linux, как в worker/Dockerfile)' ;;
    cuda_deps_step)    printf 'Устанавливаю CUDA-версию torch + nvidia-cublas-cu12 + nvidia-cudnn-cu12 в venv' ;;
    step_api)          printf 'API: npm ci (если нужно) + сборка' ;;
    api_reused)        printf 'использую api/node_modules (удалите каталог, чтобы выполнить npm ci)' ;;
    step_web)          printf 'Web: pnpm install + сборка' ;;
    step_env)          printf 'Записываю .env и создаю каталоги .data' ;;
    precache_step)     printf 'Предварительно скачиваю %s (может занять время)' "$2" ;;
    precache_skip_engine) printf 'Предзагрузка модели поддерживается только для ENGINE=mlx; веса для %s скачаются автоматически при первой задаче.' "$2" ;;
    precache_skip_env) printf 'Пропускаю предзагрузку модели (PRECACHE_MODEL=0); она скачается при первой задаче.' ;;
    docker_step)       printf 'Проверяю Docker' ;;
    docker_install_q)  printf 'Docker не найден. Установить его сейчас (%s)?' "$2" ;;
    docker_desktop_start) printf 'Запускаю Docker Desktop — при первом запуске может потребоваться ваше участие в GUI (принять условия / выдать права). Ожидаю демон до %s с...' "$2" ;;
    docker_daemon_wait) printf 'Ожидаю демон Docker (до %s с)...' "$2" ;;
    docker_svc_note)   printf 'Включаю и запускаю системный сервис docker.' ;;
    docker_dead)       printf 'демон Docker недоступен. Запустите Docker вручную (macOS: откройте Docker Desktop; Linux: sudo systemctl start docker), затем выполните ./setup.sh заново. При ошибке "permission denied" добавьте пользователя в группу docker: sudo usermod -aG docker %s, затем повторно войдите в систему.' "$2" ;;
    docker_perm_warn)  printf 'Примечание: чтобы запускать docker без sudo, пользователь должен состоять в группе "docker": sudo usermod -aG docker %s (затем повторный вход).' "$2" ;;
    compose_up)        printf 'Собираю и запускаю контейнеры: docker compose up --build -d (сборка linux/amd64 под эмуляцией может занять 10–20 минут)' ;;
    compose_health)    printf 'Ожидаю http://127.0.0.1:%s/api/health (до %s с)...' "$2" "$3" ;;
    compose_healthy)   printf 'Сервис запущен и отвечает.' ;;
    compose_dead)      printf 'сервис не стал отвечать вовремя. Посмотрите логи: docker compose logs --tail 50 (особенно worker), затем повторите ./start.sh' ;;
    compose_logs_hint) printf 'Смотреть логи: docker compose logs -f worker' ;;
    setup_done)        printf 'Настройка завершена.' ;;
    open_url)          printf 'Откройте приложение: %s' "$2" ;;
    start_later)       printf 'Запуск позже: ./start.sh ; остановка: ./stop.sh' ;;
    docker_start_later) printf 'Сборка и запуск контейнеров позже: ./start.sh ; остановка: ./stop.sh' ;;
    *)                 printf '%s' "$1" ;;
  esac
}

log()  { printf '\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf '\033[31msetup.sh: %s\033[0m\n' "$*" >&2; exit 1; }

print_help() {
  if [[ "$SCRIPT_LANG" == "ru" ]]; then
    cat <<'HELP_RU'
setup.sh — быстрый установщик call-transcribe.

Использование:
  ./setup.sh                 интерактивная настройка (первый вопрос: язык скрипта)
  ./setup.sh --yes, -y       неинтерактивно: значения по умолчанию / из env;
                             недостающие зависимости устанавливаются с согласия
  ./setup.sh --lang ru|en    язык скрипта (то же, что SCRIPT_LANG env)
  ./setup.sh --help          эта справка

Вопросы (по порядку):
  язык → режим запуска (local | docker) → GPU (только local; движок:
  mlx на Apple Silicon, cuda на Linux+NVIDIA, иначе cpu) → язык распознавания
  (ru | en | ru+en) → размер модели → порты и предзагрузка (local) или
  порт web (docker) → запустить сейчас?

Переопределения через env (используются как значения по умолчанию):
  SCRIPT_LANG=ru|en            язык скрипта (по умолчанию ru, если $LANG начинается с ru, иначе en)
  RUN_MODE=local|docker        режим развертывания (по умолчанию local)
  USE_GPU=1|0                  ускорение на GPU в режиме local (по умолчанию 1 на Apple Silicon, иначе 0)
  ENGINE=mlx|cpu|cuda          форсировать движок, пропустив вопрос про GPU
  WHISPER_LANGUAGE=ru|en|auto  язык распознавания; "ru+en" — псевдоним "auto"
                               (смешанный режим с автоопределением). По умолчанию ru
  MODEL_SIZE=tiny|base|small|medium|large-v3|large-v3-turbo
                               по умолчанию large-v3-turbo (mlx) или small (cpu/cuda)
  WEB_PORT=3000  API_PORT=3001  WORKER_PORT=8765
  PRECACHE_MODEL=0|1           предзагрузка весов mlx (по умолчанию 1; для cpu/cuda
                               веса всегда скачиваются при первой задаче)
  START_SERVICES=0|1           запустить сервисы после настройки (по умолчанию 1)
  DOCKER_HEALTH_TIMEOUT=300    время ожидания health-проверки в режиме docker, сек

Возможности GPU:
  macOS Apple Silicon  GPU да → mlx (Metal)          GPU нет → cpu
  macOS Intel          GPU не поддерживается → cpu
  Linux + NVIDIA       GPU да → cuda (драйвер должен работать: nvidia-smi)
  Linux (прочее)       GPU нет → cpu (видеокарты AMD/Intel не поддерживаются)
  Docker               всегда cpu

Примеры:
  ./setup.sh
  RUN_MODE=local USE_GPU=1 ./setup.sh --yes
  RUN_MODE=local USE_GPU=0 MODEL_SIZE=small PRECACHE_MODEL=0 ./setup.sh --yes
  RUN_MODE=docker ./setup.sh --yes
  SCRIPT_LANG=ru ./setup.sh

Веса моделей никогда не хранятся в git — они скачиваются во время работы
(local: ~/.cache/huggingface, docker: том model-cache).
Скрипт идемпотентен: его безопасно запускать повторно.
HELP_RU
  else
    cat <<'HELP_EN'
setup.sh — quick-start installer for call-transcribe.

Usage:
  ./setup.sh                 interactive setup (first question: script language)
  ./setup.sh --yes, -y       non-interactive: defaults / env overrides;
                             missing dependencies are installed with consent
  ./setup.sh --lang ru|en    script language (same as SCRIPT_LANG env)
  ./setup.sh --help          this help

Questions (in order):
  language → run mode (local | docker) → GPU (local only; engine:
  mlx on Apple Silicon, cuda on Linux+NVIDIA, cpu otherwise) → recognition
  language (ru | en | ru+en) → model size → ports & precache (local) or
  web port (docker) → start now?

Environment overrides (used as prompt defaults):
  SCRIPT_LANG=ru|en            script language (default: ru if $LANG starts with ru, else en)
  RUN_MODE=local|docker        deployment mode (default: local)
  USE_GPU=1|0                  GPU acceleration in local mode
                               (default: 1 on Apple Silicon, else 0)
  ENGINE=mlx|cpu|cuda          force the engine, skipping the GPU question
  WHISPER_LANGUAGE=ru|en|auto  recognition language; "ru+en" is an alias for
                               "auto" (mixed-language detection). Default: ru
  MODEL_SIZE=tiny|base|small|medium|large-v3|large-v3-turbo
                               default: large-v3-turbo (mlx) or small (cpu/cuda)
  WEB_PORT=3000  API_PORT=3001  WORKER_PORT=8765
  PRECACHE_MODEL=0|1           pre-download mlx weights (default: 1; cpu/cuda
                               weights always download on the first job)
  START_SERVICES=0|1           start services after setup (default: 1)
  DOCKER_HEALTH_TIMEOUT=300    docker-mode health-wait seconds

GPU feasibility:
  macOS Apple Silicon  GPU yes → mlx (Metal)         GPU no → cpu
  macOS Intel          GPU unsupported → cpu
  Linux + NVIDIA       GPU yes → cuda (driver must work: nvidia-smi)
  Linux (other)        GPU no → cpu (AMD/Intel GPUs unsupported)
  Docker               always cpu

Examples:
  ./setup.sh
  RUN_MODE=local USE_GPU=1 ./setup.sh --yes
  RUN_MODE=local USE_GPU=0 MODEL_SIZE=small PRECACHE_MODEL=0 ./setup.sh --yes
  RUN_MODE=docker ./setup.sh --yes
  SCRIPT_LANG=ru ./setup.sh

Model weights are never stored in git — they download at runtime
(local: ~/.cache/huggingface ; docker: the model-cache volume).
The script is idempotent: safe to re-run.
HELP_EN
  fi
}

if [[ "$HELP" == "1" ]]; then print_help; exit 0; fi

# ---------------------------------------------------------------------------
# Prompt helpers
# ---------------------------------------------------------------------------
INTERACTIVE=1
if [[ "$ASSUME_YES" == "1" || ! -t 0 ]]; then
  INTERACTIVE=0
fi

ask_value() { # ask_value <var-name> <prompt> ; current value = default
  local __var="$1" __prompt="$2" __ans
  local __def="${!__var}"
  if [[ "$INTERACTIVE" != "1" ]]; then
    printf '%s: %s (default)\n' "$__prompt" "$__def"
    return 0
  fi
  read -r -p "$__prompt [$__def]: " __ans || true
  printf -v "$__var" '%s' "${__ans:-$__def}"
}

ask_yes_no() { # ask_yes_no <var-name> <prompt> ; var holds 1/0
  local __var="$1" __prompt="$2" __ans
  local __def=$([[ "${!__var}" == "1" ]] && echo "y" || echo "n")
  if [[ "$INTERACTIVE" != "1" ]]; then
    printf '%s: %s (default)\n' "$__prompt" "$__def"
    return 0
  fi
  read -r -p "$__prompt [y/n] ($__def): " __ans || true
  __ans="${__ans:-$__def}"
  # Lowercase via tr (not ${x,,}) so the script also runs on Apple's bash 3.2.
  case "$(printf '%s' "$__ans" | tr '[:upper:]' '[:lower:]')" in
    y|yes) printf -v "$__var" '1' ;;
    *)     printf -v "$__var" '0' ;;
  esac
}

norm_bool() { # norm_bool <value> -> prints 1/0
  case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
    1|y|yes|true|on) printf '1' ;;
    *)               printf '0' ;;
  esac
}

have() { command -v "$1" >/dev/null 2>&1; }
ver_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]; }

# ---------------------------------------------------------------------------
# 1. Script language (first question)
# ---------------------------------------------------------------------------
ask_value SCRIPT_LANG "$(msg lang_q)"
case "$(printf '%s' "$SCRIPT_LANG" | tr '[:upper:]' '[:lower:]')" in
  ru*) SCRIPT_LANG=ru ;;
  *)   SCRIPT_LANG=en ;;
esac

# ---------------------------------------------------------------------------
# 2. Run mode: local | docker
# ---------------------------------------------------------------------------
RUN_MODE="$(printf '%s' "${RUN_MODE:-local}" | tr '[:upper:]' '[:lower:]')"
while true; do
  ask_value RUN_MODE "$(msg runmode_q)"
  RUN_MODE="$(printf '%s' "$RUN_MODE" | tr '[:upper:]' '[:lower:]')"
  if [[ "$RUN_MODE" == "local" || "$RUN_MODE" == "docker" ]]; then break; fi
  if [[ "$INTERACTIVE" == "1" ]]; then
    info "$(msg runmode_bad "'$RUN_MODE'")"
    RUN_MODE="local"
  else
    die "$(msg runmode_bad "'$RUN_MODE'")"
  fi
done

log "$(msg configuring "$RUN_MODE")"

# ---------------------------------------------------------------------------
# Platform detection + engine selection
# ---------------------------------------------------------------------------
OS="$(uname -s)"
ARCH="$(uname -m)"
case "$OS/$ARCH" in
  Darwin/arm64)  PLAT="macOS arm64 (Apple Silicon)" ;;
  Darwin/x86_64) PLAT="macOS x86_64 (Intel)" ;;
  Linux/x86_64)  PLAT="Linux x86_64" ;;
  Linux/aarch64) PLAT="Linux aarch64" ;;
  *)             PLAT="$OS/$ARCH" ;;
esac

ENGINE="${ENGINE:-}"
if [[ "$RUN_MODE" == "docker" ]]; then
  ENGINE="cpu"   # Docker path is CPU-only by design
elif [[ "$RUN_MODE" == "local" ]]; then
  if [[ "$OS" != "Darwin" && "$OS" != "Linux" ]]; then
    die "$(msg platform_bad "$PLAT")"
  fi
  info "$(msg platform "$PLAT")"

  # ENGINE env override (existing behavior) wins over the GPU question.
  if [[ -n "$ENGINE" ]]; then
    case "$ENGINE" in
      mlx)
        if [[ "$OS" == "Darwin" && "$ARCH" == "arm64" ]]; then :; else
          info "$(msg engine_env_bad mlx "$PLAT")"
          ENGINE=""
        fi ;;
      cuda)
        if [[ "$OS" == "Linux" ]]; then
          if ! (have nvidia-smi && nvidia-smi >/dev/null 2>&1); then
            info "$(msg nvidia_missing)"
          fi
        else
          info "$(msg engine_env_bad cuda "$PLAT")"
          ENGINE=""
        fi ;;
      cpu) : ;;
      *) info "$(msg engine_bad "'$ENGINE'")"; ENGINE="" ;;
    esac
  fi

  # GPU yes/no → engine feasibility matrix.
  if [[ -z "$ENGINE" ]]; then
    USE_GPU="${USE_GPU:-}"
    if [[ -z "$USE_GPU" ]]; then
      if [[ "$OS" == "Darwin" && "$ARCH" == "arm64" ]]; then USE_GPU=1; else USE_GPU=0; fi
    else
      USE_GPU="$(norm_bool "$USE_GPU")"
    fi

    if [[ "$OS" == "Darwin" && "$ARCH" == "x86_64" ]]; then
      info "$(msg intel_mac_gpu)"
      ENGINE="cpu"
    elif [[ "$OS" == "Darwin" && "$ARCH" == "arm64" ]]; then
      ask_yes_no USE_GPU "$(msg gpu_q_mac)"
      if [[ "$USE_GPU" == "1" ]]; then ENGINE="mlx"; else ENGINE="cpu"; fi
    else
      # Linux
      ask_yes_no USE_GPU "$(msg gpu_q_linux)"
      if [[ "$USE_GPU" == "1" ]]; then
        if have nvidia-smi && nvidia-smi >/dev/null 2>&1; then
          info "$(msg nvidia_ok)"
          ENGINE="cuda"
        else
          info "$(msg nvidia_missing)"
          fallback=1
          ask_yes_no fallback "$(msg fallback_q)"
          if [[ "$fallback" == "1" ]]; then
            info "$(msg fallback_cpu)"
            ENGINE="cpu"
          else
            die "$(msg cancelled)"
          fi
        fi
      else
        ENGINE="cpu"
      fi
    fi
  fi

  case "$ENGINE" in
    mlx)  ENGINE_NOTE="$(msg mlx_note)" ;;
    cuda) ENGINE_NOTE="$(msg cuda_note)" ;;
    *)    ENGINE_NOTE="$(msg cpu_note)" ;;
  esac
  log "$(msg engine_sel "$ENGINE" "$ENGINE_NOTE")"
fi

# ---------------------------------------------------------------------------
# 3. Recognition language: ru | en | ru+en (auto)
# ---------------------------------------------------------------------------
WHISPER_LANGUAGE="$(printf '%s' "${WHISPER_LANGUAGE:-ru}" | tr '[:upper:]' '[:lower:]')"
[[ "$WHISPER_LANGUAGE" == "ru+en" ]] && WHISPER_LANGUAGE="auto"
WHISPER_ANS="$WHISPER_LANGUAGE"   # displayed/edited as ru|en|ru+en
[[ "$WHISPER_ANS" == "auto" ]] && WHISPER_ANS="ru+en"
while true; do
  ask_value WHISPER_ANS "$(msg whisper_q)"
  WHISPER_ANS="$(printf '%s' "$WHISPER_ANS" | tr '[:upper:]' '[:lower:]')"
  [[ "$WHISPER_ANS" == "ru+en" ]] && WHISPER_ANS="auto"
  case "$WHISPER_ANS" in
    ru|en|auto) WHISPER_LANGUAGE="$WHISPER_ANS"; break ;;
    *)
      if [[ "$INTERACTIVE" == "1" ]]; then
        info "$(msg whisper_bad "'$WHISPER_ANS'")"
        WHISPER_ANS="ru"
      else
        die "$(msg whisper_bad "'$WHISPER_ANS'")"
      fi ;;
  esac
done

# ---------------------------------------------------------------------------
# 4. Model size (default depends on the engine)
# ---------------------------------------------------------------------------
if [[ -z "${MODEL_SIZE:-}" ]]; then
  if [[ "$ENGINE" == "mlx" ]]; then MODEL_SIZE="large-v3-turbo"; else MODEL_SIZE="small"; fi
fi
VALID_MODEL_SIZES="tiny base small medium large-v3 large-v3-turbo"
while true; do
  ask_value MODEL_SIZE "$(msg model_q "${VALID_MODEL_SIZES// /, }")"
  model_ok=0
  for m in $VALID_MODEL_SIZES; do [[ "$MODEL_SIZE" == "$m" ]] && model_ok=1 && break; done
  if [[ "$model_ok" == "1" ]]; then break; fi
  if [[ "$INTERACTIVE" == "1" ]]; then
    info "$(msg model_bad_retry "'$MODEL_SIZE'")"
    MODEL_SIZE="small"
  else
    die "$(msg model_bad_die "'$MODEL_SIZE'" "$VALID_MODEL_SIZES")"
  fi
done

# ---------------------------------------------------------------------------
# 5. Remaining questions (ports, precache, start-now)
# ---------------------------------------------------------------------------
WEB_PORT="${WEB_PORT:-3000}"
API_PORT="${API_PORT:-3001}"
WORKER_PORT="${WORKER_PORT:-8765}"
PRECACHE_MODEL="${PRECACHE_MODEL:-1}"
START_SERVICES="${START_SERVICES:-1}"

if [[ "$RUN_MODE" == "local" ]]; then
  for pv in WEB_PORT API_PORT WORKER_PORT; do
    ask_value "$pv" "$(msg port_q "${pv%%_PORT*}")"
    [[ "${!pv}" =~ ^[0-9]+$ ]] || die "$(msg port_bad "$pv" "'${!pv}'")"
  done
  if [[ "$ENGINE" == "mlx" ]]; then
    ask_yes_no PRECACHE_MODEL "$(msg precache_q)"
  else
    PRECACHE_MODEL=0
    info "$(msg precache_skip_engine "$ENGINE")"
  fi
else
  ask_value WEB_PORT "$(msg port_q web)"
  [[ "$WEB_PORT" =~ ^[0-9]+$ ]] || die "$(msg port_bad WEB_PORT "'$WEB_PORT'")"
fi
ask_yes_no START_SERVICES "$(msg start_q)"

# ---------------------------------------------------------------------------
# Shared helpers for dependency installation
# ---------------------------------------------------------------------------
SUDO=""
run_sudo() { if [[ -n "$SUDO" ]]; then "$SUDO" "$@"; else "$@"; fi; }

detect_pkgmgr() { # sets PKGMGR or dies
  PKGMGR=""
  if have apt-get; then PKGMGR="apt-get"
  elif have dnf; then PKGMGR="dnf"
  elif have pacman; then PKGMGR="pacman"
  fi
  [[ -n "$PKGMGR" ]] || die "$(msg pkgmgr_missing)"
}

setup_sudo() {
  if [[ "$(id -u)" != "0" ]]; then
    have sudo || die "$(msg need_sudo)"
    SUDO="sudo"
  fi
}

python3_ok() {
  have python3 && python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null
}
node_ok() {
  have node && ver_ge "$(node -v | sed 's/^v//')" "22"
}

# Interpreter used to create worker/.venv. Stays plain "python3" everywhere
# except Intel macOS, where torch==2.2.2 (pinned in worker/requirements.txt)
# has macOS x86_64 wheels only for cp38–cp312 — there find_py311_312 below
# resolves Python 3.11/3.12 instead.
PYTHON_BIN="python3"

py_ver() { # py_ver <bin-or-path> → prints "X.Y.Z" (empty if not runnable)
  "$1" -c 'import sys; print("%d.%d.%d" % sys.version_info[:3])' 2>/dev/null || true
}

py_in_range() { # py_in_range <bin-or-path> → 0 if 3.11 <= version < 3.13
  local v
  v="$(py_ver "$1")"
  [[ -n "$v" ]] || return 1
  ver_ge "$v" "3.11" && ! ver_ge "$v" "3.13"
}

find_py311_312() { # sets PYTHON_BIN to a Python 3.11/3.12 interpreter if one
  # exists on PATH or under Homebrew prefixes (python@3.12, then python@3.11).
  local cand pref bin
  for cand in python3 python3.12 python3.11; do
    if have "$cand" && py_in_range "$cand"; then
      PYTHON_BIN="$(command -v "$cand")"
      return 0
    fi
  done
  if have brew; then
    for pref in "$(brew --prefix python@3.12 2>/dev/null || true)" \
                "$(brew --prefix python@3.11 2>/dev/null || true)"; do
      [[ -n "$pref" ]] || continue
      for bin in "$pref/bin/python3.12" "$pref/bin/python3.11" "$pref/bin/python3"; do
        if [[ -x "$bin" ]] && py_in_range "$bin"; then
          PYTHON_BIN="$bin"
          return 0
        fi
      done
    done
  fi
  return 1
}

verify_local_toolchain() {
  hash -r
  have ffmpeg  || die "$(msg still_missing ffmpeg)"
  have ffprobe || die "$(msg still_missing ffprobe)"
  if have python3; then
    python3_ok || die "$(msg python_old "$(python3 -V 2>&1 | awk '{print $2}')")"
  else
    die "$(msg still_missing python3)"
  fi
  node_ok || die "$(msg still_missing 'node >= 22')"
  (have corepack || have pnpm) || die "$(msg still_missing corepack/pnpm)"
}

# ---------------------------------------------------------------------------
# 6. Dependency checks and installation
# ---------------------------------------------------------------------------
log "$(msg step_deps)"

if [[ "$RUN_MODE" == "docker" ]]; then
  # --- Docker: CLI + compose plugin + daemon -------------------------------
  daemon_timeout=60
  if ! have docker || ! docker compose version >/dev/null 2>&1; then
    if [[ "$OS" == "Darwin" ]]; then
      consent=1
      ask_yes_no consent "$(msg docker_install_q 'brew install --cask docker')"
      [[ "$consent" == "1" ]] || die "$(msg declined) brew install --cask docker"
      have brew || die "$(msg brew_missing)"
      brew install --cask docker
      hash -r
    else
      detect_pkgmgr
      setup_sudo
      consent=1
      ask_yes_no consent "$(msg docker_install_q "$PKGMGR")"
      case "$PKGMGR" in
        apt-get) DOCKER_PKGS="docker.io docker-compose-v2" ;;
        dnf)     DOCKER_PKGS="docker-ce docker-compose-plugin" ;;
        pacman)  DOCKER_PKGS="docker docker-compose" ;;
      esac
      if [[ "$consent" != "1" ]]; then
        die "$(msg declined) $PKGMGR install $DOCKER_PKGS"
      fi
      info "$(msg sudo_note)"
      case "$PKGMGR" in
        apt-get) run_sudo apt-get update && run_sudo apt-get install -y $DOCKER_PKGS ;;
        dnf)     run_sudo dnf install -y $DOCKER_PKGS ;;
        pacman)  run_sudo pacman -Sy --noconfirm $DOCKER_PKGS ;;
      esac
      hash -r
    fi
  fi
  have docker || die "$(msg still_missing docker)"

  if ! docker info >/dev/null 2>&1; then
    if [[ "$OS" == "Darwin" ]]; then
      open -a Docker >/dev/null 2>&1 || true
      daemon_timeout=120
      log "$(msg docker_desktop_start "$daemon_timeout")"
    else
      if have systemctl; then
        info "$(msg docker_svc_note)"
        run_sudo systemctl enable --now docker >/dev/null 2>&1 \
          || run_sudo systemctl start docker >/dev/null 2>&1 || true
      fi
      log "$(msg docker_daemon_wait "$daemon_timeout")"
    fi
    deadline=$(( $(date +%s) + daemon_timeout ))
    while ! docker info >/dev/null 2>&1; do
      if (( $(date +%s) >= deadline )); then
        die "$(msg docker_dead "$USER")"
      fi
      sleep 2
    done
  fi
  if [[ "$OS" == "Linux" && -n "$SUDO" ]]; then
    info "$(msg docker_perm_warn "$USER")"
  fi
  info "docker $(docker --version 2>/dev/null | awk '{print $3}' | tr -d ','), $(docker compose version 2>/dev/null | head -n1)"

elif [[ "$OS" == "Darwin" ]]; then
  # --- macOS (Intel + Apple Silicon): Homebrew (as before) ------------------
  MISSING_BREW=()   # formulae to install via Homebrew

  have ffmpeg && have ffprobe || MISSING_BREW+=("ffmpeg")
  python3_ok || MISSING_BREW+=("python")
  node_ok || MISSING_BREW+=("node")
  # pnpm comes via corepack (bundled with Node). Missing corepack only matters
  # if node itself is fine — a brew node install ships corepack with it.
  if node_ok && ! have corepack && ! have pnpm; then
    MISSING_BREW+=("corepack")
  fi

  if [[ "${#MISSING_BREW[@]}" -gt 0 ]]; then
    log "$(msg deps_missing "${MISSING_BREW[*]}")"
    consent=1
    ask_yes_no consent "$(msg consent_brew)"
    [[ "$consent" == "1" ]] || die "$(msg declined)
       brew install ${MISSING_BREW[*]}"
    have brew || die "$(msg brew_missing)"
    brew install "${MISSING_BREW[@]}"
    hash -r
  fi
  verify_local_toolchain

  # Intel macOS only: the generic >=3.11 check above accepts Python 3.13+, but
  # torch==2.2.2/torchaudio==2.2.2 in worker/requirements.txt have macOS
  # x86_64 wheels only for cp38–cp312 — resolve (or install, with consent) a
  # 3.11/3.12 interpreter for the venv here, before pip can fail later.
  if [[ "$ARCH" == "x86_64" ]]; then
    info "$(msg intel_py_notice)"
    if ! find_py311_312; then
      consent=1
      ask_yes_no consent "$(msg intel_py_consent)"
      [[ "$consent" == "1" ]] || die "$(msg declined) brew install python@3.12"
      have brew || die "$(msg brew_missing)"
      brew install python@3.12
      hash -r
      if ! find_py311_312; then
        sys_py_ver="$(py_ver python3)"
        die "$(msg intel_py_die "${sys_py_ver:-unknown}")"
      fi
    fi
    info "$(msg intel_py_found "$PYTHON_BIN ($(py_ver "$PYTHON_BIN"))")"
  fi

else
  # --- Linux native: apt-get / dnf / pacman --------------------------------
  detect_pkgmgr
  PKGS=""
  NEED_NODESOURCE=0
  NEED_COREPACK=0

  have ffmpeg && have ffprobe || PKGS="$PKGS ffmpeg"
  if ! have python3; then
    case "$PKGMGR" in
      apt-get) PKGS="$PKGS python3 python3-venv" ;;
      dnf)     PKGS="$PKGS python3 python3-pip" ;;
      pacman)  PKGS="$PKGS python" ;;
    esac
  elif ! python3_ok; then
    die "$(msg python_old "$(python3 -V 2>&1 | awk '{print $2}')")"
  fi
  if ! node_ok; then
    if [[ "$PKGMGR" == "pacman" ]]; then
      PKGS="$PKGS nodejs npm"
    else
      NEED_NODESOURCE=1   # distro node is typically too old; use NodeSource 22.x
    fi
  elif ! have corepack && ! have pnpm; then
    NEED_COREPACK=1
  fi

  if [[ -n "$PKGS" || "$NEED_NODESOURCE" == "1" || "$NEED_COREPACK" == "1" ]]; then
    MISSING_DESC="$(printf '%s' "$PKGS" | sed 's/^ *//')"
    [[ "$NEED_NODESOURCE" == "1" ]] && MISSING_DESC="$MISSING_DESC nodejs-22 (NodeSource)"
    [[ "$NEED_COREPACK" == "1" ]]   && MISSING_DESC="$MISSING_DESC corepack"
    log "$(msg deps_missing "$MISSING_DESC")"
    consent=1
    ask_yes_no consent "$(msg consent_pkg)"
    if [[ "$consent" != "1" ]]; then
      die "$(msg declined) $PKGMGR install $PKGS (node >= 22, corepack)"
    fi
    setup_sudo
    info "$(msg sudo_note)"
    if [[ -n "$PKGS" ]]; then
      case "$PKGMGR" in
        apt-get) run_sudo apt-get update && run_sudo apt-get install -y $PKGS ;;
        dnf)     run_sudo dnf install -y $PKGS ;;
        pacman)  run_sudo pacman -Sy --noconfirm $PKGS ;;
      esac
    fi
    if [[ "$NEED_NODESOURCE" == "1" ]] && ! node_ok; then
      hash -r
      if [[ "$PKGMGR" == "apt-get" ]]; then
        if [[ -n "$SUDO" ]]; then
          curl -fsSL https://deb.nodesource.com/setup_22.x | $SUDO -E bash -
        else
          curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
        fi
        run_sudo apt-get install -y nodejs
      elif [[ "$PKGMGR" == "dnf" ]]; then
        if [[ -n "$SUDO" ]]; then
          curl -fsSL https://rpm.nodesource.com/setup_22.x | $SUDO bash -
        else
          curl -fsSL https://rpm.nodesource.com/setup_22.x | bash -
        fi
        run_sudo dnf install -y nodejs
      fi
    fi
    hash -r
    if ! have corepack && ! have pnpm && node_ok; then
      run_sudo npm install -g corepack
      hash -r
    fi
  fi
  verify_local_toolchain
fi

# ---------------------------------------------------------------------------
# Local-only toolchain: pnpm runner + installs + .env
# ---------------------------------------------------------------------------
if [[ "$RUN_MODE" == "local" ]]; then
  # pnpm runner: bare `pnpm`/corepack shims can refuse the packageManager pin
  # in web/package.json, so invoke corepack explicitly with the pinned version
  # — deterministic, and it needs no globally installed pnpm.
  # (Same approach is used in start.sh.)
  export COREPACK_ENABLE_DOWNLOAD_PROMPT=0   # never block on corepack's y/n prompt
  PNPM_VERSION="$(node -p "require('./web/package.json').packageManager?.split('@')[1] ?? ''" 2>/dev/null || true)"
  [[ -n "${PNPM_VERSION:-}" ]] || PNPM_VERSION="10.18.1"
  if have corepack; then
    PNPM=(corepack "pnpm@${PNPM_VERSION}")
  else
    PNPM=(pnpm)
  fi
  info "$(msg toolchain) node $(node -v), ${PNPM[*]} $("${PNPM[@]}" --version), $(basename "$PYTHON_BIN") $("$PYTHON_BIN" -V 2>&1 | awk '{print $2}'), ffmpeg $(ffmpeg -version 2>/dev/null | head -n1 | awk '{print $3}')"

  # --- Worker: Python venv + dependencies ----------------------------------
  log "$(msg step_worker)"
  if [[ ! -x worker/.venv/bin/python ]]; then
    "$PYTHON_BIN" -m venv worker/.venv
    info "$(msg venv_created)"
  else
    # Intel macOS: a venv built with Python >= 3.13 cannot install
    # torch==2.2.2. Never delete user data automatically — ask to remove it.
    if [[ "$OS" == "Darwin" && "$ARCH" == "x86_64" ]]; then
      venv_py_ver="$(py_ver worker/.venv/bin/python)"
      if [[ -n "$venv_py_ver" ]] && ver_ge "$venv_py_ver" "3.13"; then
        die "$(msg venv_too_new_die "$venv_py_ver")"
      fi
    fi
    info "$(msg venv_reused)"
  fi
  if [[ "$OS" == "Linux" ]]; then
    # requirements.txt only pins torch for Darwin; on Linux install it first
    # (mirrors worker/Dockerfile: CPU wheel from the pytorch CPU index, or the
    # default CUDA build + pip cuBLAS/cuDNN wheels for the cuda engine).
    if [[ "$ENGINE" == "cpu" ]]; then
      log "$(msg torch_cpu_step)"
      worker/.venv/bin/pip install --quiet torch==2.8.0 torchaudio==2.8.0 \
        --index-url https://download.pytorch.org/whl/cpu
    elif [[ "$ENGINE" == "cuda" ]]; then
      log "$(msg cuda_deps_step)"
      worker/.venv/bin/pip install --quiet torch==2.8.0 torchaudio==2.8.0 \
        nvidia-cublas-cu12 'nvidia-cudnn-cu12==9.*'
    fi
  fi
  worker/.venv/bin/pip install --quiet -r worker/requirements.txt

  # --- API: node modules + TypeScript build --------------------------------
  log "$(msg step_api)"
  if [[ -d api/node_modules ]]; then
    info "$(msg api_reused)"
  else
    npm --prefix api ci
  fi
  npm --prefix api run build

  # --- Web: pnpm install + Next.js build (API_ORIGIN baked at build time) ---
  log "$(msg step_web)"
  "${PNPM[@]}" --dir web install --frozen-lockfile
  API_ORIGIN="http://127.0.0.1:${API_PORT}" NEXT_TELEMETRY_DISABLED=1 "${PNPM[@]}" --dir web build

  # --- Runtime state dirs + .env consumed by start.sh -----------------------
  log "$(msg step_env)"
  mkdir -p .data/jobs .data/logs .data/run
  cat > .env <<EOF
# Generated by setup.sh on $(date '+%Y-%m-%d %H:%M:%S'). Consumed by start.sh.
# See .env.example for documentation of each variable.
RUN_MODE=local
WEB_PORT=${WEB_PORT}
API_PORT=${API_PORT}
WORKER_PORT=${WORKER_PORT}
ENGINE=${ENGINE}
MODEL_SIZE=${MODEL_SIZE}
WHISPER_LANGUAGE=${WHISPER_LANGUAGE}
API_ORIGIN=http://127.0.0.1:${API_PORT}
EOF
  chmod 600 .env

  # --- Optional: pre-download Whisper weights into ~/.cache/huggingface -----
  if [[ "$ENGINE" == "mlx" ]]; then
    if [[ "$PRECACHE_MODEL" == "1" ]]; then
      log "$(msg precache_step "mlx-community/whisper-${MODEL_SIZE}")"
      HF_HUB_DISABLE_TELEMETRY=1 worker/.venv/bin/python -c \
        "from huggingface_hub import snapshot_download; snapshot_download(repo_id='mlx-community/whisper-${MODEL_SIZE}')"
    else
      info "$(msg precache_skip_env)"
    fi
  fi

  # --- Done — optionally hand over to start.sh ------------------------------
  echo
  log "$(msg setup_done)"
  info "$(msg open_url "http://127.0.0.1:${WEB_PORT}")"
  if [[ "$START_SERVICES" == "1" ]]; then
    exec "$ROOT/start.sh"
  else
    info "$(msg start_later)"
  fi

else
  # ---------------------------------------------------------------------------
  # Docker mode: .env (compose interpolates MODEL_SIZE/WHISPER_LANGUAGE/WEB_PORT
  # from it) + optional build/up/health-poll. Weights live in the model-cache
  # volume and download on the first job — no precache step here.
  # ---------------------------------------------------------------------------
  log "$(msg step_env)"
  mkdir -p .data/logs
  cat > .env <<EOF
# Generated by setup.sh on $(date '+%Y-%m-%d %H:%M:%S'). Consumed by start.sh /
# stop.sh and used by docker compose for variable interpolation.
RUN_MODE=docker
WEB_PORT=${WEB_PORT}
MODEL_SIZE=${MODEL_SIZE}
WHISPER_LANGUAGE=${WHISPER_LANGUAGE}
EOF
  chmod 600 .env
  info "Whisper weights are not committed to git: they download into the compose model-cache volume on the first job."

  echo
  log "$(msg setup_done)"
  if [[ "$START_SERVICES" == "1" ]]; then
    log "$(msg compose_up)"
    docker compose up --build -d
    DOCKER_HEALTH_TIMEOUT="${DOCKER_HEALTH_TIMEOUT:-300}"
    log "$(msg compose_health "$WEB_PORT" "$DOCKER_HEALTH_TIMEOUT")"
    deadline=$(( $(date +%s) + DOCKER_HEALTH_TIMEOUT ))
    until curl -fsS -m 3 -o /dev/null "http://127.0.0.1:${WEB_PORT}/api/health" 2>/dev/null; do
      if (( $(date +%s) >= deadline )); then
        echo
        docker compose ps >&2 || true
        die "$(msg compose_dead)"
      fi
      sleep 3
    done
    info "$(msg compose_healthy)"
    info "$(msg open_url "http://127.0.0.1:${WEB_PORT}")"
    info "$(msg compose_logs_hint)"
  else
    info "$(msg docker_start_later)"
  fi
fi
