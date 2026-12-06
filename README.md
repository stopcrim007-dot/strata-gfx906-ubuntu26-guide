**English** | [Русский](README.ru.md)

> [!IMPORTANT]
> **This guide has a successor:** [strata-qwen4-gfx906-ubuntu26-guide](https://github.com/stopcrim007-dot/strata-qwen4-gfx906-ubuntu26-guide) runs **Qwen4-35B-A3B (UD-Q4_K_XL)** on the same 2× MI50 rig — 100% expert residency in 32 GB HBM2, native MTP, GPU vision, 131K context, 63–85 tok/s decode. The host-side setup (Ubuntu 26.04, Distrobox, ROCm 6.0.2) is identical.

# Deploying a Local AI Workstation on Dual AMD Radeon Instinct MI50 16 GB (`gfx906`, flashed BIOS) + Ubuntu 26.04

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
![ROCm 6.0.2](https://img.shields.io/badge/ROCm-6.0.2-990000.svg)
![GPU 2x MI50 gfx906](https://img.shields.io/badge/GPU-2x_MI50_gfx906-760902.svg)
![Ubuntu 26.04](https://img.shields.io/badge/Ubuntu-26.04-E95420.svg?logo=ubuntu&logoColor=white)

A complete, production-tested runbook for running **Strata** (`Qwen3.8-Flash-Next IQ3_XXS` + `DFlash2` + `strata-vision` CPU AVX2), **Strata Manager**, and **Hermes Agent / Hermes Desktop** on legacy AMD Vega 20 (`gfx906`) GPUs under Ubuntu 26.04.

> [!NOTE]
> **Verified on live hardware:** November 26, 2026.

---

## Architecture & Hardware

* **Host OS:** Ubuntu 26.04 LTS
* **Hardware:** 2× AMD Radeon Instinct MI50 16 GB (`gfx906` / Vega 20, flashed BIOS, 190 W power limit — 32 GB HBM2 total), Intel Core i7-13700HX (engineering sample) CPU, 64 GB DDR4-2400, MSI PRO B760-P DDR4 II motherboard
* **Compute Stack:** ROCm 6.0.2 isolated inside an Ubuntu 22.04 Distrobox container
* **Inference Stack:** Strata (compiled from source for `gfx906` with `hipBLASLt` tuning) + Strata Manager + Hermes Agent & Hermes Desktop

### Why This Setup?
Official ROCm 6.0.2 requires Ubuntu 22.04, and prebuilt Strata releases (AppImage/installers) do not include `gfx906` kernels. By isolating ROCm 6.0.2 inside a Distrobox container and building Strata from source with `gfx906` flags, this setup loads **15,251 out of 24,576 MoE experts** directly into 32 GB HBM2 (`~15.3 GB + ~15.9 GB` across both cards) with `DFlash2` speculative decoding and CPU-offloaded vision.

---

## System Requirements

* **Disk Space:** At least **85 GB** free space (`~71 GB` for model shards, `~1.5 GB` for `mmproj` and `DFlash2`, `~10 GB` for the Ubuntu 22.04 + ROCm container).
* **CPU:** x86_64 with AVX2 support (for `strata-vision`).
* **GPU:** Dual AMD Radeon Instinct MI50 16 GB (`gfx906`); any Vega 20 card works: Radeon Pro VII, Radeon VII, Instinct MI50/MI60.

---

## Step-by-Step Deployment

### Step 0. Host Preparation (Ubuntu 26.04)

> [!WARNING]
> **Do NOT install ROCm on the Ubuntu 26.04 host.** ROCm lives strictly inside the container.

If ROCm packages were previously installed on the host, purge them first:

```bash
sudo apt purge -y 'rocm*' 'hip*' 'hsa*' 'amdgpu*'
sudo rm -f /etc/apt/sources.list.d/rocm.list /etc/apt/sources.list.d/amdgpu.list
```

Install required host dependencies and container tools:

```bash
sudo apt update
sudo apt install -y git curl wget cmake ninja-build g++ python3-venv python3-pip \
  python3-regex python3-jinja2 podman distrobox nodejs npm nvtop
```

---

### Step 1. Create Ubuntu 22.04 Container with ROCm 6.0.2

> [!NOTE]
> `distrobox` over `podman` automatically passes `/dev/kfd` and `/dev/dri` into the container (`label=disable`, `apparmor=unconfined`, `unmask=all`). Extra `--device` or `--security-opt` flags are not required.

On the **host**, create and enter the container:

```bash
distrobox create --name rocm6-ubuntu22 --image docker.io/library/ubuntu:22.04
distrobox enter rocm6-ubuntu22
```

**Inside the container**, install ROCm 6.0.2 and HIP SDK:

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

# Verify that both GPUs are detected as gfx906:
rocminfo | grep -E "gfx906"
```

---

### Step 2. Build Strata Engine for `gfx906` (Inside Container)

On the **host** (your home directory is shared with the container):

```bash
mkdir -p "$HOME/ai"
git clone https://github.com/Niko1221/Strata.git "$HOME/ai/Strata"
```

**Inside the container** (`distrobox enter rocm6-ubuntu22`):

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

# One-time hipBLASLt tuning for gfx906 (generates terminal/tools/hip/gfx906-hipblaslt-600.txt):
cmake --build build-hip --target tune_hipblaslt -j"$(nproc)"
CASES=$(awk 'NR>2 {printf " --case %s,%s,%s,%s,%s", $1, $5, $2, $3, $4}' terminal/tools/hip/gfx1100-hipblaslt-100200.txt)
./build-hip/tune_hipblaslt $CASES --tuning-out terminal/tools/hip/gfx906-hipblaslt-600.txt
```

Verify that `terminal/engine/BUILD.json` describes the HIP `gfx906` build:
`{"backend":"hip","archs":["gfx906"],"lib_dirs":["/opt/rocm-6.0.2/lib"],...}`

Exit the container (`exit`) to return to the host.

---

### Step 3. Host Environment & CPU Vision Encoder

Run these commands on the **host**:

```bash
mkdir -p "$HOME/ai/Strata-data/models/IQ3_XXS" "$HOME/ai/Strata-data/dflash2"

# 1. Create .venv with access to system python3-regex and python3-jinja2
rm -rf "$HOME/ai/Strata/terminal/.venv"
python3 -m venv --system-site-packages "$HOME/ai/Strata/terminal/.venv"
"$HOME/ai/Strata/terminal/.venv/bin/python" -c "import regex, jinja2; print('OK: regex & jinja2 available')"

# 2. Build native CPU AVX2 vision encoder (uses zero VRAM)
cd "$HOME/ai/Strata/terminal"
cmake -S tools/vision -B build-vision -DCMAKE_BUILD_TYPE=Release -DSTRATA_PORTABLE=OFF
cmake --build build-vision --target strata-vision -j"$(nproc)"
cp build-vision/bin/strata-vision "$HOME/ai/Strata/terminal/engine/strata-vision"
chmod +x "$HOME/ai/Strata/terminal/engine/strata-vision"
```

---

### Step 4. Download Models & Drafter

#### 4.1 Main Model (`Qwen3.8-Flash-Next IQ3_XXS`, ~71 GB)
Shard 1 (`44 GB`) is loaded as `--native`, Shard 2 (`27 GB`) as `--ple-gguf`.

```bash
HF_ENDPOINT="https://huggingface.co"
# Optional mirror for restricted regions:
# HF_ENDPOINT="https://hf-mirror.com"

BASE="$HF_ENDPOINT/ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF/resolve/main/IQ3_XXS"
D="$HOME/ai/Strata-data/models/IQ3_XXS"

for part in 00001 00002; do
  F="Qwen3.8-Flash-Next-GSQ-RCO-IQ3_XXS-${part}-of-00002.gguf"
  curl -L --fail -C - -o "$D/$F" "$BASE/$F"
done

# Verify checksums:
( cd "$D" && sha256sum -c <<'EOF'
219ea929900dfa9ef091f3aa473fdba6874b65fcb36526d7d851ac9e95856d15  Qwen3.8-Flash-Next-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf
316b46f3a2dbd68c900f43136ab9449f9dcc3725dfd8c794847c204bc161e113  Qwen3.8-Flash-Next-GSQ-RCO-IQ3_XXS-00002-of-00002.gguf
EOF
)
```

#### 4.2 Vision Projector (`mmproj-F16.gguf`, ~863 MB)

```bash
HF_ENDPOINT="https://huggingface.co"
# HF_ENDPOINT="https://hf-mirror.com"

curl -L --fail -C - -o "$HOME/ai/Strata-data/models/IQ3_XXS/mmproj-F16.gguf" \
  "$HF_ENDPOINT/unsloth/Qwen3.8-Flash-Next-GGUF/resolve/main/mmproj-F16.gguf"
```

#### 4.3 DFlash2, `draft_vocab`, and `expert-profile`
* **No manual download required:** `~/ai/Strata-data/dflash2/qwen3.8-flash-next-dflash2.q4_0.pack` (~500 MB) is automatically fetched by Strata / Strata Manager on first launch with `--draft dflash2`.
* `draft_vocab_*.bin` and `expert-profile*.bin` are already tracked inside `terminal/data/` of the Strata repository.

#### 4.4 (Optional) Pre-build `iq3_xxs` Pack Directory
Strata Manager generates the pack automatically on import. To build it manually (requires `numpy` inside `.venv`):

```bash
"$HOME/ai/Strata/terminal/.venv/bin/python" "$HOME/ai/Strata/terminal/tools/iq_pack.py" \
  --gguf "$HOME/ai/Strata-data/models/IQ3_XXS/Qwen3.8-Flash-Next-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf" \
  --out "$HOME/ai/Strata-data/packs/iq3_xxs"
```

---

### Step 5. Engine Wrapper (`engine/strata`)

We rename the compiled ROCm binary to `strata.bin` and replace `engine/strata` with a smart wrapper that seamlessly executes inside Distrobox and injects dual-GPU, `DFlash2`, and `--vision` flags during `--serve` mode.

> [!TIP]
> You can either copy `scripts/strata-wrapper.sh` from this repository (`cp scripts/strata-wrapper.sh "$HOME/ai/Strata/terminal/engine/strata"`) or run the block below.

```bash
STRATA_ENGINE_DIR="$HOME/ai/Strata/terminal/engine"

# Backup original binary
if [ ! -f "$STRATA_ENGINE_DIR/strata.bin" ]; then
  mv "$STRATA_ENGINE_DIR/strata" "$STRATA_ENGINE_DIR/strata.bin"
fi

cp scripts/strata-wrapper.sh "$STRATA_ENGINE_DIR/strata"
chmod +x "$STRATA_ENGINE_DIR/strata"
```

> [!IMPORTANT]
> **How the wrapper behaves:**
> 1. Flag injection (`--gpu 0,1`, `--draft dflash2`, `--spec 6`, `--vision`) happens **only** when `--serve` is passed (which is how Strata Manager runs the engine).
> 2. It strips GUI/JSON overrides for `--spec`, `--gpu`, `--draft*` and enforces `--spec 6`.
> 3. Arguments must be passed as `--flag value` (space-separated), not `--flag=value`.

---

### Step 6. Install & Configure Strata Manager

```bash
# 1. Download and install latest Strata Manager .deb release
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

# 2. Configure ~/.config/strata/settings.json and patch model JSON configs
python3 scripts/patch-configs.py

# 3. Create Desktop shortcut
DESKTOP_DIR=$(xdg-user-dir DESKTOP 2>/dev/null || echo "$HOME/Desktop")
SRC_DESKTOP=$(find /usr/share/applications -iname "*strata*" | head -n 1)
if [ -n "$SRC_DESKTOP" ]; then
  cp "$SRC_DESKTOP" "$DESKTOP_DIR/Strata-Manager.desktop"
  chmod +x "$DESKTOP_DIR/Strata-Manager.desktop"
fi
```

> [!WARNING]
> **Never click "Repair" or "Update Engine" inside Strata Manager.** Doing so will overwrite the custom `engine/strata` wrapper with a standard binary lacking `gfx906` support. If overwritten accidentally, restore the wrapper from Step 5 (the compiled binary remains safe at `engine/strata.bin`).

---

### Step 7. Hermes Agent & Hermes Desktop

#### 7.1 Install Hermes Agent

```bash
wget -qO - https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh | bash
```

#### 7.2 Connect Hermes to Local Strata Server
Create `~/.hermes/config.yaml` (if `~/.hermes/config.yaml` already exists, **do not overwrite the entire file**—only add or edit the `model:` block):

```yaml
model:
  provider: custom
  default: qwen3.8-flash-next-iq3_xxs
  base_url: http://127.0.0.1:8080/v1
  api_key: strata
```

#### 7.3 Install `pnpm` (and Optional Mirrors)

```bash
sudo npm install -g pnpm
```

*(Optional)* If npm/Electron downloads are slow in your region, configure mirrors:
```bash
mkdir -p "$HOME/.config/pnpm" "$HOME/.hermes/hermes-agent"
printf 'registry=https://registry.npmmirror.com\nelectron_mirror=https://npmmirror.com/mirrors/electron/\nelectron_builder_binaries_mirror=https://npmmirror.com/mirrors/electron-builder-binaries/\n' | \
  tee "$HOME/.npmrc" "$HOME/.hermes/hermes-agent/.npmrc" "$HOME/.config/pnpm/rc" > /dev/null
```

#### 7.4 Build Hermes Desktop & Detached Launcher
On Ubuntu 26.04, Electron requires `--no-sandbox`, and the internal shell requires detachment from the controlling terminal (`setsid -f`) to prevent `SIGTTIN` freezes:

```bash
mkdir -p "$HOME/.hermes/logs"
hermes desktop --build-only

cp scripts/launch-desktop.sh "$HOME/.hermes/launch-desktop.sh"
chmod +x "$HOME/.hermes/launch-desktop.sh"

DESKTOP_DIR=$(xdg-user-dir DESKTOP 2>/dev/null || echo "$HOME/Desktop")
cp "$HOME/.local/share/applications/com.nousresearch.hermes.desktop" "$DESKTOP_DIR/Hermes-Desktop.desktop"

for f in "$HOME/.local/share/applications/com.nousresearch.hermes.desktop" "$DESKTOP_DIR/Hermes-Desktop.desktop"; do
  if [ -f "$f" ]; then
    sed -i "s|^Exec=.*|Exec=$HOME/.hermes/launch-desktop.sh %U|" "$f"
    chmod +x "$f"
  fi
done
```

---

### Step 8. Final Activation & Health Checks

1. **Desktop Shortcuts:** Right-click `Strata-Manager.desktop` and `Hermes-Desktop.desktop` on your Desktop → **Allow Launching**.
2. **Daily Startup Order:**
   1. Ensure port `8080` is free (`ss -ltnp | grep 8080` returns nothing).
   2. Open **Strata Manager** → click **Start** on the `qwen3.8-flash-next-iq3_xxs` card (you should see both MI50 GPUs allocate `~15.3 GB` and `~15.9 GB`).
   3. Launch **Hermes Desktop** (or use the built-in chat tab in Strata Manager).
3. **Verification Commands:**

```bash
ss -ltnp | grep 8080                                    # Confirm serve.server is listening
curl -s http://127.0.0.1:8080/v1/models                 # Should return HTTP 200 JSON model list
distrobox ls                                            # Confirm rocm6-ubuntu22 is Up
distrobox enter rocm6-ubuntu22 -- rocminfo | grep gfx906 # Confirm both GPUs are visible
```

---

## Known Limitations & Troubleshooting

* **Unfixed `DFlash2` Hash:** Strata repackages its fine-tuned `DFlash2` drafter across releases (see `terminal/data/dflash2-tuned/NOTICE.md`), so its SHA-256 hash varies by version.
* **Port 8080 Conflict:** If Strata Manager reports port `8080` is busy, check for lingering `strata.bin` or `server.py` processes with `ss -ltnp | grep 8080` and terminate them before starting.
* **Manual `iq_pack.py` Execution:** `tools/iq_pack.py` requires `numpy`, which is not installed by default in `terminal/.venv`. Install it via `$HOME/ai/Strata/terminal/.venv/bin/pip install numpy` only if building packs manually.

---

## Real-World Benchmarks (at ~63K Context)

Measured on dual AMD Radeon Instinct MI50 (`gfx906`, 32 GB HBM2 total) + 64 GB DDR4-2400 with `Qwen3.8-Flash-Next IQ3_XXS` + `DFlash2` (`--spec 6`):

| Metric | Measured Range | Notes |
| :--- | :--- | :--- |
| **Generation Speed (`Output`)** | **27.1 – 54.6 t/s** | Average ~35–44 t/s at 48K–63K context |
| **Prompt Processing (`Input`)** | **116 – 399 t/s** | High KV-cache reuse (~98% at 61K tokens) |
| **VRAM Expert Hit Rate** | **88.0% – 94.5%** | +47% – +56% PCIe offload efficiency |
| **GPU Temperature** | **67 °C** | Under sustained multi-turn agent load |

![Strata Manager Monitoring at 63K Context](assets/benchmark-63k.png)
