# ALPS core helpers — AryaLinux Package System

ALPS_NAME="ALPS"
ALPS_FULL_NAME="AryaLinux Package System"
ALPS_VERSION="0.2.18"
ALPS_AUTHOR="Chandrakant Singh"
ALPS_AUTHOR_EMAIL="cks3383@gmail.com"
ALPS_DESCRIPTION="Port-based package manager for AryaLinux (BLFS and extra packages)."

alps_banner() {
  cat <<EOF
${ALPS_NAME} (${ALPS_FULL_NAME}) ${ALPS_VERSION}
Copyright (C) 2026 ${ALPS_AUTHOR} <${ALPS_AUTHOR_EMAIL}>

${ALPS_DESCRIPTION}
Builds and installs packages from port recipes (meta.yaml + build scripts),
resolving dependencies in book order when cycles are present.

EOF
}

alps_log() { printf '%s\n' "$*" >&2; }
alps_die() { alps_log "error: $*"; exit 1; }

alps_ensure_dirs() {
  mkdir -p \
    "$ALPS_STATE/installed" \
    "$ALPS_STATE/packages" \
    "${ALPS_WORK:-$ALPS_STATE/work}" \
    "${ALPS_SOURCES:-$ALPS_STATE/sources}" \
    "$ALPS_STATE/cache" \
    "$ALPS_PORTS" \
    "${ALPS_BOOTSCRIPTS%/*}" \
    "${ALPS_SYSTEMD_UNITS%/*}"
}

# Default paths (overridable via env). Keep off the LFS /sources tree.
: "${ALPS_SOURCES:=${ALPS_STATE}/sources}"
: "${ALPS_WORK:=${ALPS_STATE}/work}"

alps_repo_url() {
  if [[ -f /etc/alps/repos.conf ]]; then
    # shellcheck disable=SC1091
    source /etc/alps/repos.conf
  fi
  printf '%s' "${ALPS_REPO_URL:-}"
}

alps_repo_git() {
  if [[ -f /etc/alps/repos.conf ]]; then
    # shellcheck disable=SC1091
    source /etc/alps/repos.conf
  fi
  printf '%s' "${ALPS_REPO_GIT:-}"
}

alps_repo_branch() {
  if [[ -f /etc/alps/repos.conf ]]; then
    # shellcheck disable=SC1091
    source /etc/alps/repos.conf
  fi
  printf '%s' "${ALPS_REPO_BRANCH:-main}"
}

alps_ports_subdir() {
  # Relative path inside the git repo that holds port directories.
  if [[ -f /etc/alps/repos.conf ]]; then
    # shellcheck disable=SC1091
    source /etc/alps/repos.conf
  fi
  printf '%s' "${ALPS_REPO_PORTS_SUBDIR:-ports}"
}

alps_self_git() {
  if [[ -f /etc/alps/repos.conf ]]; then
    # shellcheck disable=SC1091
    source /etc/alps/repos.conf
  fi
  printf '%s' "${ALPS_SELF_GIT:-}"
}

alps_self_branch() {
  if [[ -f /etc/alps/repos.conf ]]; then
    # shellcheck disable=SC1091
    source /etc/alps/repos.conf
  fi
  printf '%s' "${ALPS_SELF_BRANCH:-main}"
}

# --- Port discovery ---------------------------------------------------------

alps_port_dir() {
  local name="$1"
  local p
  for p in \
    "${ALPS_PORTS}/${name}" \
    "/usr/share/alps/ports/${name}"
  do
    if [[ -f "$p/meta.yaml" ]]; then
      printf '%s' "$p"
      return 0
    fi
  done
  # Legacy single-file .port.sh
  return 1
}

alps_port_archive() {
  local name="$1"
  local p
  for p in \
    "${ALPS_PORTS}/${name}.alps.port" \
    "/usr/share/alps/ports/${name}.alps.port"
  do
    if [[ -f "$p" ]]; then
      printf '%s' "$p"
      return 0
    fi
  done
  return 1
}

alps_legacy_port_sh() {
  local name="$1"
  local p
  for p in \
    "${ALPS_PORTS}/${name}.port.sh" \
    "${ALPS_PORTS}/${name}/port.sh" \
    "/usr/share/alps/ports/${name}.port.sh"
  do
    if [[ -f "$p" ]]; then
      printf '%s' "$p"
      return 0
    fi
  done
  return 1
}

