#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
install -dm755 /usr/bin /usr/lib/alps /etc/alps \
  /var/lib/alps/{ports,installed,packages,work,sources,cache} \
  /usr/share/alps/{ports,bootscripts,systemd-units}
install -vm755 "$ROOT/bin/alps" /usr/bin/alps
install -vm644 "$ROOT/lib/alps/core.sh" /usr/lib/alps/core.sh
install -vm644 "$ROOT/lib/alps/resolve_deps.py" /usr/lib/alps/resolve_deps.py
chmod 755 /usr/lib/alps/resolve_deps.py
if [[ -f "$ROOT/lib/alps/search_ports.py" ]]; then
  install -vm644 "$ROOT/lib/alps/search_ports.py" /usr/lib/alps/search_ports.py
  chmod 755 /usr/lib/alps/search_ports.py
fi
if [[ ! -f /etc/alps/repos.conf ]]; then
  install -vm644 "$ROOT/etc/alps/repos.conf" /etc/alps/repos.conf
else
  install -vm644 "$ROOT/etc/alps/repos.conf" /etc/alps/repos.conf.dist
fi
if [[ -d "$ROOT/share/alps/bootscripts" ]]; then
  rm -rf /usr/share/alps/bootscripts
  cp -a "$ROOT/share/alps/bootscripts" /usr/share/alps/bootscripts
fi
if [[ -d "$ROOT/share/alps/systemd-units" ]]; then
  rm -rf /usr/share/alps/systemd-units
  cp -a "$ROOT/share/alps/systemd-units" /usr/share/alps/systemd-units
fi
echo "ALPS installed → /usr/bin/alps"
alps help >/dev/null || true
