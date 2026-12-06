[English](README.md) | **Русский**

> [!IMPORTANT]
> **У этого гайда появился преемник:** [strata-qwen4-gfx906-ubuntu26-guide](https://github.com/stopcrim007-dot/strata-qwen4-gfx906-ubuntu26-guide) запускает **Qwen4-35B-A3B (UD-Q4_K_XL)** на том же стенде 2× MI50 — 100% экспертов резидентно в 32 ГБ HBM2, нативный MTP, GPU-зрение, контекст 131K, 63–85 tok/s. Хост-часть (Ubuntu 26.04, Distrobox, ROCm 6.0.2) не изменилась.

# Развёртывание локальной ИИ-станции на 2× AMD Radeon Instinct MI50 16 ГБ (`gfx906`, перешитый BIOS) + Ubuntu 26.04

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
![ROCm 6.0.2](https://img.shields.io/badge/ROCm-6.0.2-990000.svg)
![GPU 2x MI50 gfx906](https://img.shields.io/badge/GPU-2x_MI50_gfx906-760902.svg)
![Ubuntu 26.04](https://img.shields.io/badge/Ubuntu-26.04-E95420.svg?logo=ubuntu&logoColor=white)

Практическое руководство по запуску стека **Strata** (`Qwen3.8-Flash-Next IQ3_XXS` + `DFlash2` + `strata-vision` CPU AVX2), **Strata Manager**, а также **Hermes Agent** и **Hermes Desktop** на связке из двух AMD Radeon Instinct MI50 16 ГБ (`gfx906` / Vega 20, перешитый BIOS, лимит 190 Вт) под управлением Ubuntu 26.04.

> [!NOTE]
> **Проверено на реальном железе:** 26 ноября 2026 г.

---

## Архитектура и железо

* **Хост-ОС:** Ubuntu 26.04 LTS
* **Железо:** 2× AMD Radeon Instinct MI50 16 ГБ (`gfx906` / Vega 20, перешитый BIOS, лимит 190 Вт — 32 ГБ HBM2 суммарно), CPU Intel Core i7-13700HX (инженерный образец), 64 ГБ DDR4-2400, материнская плата MSI PRO B760-P DDR4 II
* **Вычислительный стек:** ROCm 6.0.2, изолированный внутри контейнера Distrobox с Ubuntu 22.04
* **Стек инференса:** Strata (сборка из исходников под `gfx906` + тюнинг `hipBLASLt`) + Strata Manager + Hermes Agent & Hermes Desktop

### Почему выбрана такая схема?
ROCm 6.0.2 официально требует Ubuntu 22.04, а готовые релизы Strata (AppImage и инсталляторы) не содержат ядер под архитектуру `gfx906`. Изоляция ROCm 6.0.2 в контейнере Distrobox и ручная сборка движка позволяют разместить **15 251 из 24 576 экспертов MoE** в 32 ГБ HBM2 (`~15.3 + ~15.9 ГБ` на двух картах) со спекулятивным декодированием `DFlash2` и энкодером зрения на CPU.

---

## Системные требования

* **Место на диске:** минимум **85 ГБ** свободного места (`~71 ГБ` под шарды основной модели, `~1.5 ГБ` под `mmproj` и `DFlash2`, `~10 ГБ` под контейнер Ubuntu 22.04 + ROCm).
* **Процессор:** x86_64 с поддержкой инструкций AVX2 (для работы `strata-vision` без расхода видеопамяти).
* **Видеокарты:** 2× AMD Radeon Instinct MI50 16 ГБ (`gfx906`); подойдёт любая карта Vega 20 (`gfx906`): Radeon Pro VII, Radeon VII, Instinct MI50/MI60.

---

## Пошаговая установка

### Этап 0. Подготовка хоста (Ubuntu 26.04)

> [!WARNING]
> **ROCm на хост не ставится** — он живёт исключительно внутри контейнера.

Если пакеты ROCm ранее были установлены на хост, удалите их:

```bash
sudo apt purge -y 'rocm*' 'hip*' 'hsa*' 'amdgpu*'
sudo rm -f /etc/apt/sources.list.d/rocm.list /etc/apt/sources.list.d/amdgpu.list
```

Установите базовые пакеты и инструменты контейнеризации на хосте:

```bash
sudo apt update
sudo apt install -y git curl wget cmake ninja-build g++ python3-venv python3-pip \
  python3-regex python3-jinja2 podman distrobox nodejs npm nvtop
```

---

### Этап 1. Контейнер Ubuntu 22.04 с ROCm 6.0.2

> [!NOTE]
> `distrobox` поверх `podman` по умолчанию пробрасывает устройства `/dev/kfd` и `/dev/dri` внутрь контейнера (`label=disable`, `apparmor=unconfined`, `unmask=all`). Дополнительные флаги `--device` или `--security-opt` не требуются.

На **хосте** создайте контейнер и войдите в него:

```bash
distrobox create --name rocm6-ubuntu22 --image docker.io/library/ubuntu:22.04
distrobox enter rocm6-ubuntu22
```

**Внутри контейнера** установите ROCm 6.0.2 и HIP SDK:

```bash
sudo apt update && sudo apt install -y wget sudo
wget https://repo.radeon.com/amdgpu-install/6.0.2/ubuntu/jammy/amdgpu-install_6.0.60002-1_all.deb
sudo apt install -y ./amdgpu-install_6.0.60002-1_all.deb
sudo apt update
sudo amdgpu-install --usecase=rocm,hiplibsdk --no-dkms -y
sudo apt install -y rocm-hip-sdk rocminfo rocm-smi-lib cmake ninja-build g++

echo 'export PATH=$PATH:/opt/rocm-6.0.2/bin' >> ~/.bashrc
echo 'export LD_LIBRARY_PATH=$LD_LIBRARY_PATH:/opt/rocm-6.0.2/lib' >> ~/.bashrc
source ~/.bashrc

# Проверка: контейнер видит обе видеокарты как gfx906
rocminfo | grep -E "gfx906"
```

---

### Этап 2. Сборка движка Strata под `gfx906` (внутри контейнера)

На **хосте** (домашний каталог автоматически проброшен в контейнер):

```bash
mkdir -p "$HOME/ai"
git clone https://github.com/Niko1221/Strata.git "$HOME/ai/Strata"
```

**Внутри контейнера** (`distrobox enter rocm6-ubuntu22`):

```bash
cd "$HOME/ai/Strata"

cmake -G Ninja -S engine -B build-hip \
  -DCMAKE_BUILD_TYPE=Release \
  -DSTRATA_ENABLE_HIP=OFF \
  -DSTRATA_HIP_GFX906=ON \
  -DSTRATA_ENABLE_CUDA=OFF \
  -DCMAKE_HIP_ARCHITECTURES=gfx906 \
  -DCMAKE_C_COMPILER=/opt/rocm-6.0.2/llvm/bin/clang \
  -DCMAKE_CXX_COMPILER=/opt/rocm-6.0.2/llvm/bin/clang++ \
  -DCMAKE_HIP_COMPILER=/opt/rocm-6.0.2/llvm/bin/clang++ \
  -DCMAKE_PREFIX_PATH=/opt/rocm-6.0.2

cmake --build build-hip -j"$(nproc)"
cp build-hip/strata build-hip/strata-device terminal/engine/

# Одноразовый тюнинг hipBLASLt под gfx906 (генерирует terminal/tools/hip/gfx906-hipblaslt-600.txt):
cmake --build build-hip --target tune_hipblaslt -j"$(nproc)"
CASES=$(awk 'NR>2 {printf " --case %s,%s,%s,%s,%s", $1, $5, $2, $3, $4}' terminal/tools/hip/gfx1100-hipblaslt-100200.txt)
./build-hip/tune_hipblaslt $CASES --tuning-out terminal/tools/hip/gfx906-hipblaslt-600.txt
```

Готовая сборка описывается файлом `terminal/engine/BUILD.json`:
`{"backend":"hip","archs":["gfx906"],"lib_dirs":["/opt/rocm-6.0.2/lib"],...}`

Выйдите из контейнера (`exit`), чтобы вернуться на хост.

---

### Этап 3. Окружение Strata и энкодер зрения на хосте

Выполните на **хосте**:

```bash
mkdir -p "$HOME/ai/Strata-data/models/IQ3_XXS" "$HOME/ai/Strata-data/dflash2"

# 1. Виртуальное окружение .venv с доступом к системным python3-regex и python3-jinja2
rm -rf "$HOME/ai/Strata/terminal/.venv"
python3 -m venv --system-site-packages "$HOME/ai/Strata/terminal/.venv"
"$HOME/ai/Strata/terminal/.venv/bin/python" -c "import regex, jinja2; print('OK: regex & jinja2 доступны')"

# 2. Сборка нативного энкодера зрения strata-vision (CPU AVX2, видеопамять не тратит)
cd "$HOME/ai/Strata/terminal"
cmake -S tools/vision -B build-vision -DCMAKE_BUILD_TYPE=Release -DSTRATA_PORTABLE=OFF
cmake --build build-vision --target strata-vision -j"$(nproc)"
cp build-vision/bin/strata-vision "$HOME/ai/Strata/terminal/engine/strata-vision"
chmod +x "$HOME/ai/Strata/terminal/engine/strata-vision"
```

---

### Этап 4. Скачивание моделей и драфтера

#### 4.1 Основная модель (`Qwen3.8-Flash-Next IQ3_XXS`, ~71 ГБ)
Шард 1 (`44 ГБ`) подаётся как `--native`, шард 2 (`27 ГБ`) — как `--ple-gguf`.

```bash
HF_ENDPOINT="https://huggingface.co"
# Опциональное зеркало при проблемах с доступом к Hugging Face:
# HF_ENDPOINT="https://hf-mirror.com"

BASE="$HF_ENDPOINT/ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF/resolve/main/IQ3_XXS"
D="$HOME/ai/Strata-data/models/IQ3_XXS"

for part in 00001 00002; do
  F="Qwen3.8-Flash-Next-GSQ-RCO-IQ3_XXS-${part}-of-00002.gguf"
  curl -L --fail -C - -o "$D/$F" "$BASE/$F"
done

# Проверка контрольных сумм:
( cd "$D" && sha256sum -c <<'EOF'
219ea929900dfa9ef091f3aa473fdba6874b65fcb36526d7d851ac9e95856d15  Qwen3.8-Flash-Next-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf
316b46f3a2dbd68c900f43136ab9449f9dcc3725dfd8c794847c204bc161e113  Qwen3.8-Flash-Next-GSQ-RCO-IQ3_XXS-00002-of-00002.gguf
EOF
)
```

#### 4.2 Проектор зрения (`mmproj-F16.gguf`, ~863 МБ)

```bash
HF_ENDPOINT="https://huggingface.co"
# HF_ENDPOINT="https://hf-mirror.com"

curl -L --fail -C - -o "$HOME/ai/Strata-data/models/IQ3_XXS/mmproj-F16.gguf" \
  "$HF_ENDPOINT/unsloth/Qwen3.8-Flash-Next-GGUF/resolve/main/mmproj-F16.gguf"
```

#### 4.3 DFlash2, `draft_vocab` и `expert-profile`
* **Ручная загрузка не требуется:** `~/ai/Strata-data/dflash2/qwen3.8-flash-next-dflash2.q4_0.pack` (~500 МБ) Strata / Strata Manager скачивает автоматически при первом запуске с `--draft dflash2`.
* Файлы `draft_vocab_cyrillic.bin`, остальные `draft_vocab_*.bin` и `expert-profile*.bin` уже находятся в репозитории Strata (`terminal/data/`).

#### 4.4 (Опционально) Ручная сборка pack-каталога `iq3_xxs`
При импорте установки в Strata Manager pack формируется автоматически. Для ручного создания (требует `numpy` внутри `.venv`):

```bash
"$HOME/ai/Strata/terminal/.venv/bin/python" "$HOME/ai/Strata/terminal/tools/iq_pack.py" \
  --gguf "$HOME/ai/Strata-data/models/IQ3_XXS/Qwen3.8-Flash-Next-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf" \
  --out "$HOME/ai/Strata-data/packs/iq3_xxs"
```

---

### Этап 5. Умная обёртка движка (`engine/strata`)

Собранный ROCm-бинарник переименовывается в `strata.bin`, а на его место ставится скрипт-обёртка для прозрачного запуска внутри Distrobox с подстановкой параметров двух видеокарт, `DFlash2` и `--vision`.

> [!TIP]
> Скопируйте готовый файл `scripts/strata-wrapper.sh` из этого репозитория.

```bash
STRATA_ENGINE_DIR="$HOME/ai/Strata/terminal/engine"

# Бэкап оригинального бинарника
if [ ! -f "$STRATA_ENGINE_DIR/strata.bin" ]; then
  mv "$STRATA_ENGINE_DIR/strata" "$STRATA_ENGINE_DIR/strata.bin"
fi

cp scripts/strata-wrapper.sh "$STRATA_ENGINE_DIR/strata"
chmod +x "$STRATA_ENGINE_DIR/strata"
```

> [!IMPORTANT]
> **Особенности работы обёртки:**
> 1. Инъекция флагов (`--gpu 0,1`, `--draft dflash2`, `--spec 6`, `--vision`) срабатывает **только** при запуске с `--serve` (именно так движок поднимает Strata Manager).
> 2. Обёртка вырезает из аргументов GUI/JSON параметры `--spec`, `--gpu`, `--draft*` и подставляет свои (`--spec 6`).
> 3. Фильтр ожидает формат «флаг пробел значение» (`--gpu 0,1`), синтаксис через `=` (`--gpu=0,1`) не поддерживается.

---

### Этап 6. Установка и настройка Strata Manager

```bash
# 1. Установка свежего .deb релиза Strata Manager с GitHub
mkdir -p "$HOME/ai/strata-manager-pkg" && cd "$HOME/ai/strata-manager-pkg"
DEB_URL=$(curl -s -H 'User-Agent: Mozilla/5.0' \
  https://api.github.com/repos/hongfaqiu/strata-manager/releases/latest | \
  python3 -c '
import json, sys
data = json.load(sys.stdin)
for a in data.get("assets", []):
    name = a.get("name", "")
    if name.endswith("_amd64.deb") and "Server" not in name:
        print(a["browser_download_url"]); break
')
curl -L -o strata-manager.deb "$DEB_URL"
sudo apt install -y ./strata-manager.deb

# 2. Общие пути в ~/.config/strata/settings.json и патчинг JSON-конфигов модели
python3 scripts/patch-configs.py

# 3. Создание ярлыка на Рабочий стол
DESKTOP_DIR=$(xdg-user-dir DESKTOP 2>/dev/null || echo "$HOME/Desktop")
test -d "$HOME/Рабочий стол" && DESKTOP_DIR="$HOME/Рабочий стол"
SRC_DESKTOP=$(find /usr/share/applications -iname "*strata*" | head -n 1)
if [ -n "$SRC_DESKTOP" ]; then
  cp "$SRC_DESKTOP" "$DESKTOP_DIR/Strata-Manager.desktop"
  chmod +x "$DESKTOP_DIR/Strata-Manager.desktop"
fi
```

> [!WARNING]
> **Никогда не нажимайте «Repair» или «Обновить движок» в Strata Manager.** Панель перезапишет кастомную обёртку `engine/strata` стандартным бинарником без поддержки `gfx906`. Если это произошло случайно, восстановите обёртку из Этапа 5 (оригинальный скомпилированный ROCm-бинарник остаётся лежать как `engine/strata.bin`).

---

### Этап 7. Hermes Agent и Hermes Desktop

#### 7.1 Установка Hermes Agent

```bash
wget -qO - https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh | bash
```

#### 7.2 Подключение к локальному серверу Strata
Создайте `~/.hermes/config.yaml` (если файл уже существует и содержит телеметрию или другие настройки, **не перезаписывайте его целиком** — добавьте или отредактируйте только блок `model:`):

```yaml
model:
  provider: custom
  default: qwen3.8-flash-next-iq3_xxs
  base_url: http://127.0.0.1:8080/v1
  api_key: strata
```

#### 7.3 Установка `pnpm` (и опциональные зеркала)

```bash
sudo npm install -g pnpm
```

*(Опционально)* При медленной загрузке пакетов npm/Electron можно настроить зеркала:
```bash
mkdir -p "$HOME/.config/pnpm" "$HOME/.hermes/hermes-agent"
printf 'registry=https://registry.npmmirror.com\nelectron_mirror=https://npmmirror.com/mirrors/electron/\nelectron_builder_binaries_mirror=https://npmmirror.com/mirrors/electron-builder-binaries/\n' | \
  tee "$HOME/.npmrc" "$HOME/.hermes/hermes-agent/.npmrc" "$HOME/.config/pnpm/rc" > /dev/null
```

#### 7.4 Сборка Hermes Desktop и отвязанный ярлык
В Ubuntu 26.04 Electron требует флаг `--no-sandbox`, а интерактивная оболочка внутри Desktop требует отвязки от управляющего терминала (`setsid -f`, иначе процесс получит `SIGTTIN`):

```bash
mkdir -p "$HOME/.hermes/logs"
hermes desktop --build-only

cp scripts/launch-desktop.sh "$HOME/.hermes/launch-desktop.sh"
chmod +x "$HOME/.hermes/launch-desktop.sh"

DESKTOP_DIR=$(xdg-user-dir DESKTOP 2>/dev/null || echo "$HOME/Desktop")
test -d "$HOME/Рабочий стол" && DESKTOP_DIR="$HOME/Рабочий стол"
cp "$HOME/.local/share/applications/com.nousresearch.hermes.desktop" "$DESKTOP_DIR/Hermes-Desktop.desktop"

for f in "$HOME/.local/share/applications/com.nousresearch.hermes.desktop" "$DESKTOP_DIR/Hermes-Desktop.desktop"; do
  if [ -f "$f" ]; then
    sed -i "s|^Exec=.*|Exec=$HOME/.hermes/launch-desktop.sh %U|" "$f"
    chmod +x "$f"
  fi
done
```

---

### Этап 8. Финальная активация и проверки

1. **Ярлыки на рабочем столе:** правый клик по `Strata-Manager.desktop` и `Hermes-Desktop.desktop` → **«Разрешить запуск» (Allow Launching)**.
2. **Ежедневный порядок запуска:**
   1. Убедитесь, что порт `8080` свободен (`ss -ltnp | grep 8080` ничего не выводит).
   2. Откройте **Strata Manager** → нажмите **«Запустить»** в карточке `qwen3.8-flash-next-iq3_xxs` (панель поднимет обе MI50 с загрузкой `≈15.3` и `≈15.9 ГБ`).
   3. Запустите **Hermes Desktop** (или используйте встроенный чат во вкладке «Беседа» в Manager).
3. **Команды проверки после запуска:**

```bash
ss -ltnp | grep 8080                                    # Должен слушать serve.server
curl -s http://127.0.0.1:8080/v1/models                 # JSON со списком моделей (HTTP 200)
distrobox ls                                            # Контейнер rocm6-ubuntu22 в статусе Up
distrobox enter rocm6-ubuntu22 -- rocminfo | grep gfx906 # Обе видеокарты видны
```

---

## Известные ограничения и устранение неполадок

* **Нефиксированный хэш `DFlash2`:** Strata переупаковывает дообученный драфтер от релиза к релизу (подробнее в `terminal/data/dflash2-tuned/NOTICE.md`), поэтому фиксированный SHA-256 не указывается.
* **Занятый порт `8080`:** Если Manager сообщает о занятом порте, проверьте зависшие процессы через `ss -ltnp | grep 8080` перед повторным запуском.
* **Ручной запуск `iq_pack.py`:** Скрипт `tools/iq_pack.py` требует `numpy` — при ручной сборке pack-файлов установите его отдельно: `"$HOME/ai/Strata/terminal/.venv/bin/pip" install numpy`.

---

## Реальные замеры скорости (на контексте ~63K токенов)

Замеры выполнены на связке 2× AMD Radeon Instinct MI50 (`gfx906`, 32 ГБ HBM2 суммарно) + 64 ГБ DDR4-2400 с моделью `Qwen3.8-Flash-Next IQ3_XXS` + `DFlash2` (`--spec 6`):

| Метрика | Измеренный диапазон | Примечание |
| :--- | :--- | :--- |
| **Скорость генерации (`Output`)** | **27.1 – 54.6 t/s** | В среднем ~35–44 t/s на контексте 48K–63K токенов |
| **Обработка промпта (`Input`)** | **116 – 399 t/s** | Высокий уровень переиспользования KV-кэша (~98% на 61K токенов) |
| **Попадание экспертов в VRAM** | **88.0% – 94.5%** | +47% – +56% эффективность подкачки по PCIe |
| **Температура GPU** | **67 °C** | При длительной многошаговой агентской нагрузке |

![Мониторинг Strata Manager на контексте 63K токенов](assets/benchmark-63k.png)