alps_sync_from_git() {
  local remote="$1"
  local branch="$2"
  local subdir="$3"
  local cache="${ALPS_STATE}/cache/ports-repo"

  command -v git >/dev/null 2>&1 || alps_die "git is required for ALPS_REPO_GIT sync"

  mkdir -p "${ALPS_STATE}/cache"
  if [[ -d "$cache/.git" ]]; then
    alps_log "updating ports repo ($remote @ $branch)"
    git -C "$cache" remote set-url origin "$remote"
    git -C "$cache" fetch --depth 1 origin "$branch" \
      || git -C "$cache" fetch origin "$branch" \
      || alps_die "git fetch failed"
    git -C "$cache" checkout -B "$branch" "FETCH_HEAD" 2>/dev/null \
      || git -C "$cache" checkout -B "$branch" "origin/$branch" \
      || alps_die "git checkout failed"
  else
    alps_log "cloning ports repo ($remote @ $branch)"
    rm -rf "$cache"
    if ! git clone --depth 1 --branch "$branch" "$remote" "$cache"; then
      # Empty remote / default branch mismatch
      git clone "$remote" "$cache" || alps_die "git clone failed"
      git -C "$cache" checkout -B "$branch" 2>/dev/null || true
    fi
  fi

  local src="$cache/$subdir"
  [[ -d "$src" ]] || alps_die "ports subdir missing in repo: $subdir"

  mkdir -p "$ALPS_PORTS"
  # Refresh recipes from the repo; keep unrelated local files.
  local name
  for name in "$src"/*; do
    [[ -d "$name" ]] || continue
    [[ -f "$name/meta.yaml" ]] || continue
    rm -rf "${ALPS_PORTS}/$(basename "$name")"
    cp -a "$name" "$ALPS_PORTS/"
  done

  if [[ -f "$cache/index.json" ]]; then
    cp -a "$cache/index.json" "${ALPS_STATE}/cache/index.json"
  fi

  local count
  count="$(find "$ALPS_PORTS" -mindepth 2 -maxdepth 2 -name meta.yaml 2>/dev/null | wc -l | tr -d ' ')"
  alps_log "synced $count ports → $ALPS_PORTS"
}

alps_sync_from_http() {
  local url="$1"
  alps_log "fetching port index from $url"
  local index="${ALPS_STATE}/cache/index.json"
  mkdir -p "${ALPS_STATE}/cache"
  if command -v wget >/dev/null 2>&1; then
    wget -qO "$index" "$url" || alps_die "sync failed"
  elif command -v curl >/dev/null 2>&1; then
    curl -fsSL "$url" -o "$index" || alps_die "sync failed"
  else
    alps_die "need wget or curl for HTTP alps sync"
  fi

  # Prefer git URL advertised by the index when present.
  local git_url="" branch="" subdir="ports"
  if command -v python3 >/dev/null 2>&1; then
    eval "$(python3 - "$index" <<'PY'
import json, shlex, sys
data = json.load(open(sys.argv[1]))
git = data.get("git") or ""
branch = data.get("branch") or "main"
subdir = data.get("ports_subdir") or "ports"
print(f"git_url={shlex.quote(git)}")
print(f"branch={shlex.quote(branch)}")
print(f"subdir={shlex.quote(subdir)}")
PY
)"
  fi
  if [[ -n "$git_url" ]]; then
    alps_sync_from_git "$git_url" "$branch" "$subdir"
    return 0
  fi

  # Legacy: download missing *.alps.port archives next to the index.
  local base="${url%/*}"
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$index" "$ALPS_PORTS" "$base" <<'PY' || true
import json, os, sys, urllib.request
index, ports, base = sys.argv[1:4]
data = json.load(open(index))
os.makedirs(ports, exist_ok=True)
for ent in data.get("ports") or []:
    name = ent.get("name")
    arch = ent.get("archive") or f"{name}.alps.port"
    dest = os.path.join(ports, arch)
    if os.path.exists(dest) or os.path.isdir(os.path.join(ports, name or "")):
        continue
    url = ent.get("url") or f"{base}/{arch}"
    try:
        urllib.request.urlretrieve(url, dest)
        print(f"fetched {arch}", file=sys.stderr)
    except Exception as e:
        print(f"skip {arch}: {e}", file=sys.stderr)
PY
  fi
  alps_log "sync ok → $index"
}

alps_sync() {
  alps_ensure_dirs
  # alps sync --self → update the package manager, not ports
  if [[ "${1:-}" == "--self" || "${1:-}" == "alps" || "${1:-}" == "self" ]]; then
    alps_self_update
    return 0
  fi
  local git_url branch subdir url
  git_url="$(alps_repo_git)"
  branch="$(alps_repo_branch)"
  subdir="$(alps_ports_subdir)"
  url="$(alps_repo_url)"

  if [[ -n "$git_url" ]]; then
    alps_sync_from_git "$git_url" "$branch" "$subdir"
    return 0
  fi
  if [[ -n "$url" ]]; then
    alps_sync_from_http "$url"
    return 0
  fi

  alps_log "no ALPS_REPO_GIT / ALPS_REPO_URL — indexing local ports only"
  alps_log "ports dir: $ALPS_PORTS"
}

# Install src → dest by writing a sibling tempfile then renaming (atomic replace).
# Truncating a live /usr/bin/alps with install(1) can break the running process
# when bash continues reading the script after self-update returns.
alps_atomic_install() {
  local mode="$1" src="$2" dest="$3"
  local dir tmp
  dir="$(dirname "$dest")"
  mkdir -p "$dir"
  tmp="${dest}.alps-new.$$"
  if ! install -m"$mode" "$src" "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if ! mv -f "$tmp" "$dest"; then
    rm -f "$tmp"
    return 1
  fi
  return 0
}

alps_self_update() {
  # Pull ALPS sources from ALPS_SELF_GIT and install over /usr/{bin,lib}/alps.
  # Must not truncate the running /usr/bin/alps inode — use atomic replace + exit.
  alps_ensure_dirs
  local remote branch cache
  remote="$(alps_self_git)"
  branch="$(alps_self_branch)"
  [[ -n "$remote" ]] || alps_die "ALPS_SELF_GIT is not set in /etc/alps/repos.conf"

  command -v git >/dev/null 2>&1 || alps_die "git is required for alps self-update"
  if [[ "$(id -u)" -ne 0 ]]; then
    alps_die "alps self-update must run as root"
  fi

  cache="${ALPS_STATE}/cache/alps-repo"
  mkdir -p "${ALPS_STATE}/cache"
  if [[ -d "$cache/.git" ]]; then
    alps_log "updating ALPS ($remote @ $branch)"
    git -C "$cache" remote set-url origin "$remote"
    git -C "$cache" fetch --depth 1 origin "$branch" \
      || git -C "$cache" fetch origin "$branch" \
      || alps_die "git fetch failed"
    git -C "$cache" checkout -B "$branch" "FETCH_HEAD" 2>/dev/null \
      || git -C "$cache" checkout -B "$branch" "origin/$branch" \
      || alps_die "git checkout failed"
  else
    alps_log "cloning ALPS ($remote @ $branch)"
    rm -rf "$cache"
    git clone --depth 1 --branch "$branch" "$remote" "$cache" \
      || alps_die "git clone failed"
  fi

  [[ -f "$cache/bin/alps" && -f "$cache/lib/alps/core.sh" ]] \
    || alps_die "ALPS repo missing bin/alps or lib/alps/core.sh"

  install -dm755 /usr/bin /usr/lib/alps /etc/alps \
    /var/lib/alps/ports /var/lib/alps/installed /var/lib/alps/packages \
    /var/lib/alps/work /var/lib/alps/sources /var/lib/alps/cache \
    /usr/share/alps/ports /usr/share/alps/bootscripts /usr/share/alps/systemd-units

  # Replace libs first (already sourced into this shell), then the driver script.
  alps_atomic_install 644 "$cache/lib/alps/core.sh" /usr/lib/alps/core.sh \
    || alps_die "failed to install core.sh"
  # Install every Python helper shipped under lib/alps/ (resolve_deps, search_ports, …).
  local py
  for py in "$cache"/lib/alps/*.py; do
    [[ -f "$py" ]] || continue
    alps_atomic_install 755 "$py" "/usr/lib/alps/$(basename "$py")" \
      || alps_die "failed to install $(basename "$py")"
  done
  alps_atomic_install 755 "$cache/bin/alps" /usr/bin/alps \
    || alps_die "failed to install /usr/bin/alps"

  if [[ -f "$cache/etc/alps/repos.conf" ]]; then
    alps_atomic_install 644 "$cache/etc/alps/repos.conf" /etc/alps/repos.conf.dist \
      || alps_die "failed to install repos.conf.dist"
    if [[ ! -f /etc/alps/repos.conf ]]; then
      alps_atomic_install 644 "$cache/etc/alps/repos.conf" /etc/alps/repos.conf \
        || alps_die "failed to install repos.conf"
    else
      alps_log "kept existing /etc/alps/repos.conf (new defaults → repos.conf.dist)"
    fi
  fi

  if [[ -d "$cache/share/alps/bootscripts" ]]; then
    rm -rf /usr/share/alps/bootscripts
    cp -a "$cache/share/alps/bootscripts" /usr/share/alps/bootscripts
  fi
  if [[ -d "$cache/share/alps/systemd-units" ]]; then
    rm -rf /usr/share/alps/systemd-units
    cp -a "$cache/share/alps/systemd-units" /usr/share/alps/systemd-units
  fi

  local ver
  ver="$(awk -F= '/^ALPS_VERSION=/{gsub(/["'\'']/,"",$2); print $2; exit}' /usr/lib/alps/core.sh)"
  alps_log "ALPS self-update complete → ${ver:-?} (/usr/bin/alps)"
  # Do not return into /usr/bin/alps — even with atomic replace, exiting avoids
  # any further reads of the driver script from this process.
  exit 0
}

alps_ensure_port_dir() {
  local name="$1"
  local dir archive
  if dir="$(alps_port_dir "$name")"; then
    printf '%s' "$dir"
    return 0
  fi
  if archive="$(alps_port_archive "$name")"; then
    mkdir -p "$ALPS_PORTS"
    tar -xzf "$archive" -C "$ALPS_PORTS"
    dir="$(alps_port_dir "$name")" || alps_die "archive $archive did not contain $name/meta.yaml"
    printf '%s' "$dir"
    return 0
  fi
  # Auto-pull once from the configured ports repo when a recipe is missing.
  local git_url url
  git_url="$(alps_repo_git)"
  url="$(alps_repo_url)"
  if [[ -n "$git_url" || -n "$url" ]]; then
    alps_log "port $name not local — running alps sync"
    alps_sync
    if dir="$(alps_port_dir "$name")"; then
      printf '%s' "$dir"
      return 0
    fi
    if archive="$(alps_port_archive "$name")"; then
      mkdir -p "$ALPS_PORTS"
      tar -xzf "$archive" -C "$ALPS_PORTS"
      dir="$(alps_port_dir "$name")" || alps_die "archive $archive did not contain $name/meta.yaml"
      printf '%s' "$dir"
      return 0
    fi
  fi
  return 1
}

alps_meta_get() {
  # Usage: alps_meta_get <port_dir> <yaml_key>  (top-level scalar via crude parse)
  local dir="$1" key="$2"
  local meta="$dir/meta.yaml"
  [[ -f "$meta" ]] || return 1
  awk -v k="$key" '
    $0 ~ "^"k":[[:space:]]*" {
      sub("^[^:]+:[[:space:]]*", "", $0)
      gsub(/["'\'']/, "", $0)
      print $0
      exit
    }
  ' "$meta"
}

alps_deps_list() {
  # Print required + recommended deps, plus meta-package members (one per line)
  local dir="$1"
  local meta="$dir/meta.yaml"
  [[ -f "$meta" ]] || return 0
  awk '
    BEGIN { inreq=0; inrec=0; inmem=0 }
    /^depends:[[:space:]]*$/ { indeps=1; inmem=0; next }
    /^members:[[:space:]]*$/ { inmem=1; indeps=0; inreq=0; inrec=0; next }
    /^members:[[:space:]]*\[/ {
      line=$0
      sub(/.*\[/, "", line); sub(/\].*/, "", line)
      n=split(line, a, /,/)
      for (i=1;i<=n;i++) {
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", a[i])
        gsub(/["'\'']/, "", a[i])
        if (a[i] != "") print a[i]
      }
      next
    }
    inmem && /^[^[:space:]#-]/ { inmem=0 }
    inmem && /^[[:space:]]*-[[:space:]]+/ {
      gsub(/^[[:space:]]*-[[:space:]]+/, "", $0)
      gsub(/["'\'']/, "", $0)
      if ($0 != "") print $0
      next
    }
    indeps && /^[^[:space:]]/ { indeps=0; inreq=0; inrec=0 }
    indeps && /^[[:space:]]+required:[[:space:]]*\[/ {
      line=$0
      sub(/.*\[/, "", line); sub(/\].*/, "", line)
      n=split(line, a, /,/)
      for (i=1;i<=n;i++) {
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", a[i])
        gsub(/["'\'']/, "", a[i])
        if (a[i] != "") print a[i]
      }
      next
    }
    indeps && /^[[:space:]]+recommended:[[:space:]]*\[/ {
      line=$0
      sub(/.*\[/, "", line); sub(/\].*/, "", line)
      n=split(line, a, /,/)
      for (i=1;i<=n;i++) {
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", a[i])
        gsub(/["'\'']/, "", a[i])
        if (a[i] != "") print a[i]
      }
      next
    }
    indeps && /^[[:space:]]+required:[[:space:]]*$/ { inreq=1; inrec=0; next }
    indeps && /^[[:space:]]+recommended:[[:space:]]*$/ { inrec=1; inreq=0; next }
    inreq && /^[[:space:]]+-[[:space:]]+/ {
      gsub(/^[[:space:]]+-[[:space:]]+/, "", $0)
      gsub(/["'\'']/, "", $0)
      print $0
      next
    }
    inrec && /^[[:space:]]+-[[:space:]]+/ {
      gsub(/^[[:space:]]+-[[:space:]]+/, "", $0)
      gsub(/["'\'']/, "", $0)
      print $0
      next
    }
    (inreq || inrec) && /^[[:space:]]+[a-z]/ { inreq=0; inrec=0 }
  ' "$meta"
}

alps_is_meta() {
  local dir="$1"
  local kind
  kind="$(alps_meta_get "$dir" page_kind || true)"
  [[ "$kind" == "meta" ]]
}

alps_is_installed() {
  [[ -f "${ALPS_STATE}/installed/${1}.meta" ]]
}

alps_installed_meta() {
  printf '%s\n' "${ALPS_STATE}/installed/${1}.meta"
}

# --- Dependency resolution (toposort + cycle breaks via meta) ---------------

alps_resolve_deps() {
  local target="$1"
  local warn="${2:-0}"
  local resolver="${ALPS_ROOT}/resolve_deps.py"
  local -a dirs=()
  [[ -d "$ALPS_PORTS" ]] && dirs+=(--ports-dir "$ALPS_PORTS")
  [[ -d /usr/share/alps/ports ]] && dirs+=(--ports-dir /usr/share/alps/ports)
  # Builder / live tree may keep BLFS ports elsewhere.
  if [[ -n "${ALPS_EXTRA_PORTS:-}" ]]; then
    local p
    IFS=':' read -r -a _extra <<< "$ALPS_EXTRA_PORTS"
    for p in "${_extra[@]}"; do
      [[ -d "$p" ]] && dirs+=(--ports-dir "$p")
    done
  fi
  if [[ -x "$resolver" ]] || [[ -f "$resolver" ]]; then
    if [[ "$warn" == "1" ]]; then
      python3 "$resolver" --warn "${dirs[@]}" "$target"
    else
      python3 "$resolver" "${dirs[@]}" "$target"
    fi
    return
  fi
  # Fallback: old DFS (no cycle detection) if resolver missing.
  alps_log "warning: resolve_deps.py missing — using legacy DFS"
  local -A seen=()
  local -a order=()
  _alps_visit() {
    local name="$1"
    [[ -n "$name" ]] || return 0
    if [[ -n "${seen[$name]:-}" ]]; then
      return 0
    fi
    seen["$name"]=1
    local dir
    if ! dir="$(alps_ensure_port_dir "$name" 2>/dev/null)"; then
      if alps_is_installed "$name"; then
        return 0
      fi
      alps_die "no port for dependency: $name"
    fi
    local dep
    while IFS= read -r dep; do
      [[ -z "$dep" ]] && continue
      _alps_visit "$dep"
    done < <(alps_deps_list "$dir")
    order+=("$name")
  }
  _alps_visit "$target"
  printf '%s\n' "${order[@]}"
}

alps_plan() {
  local name="${1:-}"
  [[ -n "$name" ]] || alps_die "usage: alps plan <name>"
  alps_ensure_dirs
  local -a plan=()
  mapfile -t plan < <(alps_resolve_deps "$name")
  printf '%s\n' "${plan[*]}"
}

# --- Source fetch -----------------------------------------------------------

alps_download() {
  local url="$1" dest="$2"
  local tmp="${dest}.partial"
  mkdir -p "$(dirname "$dest")"
  # Prefer primary GNU FTP — ftpmirror.gnu.org often returns 502.
  # ftpmirror paths omit /gnu/; ftp.gnu.org requires it.
  case "$url" in
    *ftpmirror.gnu.org/*)
      url="${url/ftpmirror.gnu.org\//ftp.gnu.org/gnu/}"
      ;;
    *ftp.gnu.org/*)
      if [[ "$url" != *ftp.gnu.org/gnu/* ]]; then
        url="${url/ftp.gnu.org\//ftp.gnu.org/gnu/}"
      fi
      ;;
  esac
  alps_log "fetching $(basename "$dest")"
  # --no-check-certificate / --insecure: make-ca may not be installed yet.
  if command -v wget >/dev/null 2>&1; then
    wget -c --no-check-certificate -O "$tmp" "$url" || {
      rm -f "$tmp"
      alps_die "wget failed: $url"
    }
  elif command -v curl >/dev/null 2>&1; then
    curl -fL --insecure -o "$tmp" "$url" || {
      rm -f "$tmp"
      alps_die "curl failed: $url"
    }
  else
    alps_die "need wget or curl to download $url (install extras-wget stack)"
  fi
  mv -f "$tmp" "$dest"
}

alps_verify_md5() {
  local file="$1" expect="$2"
  [[ -n "$expect" && -f "$file" ]] || return 0
  if ! command -v md5sum >/dev/null 2>&1; then
    return 0
  fi
  local got
  got="$(md5sum "$file" | awk '{print $1}')"
  if [[ "$got" != "$expect" ]]; then
    alps_die "md5 mismatch for $(basename "$file"): got $got want $expect"
  fi
}

alps_ensure_sources() {
  # Download tarball (+ patches) listed in meta.yaml into $ALPS_SOURCES
  # (/var/lib/alps/sources by default — not LFS /sources).
  local dir="$1"
  local meta="$dir/meta.yaml"
  [[ -f "$meta" ]] || return 0

  export ALPS_SOURCES="${ALPS_SOURCES:-${ALPS_STATE}/sources}"
  mkdir -p "$ALPS_SOURCES"

  local tarball url md5
  tarball="$(alps_meta_get "$dir" tarball || true)"
  url="$(alps_meta_get "$dir" url || true)"
  md5="$(alps_meta_get "$dir" md5 || true)"

  if [[ -n "$tarball" ]]; then
    local dest="$ALPS_SOURCES/$tarball"
    if [[ ! -f "$dest" ]]; then
      # Reuse a tarball already fetched into LFS /sources without writing there.
      if [[ -f "/sources/$tarball" ]]; then
        alps_log "linking /sources/$tarball → $dest"
        ln -f "/sources/$tarball" "$dest" 2>/dev/null || cp -a "/sources/$tarball" "$dest"
      else
        [[ -n "$url" ]] || alps_die "missing $dest and no url in $meta"
        alps_download "$url" "$dest"
      fi
    else
      alps_log "using existing $dest"
    fi
    alps_verify_md5 "$dest" "$md5"
  fi

  # patches: … and sources: … (xorg_batch multi-tarball lists)
  # - label: …
  #   url: https://…
  #   filename: foo.tar.xz
  #   md5: …   (optional)
  #
  # Flush per list item — do NOT download on ``filename:`` alone. PyYAML emits
  # ``md5:`` after ``filename:``, so verifying at filename time either skipped
  # the checksum or leaked the previous entry's md5 onto the next file (lua
  # tests md5 applied to the shared-library patch).
  local patch_url="" patch_file="" patch_md5=""

  _alps_flush_extra_download() {
    if [[ -n "$patch_url" && -n "$patch_file" ]]; then
      if [[ ! -f "$ALPS_SOURCES/$patch_file" ]]; then
        if [[ -f "/sources/$patch_file" ]]; then
          ln -f "/sources/$patch_file" "$ALPS_SOURCES/$patch_file" 2>/dev/null \
            || cp -a "/sources/$patch_file" "$ALPS_SOURCES/$patch_file"
        else
          alps_download "$patch_url" "$ALPS_SOURCES/$patch_file"
        fi
      fi
      alps_verify_md5 "$ALPS_SOURCES/$patch_file" "$patch_md5"
    fi
    patch_url=""
    patch_file=""
    patch_md5=""
  }

  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^[[:space:]]*-[[:space:]] ]]; then
      _alps_flush_extra_download
    fi
    if [[ "$line" =~ ^[[:space:]]*-?[[:space:]]*url:[[:space:]]*(.*)$ ]]; then
      patch_url="${BASH_REMATCH[1]}"
      patch_url="${patch_url%\"}"
      patch_url="${patch_url#\"}"
      patch_url="${patch_url%\'}"
      patch_url="${patch_url#\'}"
    elif [[ "$line" =~ ^[[:space:]]*-?[[:space:]]*md5:[[:space:]]*(.*)$ ]]; then
      patch_md5="${BASH_REMATCH[1]}"
      patch_md5="${patch_md5%\"}"
      patch_md5="${patch_md5#\"}"
      patch_md5="${patch_md5%\'}"
      patch_md5="${patch_md5#\'}"
    elif [[ "$line" =~ ^[[:space:]]*-?[[:space:]]*filename:[[:space:]]*(.*)$ ]]; then
      patch_file="${BASH_REMATCH[1]}"
      patch_file="${patch_file%\"}"
      patch_file="${patch_file#\"}"
      patch_file="${patch_file%\'}"
      patch_file="${patch_file#\'}"
    fi
  done < <(awk '
    /^(patches|sources):[[:space:]]*$/ {inp=1; next}
    inp && /^[^[:space:]#-]/ {exit}
    inp {print}
  ' "$meta")
  _alps_flush_extra_download
}

# Space-separated extra download filenames from meta.yaml patches: (for ../ staging).
alps_patch_files() {
  local dir="$1"
  local meta="$dir/meta.yaml"
  [[ -f "$meta" ]] || return 0
  awk '
    /^patches:[[:space:]]*$/ {inp=1; next}
    inp && /^[^[:space:]#-]/ {exit}
    inp && /^[[:space:]]*filename:[[:space:]]*/ {
      sub(/^[[:space:]]*filename:[[:space:]]*/, "", $0)
      gsub(/["'\'']/, "", $0)
      gsub(/[[:space:]]+$/, "", $0)
      if ($0 != "") print $0
    }
  ' "$meta" | paste -sd' ' -
}

alps_fetch() {
  local name="${1:-}"
  [[ -n "$name" ]] || alps_die "usage: alps fetch <name>"
  local dir
  dir="$(alps_ensure_port_dir "$name")"
  alps_ensure_sources "$dir"
  alps_log "sources ready for $name in $ALPS_SOURCES"
}

# --- Build / install --------------------------------------------------------

# Non-interactive builds do not run a login shell, so /etc/profile.d (rustc,
# extrapaths, …) is never applied. Define BLFS path helpers and source them.
#
# Always override pathremove/pathprepend: login shells export the BLFS versions
# via export -f, and those use ``local NEWPATH`` without init — under ALPS
# ``set -u`` that becomes ``NEWPATH: unbound variable`` (often reported as
# ``environment: line 10``).
alps_export_login_env() {
  pathremove() {
    local IFS=':'
    local NEWPATH="" DIR
    local PATHVARIABLE=${2:-PATH}
    # shellcheck disable=SC2086,SC2206
    for DIR in ${!PATHVARIABLE}; do
      if [[ "$DIR" != "$1" ]]; then
        NEWPATH="${NEWPATH:+$NEWPATH:}$DIR"
      fi
    done
    # shellcheck disable=SC2086
    export $PATHVARIABLE="$NEWPATH"
  }
  pathprepend() {
    pathremove "$1" "${2:-PATH}"
    local PATHVARIABLE=${2:-PATH}
    local cur="${!PATHVARIABLE-}"
    # shellcheck disable=SC2086
    export $PATHVARIABLE="$1${cur:+:$cur}"
  }
  pathappend() {
    pathremove "$1" "${2:-PATH}"
    local PATHVARIABLE=${2:-PATH}
    local cur="${!PATHVARIABLE-}"
    # shellcheck disable=SC2086
    export $PATHVARIABLE="${cur:+$cur:}$1"
  }
  export -f pathremove pathprepend pathappend

  local f
  if [[ -d /etc/profile.d ]]; then
    for f in /etc/profile.d/*.sh; do
      [[ -e "$f" ]] || continue
      # Do not abort the build if a profile snippet misbehaves.
      # shellcheck disable=SC1090
      . "$f" || true
    done
  fi

  # Hard fallbacks when profile.d snippets are missing.
  if [[ -d /opt/rustc/bin ]]; then
    case ":${PATH-}:" in
      *:/opt/rustc/bin:*) ;;
      *) export PATH="/opt/rustc/bin${PATH:+:$PATH}" ;;
    esac
  fi
  if [[ -d /usr/local/bin ]]; then
    case ":${PATH-}:" in
      *:/usr/local/bin:*) ;;
      *) export PATH="/usr/local/bin${PATH:+:$PATH}" ;;
    esac
  fi

  # BLFS Xorg build environment (xorg7 writes the same into profile.d).
  : "${XORG_PREFIX:=/usr}"
  : "${XORG_CONFIG:=--prefix=$XORG_PREFIX --sysconfdir=/etc --localstatedir=/var --disable-static}"
  export XORG_PREFIX XORG_CONFIG
}

# Export parallelism for make / ninja / meson / cmake / cargo / rustc / scons.
alps_export_build_jobs() {
  local jobs
  jobs="${ALPS_JOBS:-}"
  if [[ -z "$jobs" || ! "$jobs" =~ ^[1-9][0-9]*$ ]]; then
    jobs="$(nproc 2>/dev/null || echo 1)"
  fi
  export ALPS_JOBS="$jobs"
  export LFS_JOBS="$jobs"
  # GNU make (and many wrappers) honor MAKEFLAGS. Explicit ``make -j1`` still wins.
  export MAKEFLAGS="${MAKEFLAGS:--j${jobs}}"
  case "$MAKEFLAGS" in
    *-j*) ;;
    *) export MAKEFLAGS="-j${jobs} ${MAKEFLAGS}" ;;
  esac
  # CMake 3.12+ when ports use ``cmake --build`` without -j/--parallel.
  export CMAKE_BUILD_PARALLEL_LEVEL="${CMAKE_BUILD_PARALLEL_LEVEL:-$jobs}"
  # Cargo / crates nested under other builds.
  export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$jobs}"
  # SCons (rare in BLFS).
  export SCONSFLAGS="${SCONSFLAGS:--j${jobs}}"
  case "$SCONSFLAGS" in
    *-j*) ;;
    *) export SCONSFLAGS="-j${jobs} ${SCONSFLAGS}" ;;
  esac
  # BLFS installs Python wheels as root; silence pip's venv warning.
  export PIP_ROOT_USER_ACTION="${PIP_ROOT_USER_ACTION:-ignore}"

  # Ninja does not read MAKEFLAGS; wrap so bare ``ninja`` / ``ninja install``
  # use all cores. Skip if the caller already passed -j.
  # shellcheck disable=SC2329
  ninja() {
    local _a _has_j=0
    for _a in "$@"; do
      case "$_a" in -j|-j*) _has_j=1; break ;; esac
    done
    if ((_has_j)); then
      command ninja "$@"
    else
      command ninja -j "$ALPS_JOBS" "$@"
    fi
  }
  # Samurai (ninja-compatible).
  # shellcheck disable=SC2329
  samu() {
    local _a _has_j=0
    for _a in "$@"; do
      case "$_a" in -j|-j*) _has_j=1; break ;; esac
    done
    if ((_has_j)); then
      command samu "$@"
    else
      command samu -j "$ALPS_JOBS" "$@"
    fi
  }
  # ``meson compile`` accepts -j; other meson subcommands pass through.
  # shellcheck disable=SC2329
  meson() {
    if [[ "${1:-}" == "compile" ]]; then
      shift
      local _a _has_j=0
      for _a in "$@"; do
        case "$_a" in -j|-j*) _has_j=1; break ;; esac
      done
      if ((_has_j)); then
        command meson compile "$@"
      else
        command meson compile -j "$ALPS_JOBS" "$@"
      fi
    else
      command meson "$@"
    fi
  }
  export -f ninja samu meson
}

alps_run_script() {
  local script="$1"
  shift || true
  [[ -f "$script" ]] || return 0
  bash "$script" "$@"
}

alps_run_build() {
  local name="$1"
  local dir="$2"
  local version tarball
  version="$(alps_meta_get "$dir" version || true)"
  version="${version:-0}"
  tarball="$(alps_meta_get "$dir" tarball || true)"

  export ALPS_NAME="$name"
  export ALPS_VERSION="$version"
  export ALPS_TARBALL="$tarball"
  export ALPS_SOURCES="${ALPS_SOURCES:-${ALPS_STATE}/sources}"
  # Parent work dir; port build.sh unpacks into $ALPS_WORK/$ALPS_NAME
  export ALPS_WORK="${ALPS_WORK:-${ALPS_STATE}/work}"
  export ALPS_BOOTSCRIPTS="${ALPS_BOOTSCRIPTS:-/usr/share/alps/bootscripts}"
  export ALPS_SYSTEMD_UNITS="${ALPS_SYSTEMD_UNITS:-/usr/share/alps/systemd-units}"
  # Patches / extra downloads staged beside extracted source (BLFS ../file).
  export ALPS_PATCH_FILES
  ALPS_PATCH_FILES="$(alps_patch_files "$dir")"
  export LFS="${LFS:-/}"
  # Do not point LFS_* at /sources — keep ALPS builds self-contained.
  export LFS_SOURCES="$ALPS_SOURCES"
  export LFS_WORK="$ALPS_WORK"
  # Distro branding for ports that expand ${DISTRO_*} (e.g. rustc bootstrap.toml).
  export DISTRO_NAME="${DISTRO_NAME:-AryaLinux}"
  export DISTRO_VERSION="${DISTRO_VERSION:-2026}"
  export DISTRO_CODENAME="${DISTRO_CODENAME:-Lazarus}"
  alps_export_login_env
  alps_export_build_jobs

  alps_ensure_sources "$dir"

  rm -rf "$ALPS_WORK/$name"
  mkdir -p "$ALPS_WORK"

  alps_log "building $name $version with $ALPS_JOBS job(s) (BLFS commands → live system)"
  alps_run_script "$dir/build.sh"
}

alps_record_install() {
  local name="$1"
  local dir="$2"
  local version depends_line
  version="$(alps_meta_get "$dir" version || echo 0)"
  depends_line="$(alps_deps_list "$dir" | paste -sd, - || true)"
  cat > "$(alps_installed_meta "$name")" <<EOF
name=$name
version=$version
port_dir=$dir
depends=$depends_line
page_kind=$(alps_meta_get "$dir" page_kind || true)
section=$(alps_meta_get "$dir" section || true)
installed_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
}

alps_install_one() {
  local name="$1"
  local reinstall="${2:-0}"

  if alps_is_installed "$name" && [[ "$reinstall" != "1" ]]; then
    alps_log "skip $name (already installed)"
    return 0
  fi

  # Legacy .port.sh path
  local legacy
  if ! alps_ensure_port_dir "$name" >/dev/null 2>&1; then
    if legacy="$(alps_legacy_port_sh "$name")"; then
      alps_log "installing legacy port $legacy"
      export LFS="${LFS:-/}"
      export LFS_SOURCES="${ALPS_SOURCES:-${ALPS_STATE}/sources}"
      export LFS_WORK="${ALPS_WORK:-${ALPS_STATE}/work}"
      alps_export_login_env
      alps_export_build_jobs
      mkdir -p "$LFS_SOURCES" "$LFS_WORK"
      bash "$legacy"
      cat > "$(alps_installed_meta "$name")" <<EOF
name=$name
version=unknown
port=$legacy
installed_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
legacy=1
EOF
      return 0
    fi
    alps_die "no port for $name (try: alps sync)"
  fi

  local dir
  dir="$(alps_ensure_port_dir "$name")"

  export ALPS_NAME="$name"
  export ALPS_VERSION="$(alps_meta_get "$dir" version || true)"
  export ALPS_SOURCES="${ALPS_SOURCES:-${ALPS_STATE}/sources}"
  export ALPS_WORK="${ALPS_WORK:-${ALPS_STATE}/work}"
  export ALPS_BOOTSCRIPTS="${ALPS_BOOTSCRIPTS:-/usr/share/alps/bootscripts}"
  export ALPS_SYSTEMD_UNITS="${ALPS_SYSTEMD_UNITS:-/usr/share/alps/systemd-units}"
  alps_export_build_jobs
  mkdir -p "$ALPS_SOURCES" "$ALPS_WORK"
  alps_run_script "$dir/preinstall.sh"
  if alps_is_meta "$dir"; then
    alps_log "$name is a meta-package (members already installed via deps)"
  else
    alps_run_build "$name" "$dir"
  fi
  alps_run_script "$dir/postinstall.sh"
  alps_record_install "$name" "$dir"
  alps_log "installed $name ${ALPS_VERSION}"
}

alps_confirm() {
  # Ask yes/no on a TTY; returns 0 for yes. Empty reply = yes (default).
  # Non-interactive → deny unless ALPS_ASSUME_YES=1.
  local prompt="${1:-Continue?}"
  local reply
  if [[ "${ALPS_ASSUME_YES:-0}" == "1" ]]; then
    return 0
  fi
  if [[ ! -t 0 ]]; then
    alps_log "error: non-interactive session — pass -y/--yes to confirm"
    return 1
  fi
  printf '%s [Y/n] ' "$prompt" >&2
  read -r reply || return 1
  case "$reply" in
    ""|y|Y|yes|YES) return 0 ;;
    *) return 1 ;;
  esac
}

# Parse BLFS-style ``sbu:`` text → numeric SBU (first / "less than" figure).
alps_sbu_value() {
  local raw="${1:-}"
  printf '%s\n' "$raw" | awk '
    BEGIN { IGNORECASE = 1 }
    {
      line = $0
      if (match(line, /less[[:space:]]+than[[:space:]]+[0-9]+([.][0-9]+)?/)) {
        frag = substr(line, RSTART, RLENGTH)
        if (match(frag, /[0-9]+([.][0-9]+)?/)) {
          print substr(frag, RSTART, RLENGTH) + 0
          exit
        }
      }
      if (match(line, /[0-9]+([.][0-9]+)?[[:space:]]*SBU/)) {
        frag = substr(line, RSTART, RLENGTH)
        if (match(frag, /[0-9]+([.][0-9]+)?/)) {
          print substr(frag, RSTART, RLENGTH) + 0
          exit
        }
      }
      print 0
      exit
    }
  '
}

# Parse BLFS-style ``disk_space:`` → megabytes. Prefer "N UNIT installed".
alps_disk_mb_value() {
  local raw="${1:-}"
  printf '%s\n' "$raw" | awk '
    BEGIN { IGNORECASE = 1 }
    function to_mb(n, u,   uu) {
      uu = toupper(u)
      if (uu == "GB") return n * 1024
      if (uu == "KB") return n / 1024
      return n
    }
    {
      line = $0
      if (match(line, /[0-9]+([.][0-9]+)?[[:space:]]*(GB|MB|KB)[[:space:]]+installed/)) {
        frag = substr(line, RSTART, RLENGTH)
        if (match(frag, /[0-9]+([.][0-9]+)?/)) {
          n = substr(frag, RSTART, RLENGTH) + 0
          if (match(frag, /(GB|MB|KB)/)) {
            print to_mb(n, substr(frag, RSTART, RLENGTH))
            exit
          }
        }
      }
      if (match(line, /[0-9]+([.][0-9]+)?[[:space:]]*(GB|MB|KB)/)) {
        frag = substr(line, RSTART, RLENGTH)
        if (match(frag, /[0-9]+([.][0-9]+)?/)) {
          n = substr(frag, RSTART, RLENGTH) + 0
          if (match(frag, /(GB|MB|KB)/)) {
            print to_mb(n, substr(frag, RSTART, RLENGTH))
            exit
          }
        }
      }
      print 0
      exit
    }
  '
}

alps_format_mb() {
  local mb="${1:-0}"
  awk -v mb="$mb" 'BEGIN {
    if (mb >= 1024) printf "%.1f GB", mb / 1024
    else if (mb >= 1) printf "%.0f MB", mb
    else if (mb > 0) printf "%.1f MB", mb
    else printf "unknown"
  }'
}

alps_format_sbu() {
  local sbu="${1:-0}"
  awk -v s="$sbu" 'BEGIN {
    if (s <= 0) printf "unknown"
    else if (s < 0.1) printf "< 0.1 SBU"
    else printf "%.1f SBU", s
  }'
}

# Sum sbu + install size for a list of package names (stdout: "sbu mb").
alps_estimate_totals() {
  local sbu_sum=0 mb_sum=0
  local pkg dir raw_sbu raw_disk v
  for pkg in "$@"; do
    dir="$(alps_port_dir "$pkg" 2>/dev/null || true)"
    [[ -n "$dir" ]] || continue
    raw_sbu="$(alps_meta_get "$dir" sbu 2>/dev/null || true)"
    raw_disk="$(alps_meta_get "$dir" disk_space 2>/dev/null || true)"
    v="$(alps_sbu_value "$raw_sbu")"
    sbu_sum="$(awk -v a="$sbu_sum" -v b="$v" 'BEGIN { printf "%.6f", a + b }')"
    v="$(alps_disk_mb_value "$raw_disk")"
    mb_sum="$(awk -v a="$mb_sum" -v b="$v" 'BEGIN { printf "%.6f", a + b }')"
  done
  printf '%s %s\n' "$sbu_sum" "$mb_sum"
}

alps_install() {
  local name="${1:-}"
  local force=0
  local assume_yes=0
  local verbose=0
  shift || true
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --reinstall) force=1 ;;
      -y|--yes) assume_yes=1 ;;
      -v|--verbose) verbose=1 ;;
      *) alps_die "usage: alps install <name> [--reinstall] [-y|--yes] [-v|--verbose]" ;;
    esac
    shift
  done
  [[ -n "$name" ]] || alps_die "usage: alps install <name> [--reinstall] [-y|--yes] [-v|--verbose]"
  alps_ensure_dirs

  local -a plan=()
  local resolve_rc=0
  mapfile -t plan < <(alps_resolve_deps "$name" "$verbose") || resolve_rc=$?
  if [[ $resolve_rc -ne 0 || ${#plan[@]} -eq 0 ]]; then
    alps_log "error: cannot build install plan for '$name'"
    alps_print_did_you_mean package "$name"
    exit 1
  fi

  local -a to_build=() already=()
  local pkg
  for pkg in "${plan[@]}"; do
    if alps_is_installed "$pkg" && [[ "$force" != "1" ]]; then
      already+=("$pkg")
    else
      to_build+=("$pkg")
    fi
  done

  if [[ "$verbose" == "1" ]]; then
    alps_log "Install plan (${#plan[@]} packages):"
    alps_log "${plan[*]}"
    if [[ ${#already[@]} -gt 0 && "$force" != "1" ]]; then
      alps_log "Already installed (will skip): ${already[*]}"
    fi
  else
    alps_log "Packages in plan: ${#plan[@]} (${#already[@]} already installed, ${#to_build[@]} to build)"
  fi

  if [[ ${#to_build[@]} -eq 0 ]]; then
    alps_log "Nothing to do — all packages already installed (use --reinstall to force)"
    return 0
  fi

  local totals sbu_total mb_total
  totals="$(alps_estimate_totals "${to_build[@]}")"
  sbu_total="${totals%% *}"
  mb_total="${totals##* }"
  alps_log "Estimated time:   $(alps_format_sbu "$sbu_total")"
  alps_log "Estimated size:   $(alps_format_mb "$mb_total") (installed, from port metadata)"
  echo "" >&2

  alps_log "The following ports would be downloaded and installed:"
  alps_log "  ${to_build[*]}"
  if [[ "$assume_yes" != "1" ]]; then
    ALPS_ASSUME_YES=0
    if ! alps_confirm "Proceed with download and install?"; then
      alps_log "Aborted."
      return 1
    fi
  else
    alps_log "Confirmed via --yes."
  fi

  for pkg in "${plan[@]}"; do
    alps_install_one "$pkg" "$force"
  done
}

alps_remove() {
  local name="${1:-}"
  [[ -n "$name" ]] || alps_die "usage: alps remove <name>"
  local meta
  meta="$(alps_installed_meta "$name")"
  [[ -f "$meta" ]] || alps_die "$name is not installed"
  rm -f "$meta" "${ALPS_STATE}/installed/${name}.files"
  alps_log "removed metadata for $name (files not auto-purged; install was live BLFS commands)"
}

alps_clean() {
  # Clear download cache and/or build work trees under /var/lib/alps.
  local do_sources=0 do_work=0 assume_yes=0
  local -a pos=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -y|--yes) assume_yes=1; shift ;;
      --sources|-s) do_sources=1; shift ;;
      --work|-w) do_work=1; shift ;;
      --all|-a) do_sources=1; do_work=1; shift ;;
      -h|--help)
        cat <<EOF >&2
Usage: alps clean [--sources] [--work] [--all] [-y|--yes]

Remove cached downloads and/or temporary build trees.
  --sources, -s   clear \$ALPS_SOURCES (default: /var/lib/alps/sources)
  --work, -w      clear \$ALPS_WORK    (default: /var/lib/alps/work)
  --all, -a       clear both (default when no target flags are given)
  -y, --yes       do not ask for confirmation

Installed packages and ports are not touched.
EOF
        return 0
        ;;
      -*)
        alps_die "unknown option: $1 (try: alps clean --help)"
        ;;
      *)
        pos+=("$1"); shift ;;
    esac
  done
  ((${#pos[@]} == 0)) || alps_die "alps clean takes no package names (try: alps clean --help)"

  # Default: clear both.
  if (( do_sources == 0 && do_work == 0 )); then
    do_sources=1
    do_work=1
  fi

  export ALPS_SOURCES="${ALPS_SOURCES:-${ALPS_STATE}/sources}"
  export ALPS_WORK="${ALPS_WORK:-${ALPS_STATE}/work}"

  local -a targets=()
  (( do_sources )) && targets+=("$ALPS_SOURCES")
  (( do_work )) && targets+=("$ALPS_WORK")

  local t size
  alps_log "Will remove contents of:"
  for t in "${targets[@]}"; do
    if [[ -d "$t" ]]; then
      size="$(du -sh "$t" 2>/dev/null | awk '{print $1}')"
      alps_log "  $t ($size)"
    else
      alps_log "  $t (missing — nothing to do)"
    fi
  done

  if [[ "$assume_yes" != "1" ]]; then
    if ! alps_confirm "Proceed with clean?"; then
      alps_log "Aborted."
      return 1
    fi
  fi

  for t in "${targets[@]}"; do
    if [[ ! -d "$t" ]]; then
      mkdir -p "$t"
      alps_log "created empty $t"
      continue
    fi
    # Delete contents, keep the directory itself.
    find "$t" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
    alps_log "cleared $t"
  done
}

alps_search_helper() {
  local helper="${ALPS_ROOT}/search_ports.py"
  if [[ ! -f "$helper" ]]; then
    # Builder checkout / uninstalled layout
    local here
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    [[ -f "$here/search_ports.py" ]] && helper="$here/search_ports.py"
  fi
  [[ -f "$helper" ]] || return 1
  python3 "$helper" "$@"
}

alps_suggest_command() {
  local token="$1"
  alps_search_helper suggest-cmd "$token" 2>/dev/null || true
}

alps_suggest_packages() {
  local query="$1"
  local -a dirs=()
  [[ -d "$ALPS_PORTS" ]] && dirs+=(--ports-dir "$ALPS_PORTS")
  [[ -d /usr/share/alps/ports ]] && dirs+=(--ports-dir /usr/share/alps/ports)
  # Also search builder trees when developing
  [[ -d "${ALPS_BUILDER_PORTS:-}" ]] && dirs+=(--ports-dir "$ALPS_BUILDER_PORTS")
  alps_search_helper suggest-pkg "$query" "${dirs[@]}" --limit 8 2>/dev/null || true
}

alps_print_did_you_mean() {
  # Usage: alps_print_did_you_mean command|package <token>
  local kind="$1" token="$2"
  local -a hits=()
  local line
  if [[ "$kind" == "command" ]]; then
    while IFS= read -r line; do
      [[ -n "$line" ]] && hits+=("$line")
    done < <(alps_suggest_command "$token")
  else
    while IFS= read -r line; do
      [[ -n "$line" ]] && hits+=("$line")
    done < <(alps_suggest_packages "$token")
  fi
  [[ ${#hits[@]} -gt 0 ]] || return 0
  if [[ ${#hits[@]} -eq 1 ]]; then
    alps_log "Did you mean '${hits[0]}'?"
  else
    alps_log "Did you mean one of these?"
    local h
    for h in "${hits[@]}"; do
      alps_log "	$h"
    done
  fi
}

alps_search() {
  local q="${1:-}"
  alps_ensure_dirs
  if [[ -z "$q" ]]; then
    alps_die "usage: alps search <query>"
  fi
  shift || true

  local helper="${ALPS_ROOT}/search_ports.py"
  if [[ ! -f "$helper" ]]; then
    local here
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    [[ -f "$here/search_ports.py" ]] && helper="$here/search_ports.py"
  fi

  if [[ -f "$helper" ]]; then
    local -a dirs=()
    [[ -d "$ALPS_PORTS" ]] && dirs+=(--ports-dir "$ALPS_PORTS")
    [[ -d /usr/share/alps/ports ]] && dirs+=(--ports-dir /usr/share/alps/ports)
    # Optional: builder ports-blfs when ALPS_BUILDER_PORTS is set
    [[ -n "${ALPS_BUILDER_PORTS:-}" && -d "$ALPS_BUILDER_PORTS" ]] \
      && dirs+=(--ports-dir "$ALPS_BUILDER_PORTS")
    if ! python3 "$helper" search "$q" "$@" \
      "${dirs[@]}" \
      --installed-dir "${ALPS_STATE}/installed"
    then
      return 1
    fi
    return 0
  fi

  # Fallback: plain substring grep if helper missing
  alps_log "warning: search_ports.py missing at ${ALPS_ROOT}/search_ports.py"
  alps_log "hint: run 'alps self-update' (after publishing ALPS 0.2.16+) or reinstall extras-alps"
  local -a names=()
  local line
  while IFS= read -r line; do
    [[ -n "$line" ]] && names+=("$line")
  done < <(
    {
      find "$ALPS_PORTS" /usr/share/alps/ports -name 'meta.yaml' 2>/dev/null \
        | while read -r m; do basename "$(dirname "$m")"; done
      find "$ALPS_PORTS" /usr/share/alps/ports -name '*.alps.port' 2>/dev/null \
        | sed 's|.*/||; s/\.alps\.port$//'
      find "$ALPS_PORTS" /usr/share/alps/ports -name '*.port.sh' 2>/dev/null \
        | sed 's|.*/||; s/\.port\.sh$//'
    } | sort -u | grep -i -- "$q" || true
  )
  if [[ ${#names[@]} -eq 0 ]]; then
    alps_log "No ports matching '$q' (is 'alps sync' done?)."
    return 1
  fi
  local n
  printf '%s\n' "STATUS     NAME"
  printf '%s\n' "------     ----"
  for n in "${names[@]}"; do
    if alps_is_installed "$n"; then
      printf '%-10s %s\n' "installed" "$n"
    else
      printf '%-10s %s\n' "available" "$n"
    fi
  done
}

alps_list() {
  alps_ensure_dirs
  local f
  for f in "${ALPS_STATE}/installed/"*.meta; do
    [[ -f "$f" ]] || continue
    local name version when
    name="$(basename "$f" .meta)"
    version="$(awk -F= '/^version=/{print $2; exit}' "$f")"
    when="$(awk -F= '/^installed_at=/{print $2; exit}' "$f")"
    printf '%-24s %-16s %s\n' "$name" "${version:-?}" "${when:-}"
  done
}

alps_info() {
  local name="${1:-}"
  [[ -n "$name" ]] || alps_die "usage: alps info <name>"
  local meta
  meta="$(alps_installed_meta "$name")"
  if [[ -f "$meta" ]]; then
    echo "status=installed"
    cat "$meta"
    # Also show port recipe path if present
    local dir
    if dir="$(alps_port_dir "$name" 2>/dev/null)"; then
      echo "port_dir=$dir"
    fi
    return 0
  fi
  local dir
  if dir="$(alps_ensure_port_dir "$name" 2>/dev/null)"; then
    echo "status=available"
    echo "port_dir=$dir"
    cat "$dir/meta.yaml"
    return 0
  fi
  local legacy
  if legacy="$(alps_legacy_port_sh "$name")"; then
    echo "status=available"
    echo "port=$legacy"
    echo "legacy=1"
    return 0
  fi
  alps_log "error: unknown package: $name"
  alps_print_did_you_mean package "$name"
  exit 1
}

alps_bootscript() {
  local target="${1:-}"
  [[ -n "$target" ]] || alps_die "usage: alps bootscript install-<name> | <name>"
  local tree="${ALPS_BOOTSCRIPTS:-/usr/share/alps/bootscripts}"
  [[ -d "$tree" ]] || alps_die "bootscripts not found at $tree"
  case "$target" in
    install-*)
      make -C "$tree" "$target"
      ;;
    *)
      make -C "$tree" "install-$target"
      ;;
  esac
}

alps_unit() {
  local target="${1:-}"
  [[ -n "$target" ]] || alps_die "usage: alps unit install-<name> | <name>"
  local tree="${ALPS_SYSTEMD_UNITS:-/usr/share/alps/systemd-units}"
  [[ -d "$tree" ]] || alps_die "systemd units not found at $tree"
  [[ -f "$tree/Makefile" ]] || alps_die "systemd units Makefile missing at $tree"
  case "$target" in
    install-*)
      make -C "$tree" "$target"
      ;;
    *)
      make -C "$tree" "install-$target"
      ;;
  esac
}

alps_run_port() {
  local script="$1"
  [[ -f "$script" ]] || alps_die "port not found: $script"
  alps_log "running port $script"
  export LFS="${LFS:-/}"
  export LFS_SOURCES="${ALPS_SOURCES:-${ALPS_STATE}/sources}"
  export LFS_WORK="${ALPS_WORK:-${ALPS_STATE}/work}"
  alps_export_build_jobs
  mkdir -p "$LFS_SOURCES" "$LFS_WORK"
  bash "$script"
}
