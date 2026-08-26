# ALPS — AryaLinux Package System

Port-based package manager for AryaLinux (BLFS and extra packages).

Version in tree: **0.2.16**

## Install / update on a running system

```bash
# /etc/alps/repos.conf
ALPS_SELF_GIT="https://github.com/cksjava/alps.git"
ALPS_SELF_BRANCH="main"

# Update ALPS itself (binaries + libraries; does not replace ports)
alps self-update
```

Ports come from a separate repo (`ALPS_REPO_GIT`, typically
[aryalinux-ports](https://github.com/cksjava/aryalinux-ports)):

```bash
alps sync
```

## Layout

```
bin/alps
lib/alps/core.sh
lib/alps/resolve_deps.py
lib/alps/search_ports.py
etc/alps/repos.conf
share/alps/bootscripts/
share/alps/systemd-units/
```

Published by `./bin/aryalinux-upload-alps` from the AryaLinux builder.
