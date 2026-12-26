#!/usr/bin/env bash
set -euo pipefail

: "${OPENWRT_DIR:?OPENWRT_DIR is required}"
: "${WORKSPACE_DIR:?WORKSPACE_DIR is required}"

cd "$OPENWRT_DIR"

FINGERPRINT_FILE="$OPENWRT_DIR/staging_dir/.ci_tree_fingerprint"

openwrt_make() {
  env -u TARGET_ARCH -u TARGET_SUBTARGET -u TARGET_DEVICE -u TARGET_DEVICES make "$@"
}

print_machine_info() {
  echo "======================="
  lscpu | grep -E 'Model name|CPU\(s\)|Thread|Core' || true
  echo "======================="
  free -h || true
  echo "======================="
  df -h || true
  echo "======================="
  du -h --max-depth=1 . 2>/dev/null | sort -h || true
  echo "======================="
}

compute_build_tree_fingerprint() {
  {
    echo "openwrt=$(git -C "$OPENWRT_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
    if [ -d "$OPENWRT_DIR/feeds" ]; then
      for feed_dir in "$OPENWRT_DIR"/feeds/*; do
        [ -d "$feed_dir/.git" ] || continue
        echo "feed:$(basename "$feed_dir")=$(git -C "$feed_dir" rev-parse HEAD 2>/dev/null || echo unknown)"
      done | sort
    fi
    if [ -s "$WORKSPACE_DIR/extra-packages.tsv" ]; then
      while IFS=$'\x1f' read -r _name _url _branch dir; do
        dir="${dir%$'\r'}"
        [ -n "$dir" ] || continue
        if [ -d "$OPENWRT_DIR/$dir/.git" ]; then
          echo "extra:${dir}=$(git -C "$OPENWRT_DIR/$dir" rev-parse HEAD 2>/dev/null || echo unknown)"
        fi
      done < "$WORKSPACE_DIR/extra-packages.tsv" | sort
    fi
    if [ -f "$OPENWRT_DIR/.config" ]; then
      echo "config=$(sha256sum "$OPENWRT_DIR/.config" | cut -d' ' -f1)"
    fi
  } | sha256sum | cut -d' ' -f1
}

can_use_cached_repack() {
  local expected="$1"
  [ -f "$FINGERPRINT_FILE" ] || return 1
  local cached
  cached="$(cat "$FINGERPRINT_FILE" 2>/dev/null || true)"
  [ -n "$expected" ] && [ "$cached" = "$expected" ] || return 1

  [ -d "$OPENWRT_DIR/staging_dir/host/bin" ] || return 1
  [ -d "$OPENWRT_DIR/bin/packages" ] || return 1
  compgen -G "$OPENWRT_DIR/bin/targets/*/*/packages/*" >/dev/null || return 1
  compgen -G "$OPENWRT_DIR/staging_dir/target-*/pkginfo/*.install" >/dev/null || return 1
  return 0
}

clean_repack_outputs() {
  echo "Cleaning stale firmware images and rootfs staging (preserving compiled packages)"
  if [ -d bin/targets ]; then
    find bin/targets -mindepth 3 -maxdepth 3 -type f -delete
  fi
  rm -rf build_dir/target-*/root-* \
         build_dir/target-*/root.orig-* \
         build_dir/target-*/linux-*/target-dir-* \
         build_dir/target-*/linux-*/root.* \
         build_dir/target-*/linux-*/tmp \
         build_dir/target-*/json_info_files
  rm -f staging_dir/target-*/stamp/.package_install \
        staging_dir/target-*/stamp/.target_install
}

run_full_build() {
  clean_repack_outputs
  openwrt_make defconfig

  echo "Downloading package sources..."
  openwrt_make download -j8

  local threads
  threads="$(nproc)"
  echo "Building with $threads threads"
  openwrt_make -j"$threads"
}

run_fast_repack() {
  local threads
  threads="$(nproc)"
  echo "Fast-packing rootfs and firmware images for files variant: ${FILES_VARIANT_NAME:-default}"
  clean_repack_outputs
  mkdir -p tmp
  echo 1 > tmp/.build
  openwrt_make package/install
  openwrt_make target/linux/install -j"$threads"
}

if [ "${USE_CCACHE:-true}" = "true" ]; then
  export CCACHE_DIR="$OPENWRT_DIR/.ccache"
  export PATH="/usr/lib/ccache:$PATH"
  mkdir -p "$CCACHE_DIR"
  ccache -s || true
fi

print_machine_info
bash "$WORKSPACE_DIR/scripts/apply_files.sh" prepare
variant_total="$(grep -c '^[^[:space:]]' "$WORKSPACE_DIR/files-variants/variants.tsv")"

tree_fingerprint="$(compute_build_tree_fingerprint)"
echo "Build tree fingerprint: $tree_fingerprint"
use_cached_repack=false
if can_use_cached_repack "$tree_fingerprint"; then
  echo "Exact source, feeds, and .config match detected in cache; using fast repack path"
  use_cached_repack=true
fi

variant_count=0
full_build_done=false
while IFS=$'\t' read -r variant_name _zip_path; do
  [ -n "$variant_name" ] || continue
  variant_count=$((variant_count + 1))
  export FILES_VARIANT_NAME="$variant_name"
  export FILES_VARIANT_PREFIX=""
  if [ "$variant_total" -gt 1 ]; then
    export FILES_VARIANT_PREFIX="$variant_name"
  fi

  bash "$WORKSPACE_DIR/scripts/apply_files.sh" apply "$variant_name"

  if [ "$variant_count" -eq 1 ] && [ "$use_cached_repack" != "true" ]; then
    run_full_build
    mkdir -p "$(dirname "$FINGERPRINT_FILE")"
    printf '%s\n' "$tree_fingerprint" > "$FINGERPRINT_FILE"
    full_build_done=true
  else
    if ! run_fast_repack; then
      echo "Fast repack failed; falling back to full make for variant: $variant_name"
      rm -f "$FINGERPRINT_FILE"
      use_cached_repack=false
      if [ "$full_build_done" = "true" ]; then
        clean_repack_outputs
        openwrt_make -j"$(nproc)"
      else
        run_full_build
        mkdir -p "$(dirname "$FINGERPRINT_FILE")"
        printf '%s\n' "$tree_fingerprint" > "$FINGERPRINT_FILE"
        full_build_done=true
      fi
    fi
  fi

  bash "$WORKSPACE_DIR/scripts/filter_firmware.sh"
done < "$WORKSPACE_DIR/files-variants/variants.tsv"

if [ "$variant_count" -eq 0 ]; then
  echo "No files variants found"
  exit 1
fi

if [ "${USE_CCACHE:-true}" = "true" ]; then
  ccache -s || true
fi
print_machine_info
