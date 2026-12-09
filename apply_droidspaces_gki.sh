#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Tunables
# ==============================================================================
KERNEL_DIR="${KERNEL_DIR:-$(pwd)/common}"
DEFCONFIG_REL="arch/arm64/configs/gki_defconfig"
DROIDSPACES_REPO="${DROIDSPACES_REPO:-https://github.com/ravindu644/Droidspaces-OSS.git}"
PATCH_SUBDIR="Documentation/resources/kernel-patches/GKI/below-kernel-6.12"
# Default kABI padding patch for GKI 5.4 - 6.6 (try alternatives in same dir if bootloop)
PATCH_FILE="${PATCH_FILE:-001.GKI-below-6.12-fix_sysvipc_kabi_6_7_8.patch}"
ENABLE_OPTIONAL="${ENABLE_OPTIONAL:-1}"
ENABLE_KERNELSU="${ENABLE_KERNELSU:-0}"
STRIP_DIRTY_SUFFIX="${STRIP_DIRTY_SUFFIX:-1}"
RELAX_KLEAF_CHECKS="${RELAX_KLEAF_CHECKS:-1}"
# ==============================================================================

if [ ! -d "$KERNEL_DIR" ]; then
  echo "[ERROR] Direktori kernel tidak ditemukan: $KERNEL_DIR" >&2
  echo "        Jalankan dari root workspace AOSP kernel (yang berisi folder common/) atau set KERNEL_DIR=/path/to/common" >&2
  exit 1
fi

DEFCONFIG="$KERNEL_DIR/$DEFCONFIG_REL"
if [ ! -f "$DEFCONFIG" ]; then
  echo "[ERROR] Defconfig GKI tidak ditemukan: $DEFCONFIG" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "[1/5] Mengambil kABI patch dari Droidspaces-OSS..."
git clone --depth=1 --filter=blob:none --sparse "$DROIDSPACES_REPO" "$TMP_DIR/droidspaces"
git -C "$TMP_DIR/droidspaces" sparse-checkout set "$PATCH_SUBDIR"

PATCH_PATH="$TMP_DIR/droidspaces/$PATCH_SUBDIR/$PATCH_FILE"
if [ ! -f "$PATCH_PATH" ]; then
  echo "[ERROR] Patch '$PATCH_FILE' tidak ditemukan. Daftar patch tersedia:" >&2
  ls -1 "$TMP_DIR/droidspaces/$PATCH_SUBDIR" >&2
  exit 1
fi

echo "[2/5] Menerapkan kABI patch: $PATCH_FILE"
if patch -d "$KERNEL_DIR" -p1 --dry-run -N < "$PATCH_PATH" >/dev/null 2>&1; then
  patch -d "$KERNEL_DIR" -p1 -N < "$PATCH_PATH"
elif patch -d "$KERNEL_DIR" -p1 --dry-run -R < "$PATCH_PATH" >/dev/null 2>&1; then
  echo "      Patch sudah terpasang sebelumnya, dilewati."
else
  echo "[ERROR] Patch gagal diterapkan pada $KERNEL_DIR. Periksa konflik atau ganti PATCH_FILE." >&2
  patch -d "$KERNEL_DIR" -p1 --dry-run -N < "$PATCH_PATH" || true
  exit 1
fi

set_config_y() {
  local opt="$1"
  local file="$2"
  if grep -qE "^${opt}=y$" "$file"; then
    echo "      [OK] ${opt}=y (sudah aktif)"
  elif grep -qE "^# ${opt} is not set$" "$file"; then
    sed -i "s/^# ${opt} is not set$/${opt}=y/" "$file"
    echo "      [SET] ${opt}=y (diubah dari not set)"
  elif grep -qE "^${opt}=" "$file"; then
    sed -i "s/^${opt}=.*/${opt}=y/" "$file"
    echo "      [SET] ${opt}=y (diubah dari nilai sebelumnya)"
  else
    printf '%s=y\n' "$opt" >> "$file"
    echo "      [ADD] ${opt}=y (ditambahkan ke akhir file)"
  fi
}

ensure_config_disabled() {
  local opt="$1"
  local file="$2"
  if grep -qE "^${opt}=" "$file"; then
    sed -i "s/^${opt}=.*/# ${opt} is not set/" "$file"
    echo "      [SAFE] ${opt} dinonaktifkan (mencegah kABI break)"
  fi
}

echo "[3/5] Memodifikasi $DEFCONFIG_REL secara in-place..."

REQUIRED_OPTS=(
  CONFIG_SYSVIPC
  CONFIG_POSIX_MQUEUE
  CONFIG_IPC_NS
  CONFIG_PID_NS
  CONFIG_DEVTMPFS
  CONFIG_NETFILTER_XT_MATCH_ADDRTYPE
)

OPTIONAL_OPTS=(
  CONFIG_USER_NS
  CONFIG_IP6_NF_NAT
  CONFIG_IP6_NF_TARGET_MASQUERADE
  CONFIG_MACVLAN
  CONFIG_IP_NF_TARGET_REJECT
  CONFIG_IP6_NF_TARGET_REJECT
  CONFIG_NETFILTER_XT_TARGET_LOG
  CONFIG_NETFILTER_XT_MATCH_RECENT
  CONFIG_IP_SET
  CONFIG_IP_SET_HASH_IP
  CONFIG_IP_SET_HASH_NET
  CONFIG_NETFILTER_XT_SET
  CONFIG_TMPFS_POSIX_ACL
  CONFIG_TMPFS_XATTR
)

for opt in "${REQUIRED_OPTS[@]}"; do
  set_config_y "$opt" "$DEFCONFIG"
done

if [ "$ENABLE_OPTIONAL" = "1" ]; then
  for opt in "${OPTIONAL_OPTS[@]}"; do
    set_config_y "$opt" "$DEFCONFIG"
  done
fi

if [ "$ENABLE_KERNELSU" = "1" ]; then
  echo "      [KSU] Mengintegrasikan KernelSU-Next (legacy kprobes)..."
  (cd "$KERNEL_DIR" && curl -LSs "https://raw.githubusercontent.com/KernelSU-Next/KernelSU-Next/next/kernel/setup.sh" | bash -s legacy)
  set_config_y CONFIG_KSU "$DEFCONFIG"
  set_config_y CONFIG_KPROBES "$DEFCONFIG"
fi

# Pastikan opsi pemecah kABI tetap mati
ensure_config_disabled CONFIG_CFS_BANDWIDTH "$DEFCONFIG"
ensure_config_disabled CONFIG_CGROUP_PIDS "$DEFCONFIG"

echo "[3b/5] Menjalankan make gki_defconfig + savedefconfig agar urutan gki_defconfig 100% kanonik Kleaf..."
CLANG_BIN="$(ls -d "$KERNEL_DIR"/../prebuilts/clang/host/linux-x86/clang-r*/bin 2>/dev/null | tail -n 1 || true)"
HERMETIC_PATH="$PATH"
if [ -d "$KERNEL_DIR/../prebuilts/kernel-build-tools/linux-x86/bin" ]; then
  HERMETIC_PATH="$KERNEL_DIR/../prebuilts/kernel-build-tools/linux-x86/bin:$HERMETIC_PATH"
fi
if [ -d "$KERNEL_DIR/../prebuilts/build-tools/linux-x86/bin" ]; then
  HERMETIC_PATH="$KERNEL_DIR/../prebuilts/build-tools/linux-x86/bin:$HERMETIC_PATH"
fi
if [ -n "$CLANG_BIN" ] && [ -d "$CLANG_BIN" ]; then
  HERMETIC_PATH="$CLANG_BIN:$HERMETIC_PATH"
fi

PATH="$HERMETIC_PATH" make -C "$KERNEL_DIR" ARCH=arm64 LLVM=1 O="$TMP_DIR/kcfg" gki_defconfig
for opt in "${REQUIRED_OPTS[@]}"; do
  if ! grep -qE "^${opt}=y$" "$TMP_DIR/kcfg/.config"; then
    echo "[ERROR] Opsi wajib ${opt}=y tidak aktif di .config hasil resolusi Kconfig!" >&2
    grep -E "${opt}" "$TMP_DIR/kcfg/.config" || true
    exit 1
  fi
done
echo "      [VERIFIED] Seluruh opsi wajib Droidspaces aktif (=y) di .config!"
PATH="$HERMETIC_PATH" make -C "$KERNEL_DIR" ARCH=arm64 LLVM=1 O="$TMP_DIR/kcfg" savedefconfig
cp "$TMP_DIR/kcfg/defconfig" "$DEFCONFIG"
echo "      [SAVED] $DEFCONFIG_REL telah diperbarui ke format kanonik savedefconfig."

if [ "$RELAX_KLEAF_CHECKS" = "1" ]; then
  echo "[4/5] Menyesuaikan Kleaf check_defconfig & KMI strict/trim di BUILD.bazel dan kleaf..."
  if [ -f "$KERNEL_DIR/BUILD.bazel" ]; then
    sed -i 's/kmi_symbol_list_strict_mode = True/kmi_symbol_list_strict_mode = False/g' "$KERNEL_DIR/BUILD.bazel"
    sed -i 's/"kmi_symbol_list_strict_mode": True/"kmi_symbol_list_strict_mode": False/g' "$KERNEL_DIR/BUILD.bazel"
    sed -i 's/trim_nonlisted_kmi = True/trim_nonlisted_kmi = False/g' "$KERNEL_DIR/BUILD.bazel"
    sed -i 's/"trim_nonlisted_kmi": True/"trim_nonlisted_kmi": False/g' "$KERNEL_DIR/BUILD.bazel"
  fi
  if [ -d "$KERNEL_DIR/../build/kernel/kleaf" ]; then
    for bzl in $(grep -rlE "kmi_symbol_list_strict_mode|trim_nonlisted_kmi" "$KERNEL_DIR/../build/kernel/kleaf" 2>/dev/null || true); do
      sed -i 's/kmi_symbol_list_strict_mode = True/kmi_symbol_list_strict_mode = False/g' "$bzl" || true
      sed -i 's/trim_nonlisted_kmi = True/trim_nonlisted_kmi = False/g' "$bzl" || true
    done
  fi
else
  echo "[4/5] Melewati penyesuaian Kleaf checks."
fi

if [ "$STRIP_DIRTY_SUFFIX" = "1" ]; then
  echo "[5/5] Menghapus suffix '-dirty' pada setlocalversion & kleaf..."
  if [ -f "$KERNEL_DIR/scripts/setlocalversion" ]; then
    sed -i 's/"-dirty"/""/g; s/'\''-dirty'\''/""/g' "$KERNEL_DIR/scripts/setlocalversion" || true
  fi
  if [ -d "$KERNEL_DIR/../build/kernel/kleaf" ]; then
    for f in $(grep -rlE "['\"]-dirty['\"]" "$KERNEL_DIR/../build/kernel/kleaf" 2>/dev/null || true); do
      sed -i 's/"-dirty"/""/g; s/'\''-dirty'\''/""/g' "$f" || true
    done
  fi
else
  echo "[5/5] Melewati strip '-dirty'."
fi

echo "[DONE] Patch kABI dan gki_defconfig Droidspaces berhasil diterapkan di $KERNEL_DIR."
