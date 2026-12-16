# LaunchInfra Expansion Design: Ports Table, `--renew --new`, Brownfield Migration & Lab User Manager

**Date:** 2026-12-16
**Status:** Draft (pending approval)

---

## 1. Intent & Why

LaunchInfra currently excels at provisioning fresh Nginx virtual hosts with automatic Let's Encrypt SSL on clean servers. In real-world lab and production environments, four operational gaps limit its day-to-day usefulness:

1. **Port visibility:** `launchinfra ports` prints a bare `Porta N: processo` list, which does not show bindings, PIDs, Docker container names, or which LaunchInfra project owns a port.
2. **Deferred SSL issuance:** When a project is created with `--no-ssl` (or SSL fails due to DNS/backend readiness), `launchinfra --renew <projeto>` currently refuses to run because no `ssl_certificate` directive exists yet.
3. **Brownfield adoption:** Operators with existing projects or servers already running Nginx cannot easily adopt existing folders/vhosts or run `setup-nginx` without risking overwriting `/etc/nginx/sites-available/default`.
4. **Multi-user lab organization:** Lab administrators want to onboard users via SSH keys (respecting existing `sshd` rules), without `sudo`, confined to their own workspace where they can freely run dev tools (`node`, `python3`, `git`, `docker`, etc.) and `launchinfra` to publish services.

## 2. Goals, Non-Goals & Anti-Goals

### Goals
- Provide a `docker ps`-style aligned table for `launchinfra ports` correlating system sockets, Docker containers (when Docker is installed), and LaunchInfra Nginx configs.
- Allow issuing an initial SSL certificate on an HTTP-only project via `launchinfra --renew <projeto> --new`.
- Make `setup-nginx` safe on already-running servers (backup + non-destructive detection) and provide frictionless migration via `--root <dir>` and `launchinfra adopt`.
- Provide `launchinfra user` (root-only admin subcommand) to create/list/inspect/remove lab users with SSH keys, `launchinfra` group access (no general `sudo`), workspace folder locking, and full non-sudo dev command support (`node`, `git`, `docker`, etc.) on **any standard Linux server** with zero extra third-party shell dependencies.

### Non-Goals
- Full VM/hypervisor or kernel-level container orchestration (e.g., LXC/Incus/Proxmox) per user.
- Requiring Docker Rootless or `lshell` to be installed for `launchinfra user` to work.
- Automatically migrating Apache/Caddy configs to Nginx (only detecting port 80/443 conflicts and reporting them clearly).

### Anti-Goals
- **Breaking running production sites:** `setup-nginx` or `adopt` must never silently overwrite active Nginx configs or reload broken configs.
- **Privilege escalation via `launchinfra-helper`:** `launchinfra user` operations (useradd, sshd_config, chmod/chown of home dirs) must NEVER be exposed through `launchinfra-helper` to unprivileged users — they must require direct `root` execution (`sudo launchinfra user ...`).
- **Breaking developer ergonomics:** Lab users must not hit broken pipes (`|`), `&&`, `node`, `npm`, `git`, or `docker` due to overly aggressive shell restrictions.

## 3. Constraints

- **Pure Bash CLI** following LaunchInfra's existing architecture (`src/launchinfra.sh` + `src/lib/*.sh`, packaged via `Makefile` and `debian/`).
- **ShellCheck clean:** all modified and new scripts must pass `shellcheck src/*.sh src/lib/*.sh`.
- **Universal Linux compatibility:** must work on standard Debian/Ubuntu servers without requiring optional packages like `lshell`, `podman`, or `dockerd-rootless`.
- **Existing security model preserved:** non-root users continue using `run_helper` -> `/usr/local/bin/launchinfra-helper` for Nginx/Certbot operations only.

---

## 4. Approaches Considered & Decisions

### Feature 1 & 2 (`ports` table + `--renew --new`)
Single natural approach extending existing functions in `src/lib/utils.sh`, `src/lib/nginx_project.sh`, and `src/lib/cli.sh` (plus `launchinfra-helper` for `docker-ps` if needed by non-root users).

### Feature 3 (Migration & Brownfield Server)
- **Option A (Picked): Non-destructive `setup-nginx` + `--root <dir>` + `launchinfra adopt`**
  - Safe by default on running servers (backs up `default`, skips overwrite if customized unless `--force`, audits port 80/443 and existing sites).
  - Supports migrating both raw app folders (`--root /path`) and existing Nginx vhost files (`launchinfra adopt`).
- **Option B (Rejected): Documentation-only migration + `--root`**
  - Leaves operators manually editing Nginx configs and risks `setup-nginx` clobbering production `default`.

### Feature 4 (Lab User Manager — `launchinfra user`)
- **Option A (Rejected): `ChrootDirectory` SSH + socket daemon**
  - Kernel-level jail, but breaks `node`/`git`/`docker`/`launchinfra` unless replicating binaries and building a host bridge daemon. Too heavy and fragile across servers.
- **Option B (Rejected): `lshell` + mandatory Docker Rootless**
  - Strong isolation, but requires `lshell` and `uidmap`/`dbus-user-session` rootless Docker setup — conflicts with the requirement to work universally on any server like a lightweight VM.
- **Option C (Picked): Universal Linux isolation (`chmod 700` + `umask 027` + read-only Bash workspace `cd`-lock) + SSH drop-in + optional `--docker` group**
  - Works on 100% of Linux servers with zero extra dependencies.
  - Lets users run `node`, `npm`, `python3`, `git`, `docker`, `launchinfra`, create/enter subfolders freely, while blocking `cd` outside their workspace and using OS permissions (`chmod 700`) to isolate users from each other and lack of `sudo` to protect the host.
  - Explicitly warns the admin when `--docker` is enabled that host `docker` group membership grants root-equivalent container privileges (organizational guardrail, not a hostile-tenant sandbox).

---

## 5. Detailed Design

### 5.1 `launchinfra ports` (`docker ps`-style table)

**Location:** `src/lib/utils.sh` (`list_ports`, `parse_ports`), `debian/postinst` (`launchinfra-helper`).

- Output format (aligned columns using `printf` / `awk`):
  ```text
  PORT    PROTO  BIND          PID/PROCESS        CONTAINER / DOCKER     LAUNCHINFRA PROJECT
  80      tcp    0.0.0.0       1042/nginx         -                      (nginx proxy)
  3000    tcp    0.0.0.0       4812/docker-proxy  meu-api (Up 2 hours)   api (api.lab.com)
  5432    tcp    127.0.0.1     901/postgres       -                      -
  ```
- **Data sources:**
  1. `ss -tulnp` (via `run_helper ss-ports` with local `ss`/`netstat` fallback) extracting: protocol (`tcp`/`udp`), bind address (`0.0.0.0`, `127.0.0.1`, `[::]`), port, PID, and process name.
  2. **Docker enrichment (optional, graceful fallback):** if `docker` binary exists, query `docker ps --format '{{.Names}}\t{{.Status}}\t{{.Ports}}'` (directly if user has access, or via a new read-only `docker-ps` action in `launchinfra-helper` so non-root `launchinfra` users can still see which container owns a port without needing `docker` group). Map published host ports to container name + status.
  3. **LaunchInfra enrichment:** scan `/etc/nginx/sites-available/*` (filtered by user ownership unless `root`) for `proxy_pass http://127.0.0.1:<PORT>` (or `localhost:<PORT>`) and extract project name + `server_name`.
- Deduplicate IPv4/IPv6 dual-stack listeners cleanly (or show distinct bind addresses when different, e.g. `0.0.0.0` vs `127.0.0.1`).

### 5.2 `launchinfra --renew <projeto> --new`

**Location:** `src/lib/cli.sh`, `src/lib/nginx_project.sh` (`renew_ssl`).

- **CLI syntax:**
  - `launchinfra --renew <projeto>` — existing behavior: renews an existing SSL certificate. If the project has no `ssl_certificate` in its Nginx config, log a clear error/hint:
    `Projeto '<projeto>' ainda nao possui SSL. Use: launchinfra --renew <projeto> --new`
  - `launchinfra --renew <projeto> --new [--force]` — emits a brand-new SSL certificate for an HTTP-only project.
- **Flow for `--new`:**
  1. Verify project exists and belongs to `$REAL_USER` (or `root`).
  2. If `ssl_certificate` already exists in `$config_file`, warn that SSL is already configured and suggest running `launchinfra --renew <projeto>` without `--new` (unless `--force` is passed).
  3. Validate `EMAIL` is configured (`launchinfra config --email ...`).
  4. Extract `domain` from `server_name` in `$config_file`.
  5. Check DNS propagation via `check_dns_propagation "$domain"` (interactive confirmation if pending, or bypassed with `--force`, aborted in non-interactive mode without `--force` — matching `create_project`).
  6. Reuse the safe `default` server isolation pattern (backup `default` to `mktemp -d`, disable `default`, reload Nginx, run `certbot --nginx -d "$domain" --non-interactive --agree-tos -m "$EMAIL" --redirect --preferred-challenges http`, always restore `default` and reload Nginx).
  7. Verify `ssl_certificate` was written to `$config_file` and report `https://$domain`.
- Update `create_project` fallback hints (lines 208, 232, 301) to recommend `launchinfra --renew $PROJETO --new`.

### 5.3 Migration & Brownfield Server Adoption

**Location:** `src/lib/nginx_project.sh`, `src/lib/cli.sh`, `src/lib/utils.sh`, `debian/postinst`.

#### A. Safe `setup-nginx` on Already-Running Servers
- `launchinfra setup-nginx [--force]`
- Before modifying `/etc/nginx/sites-available/default`:
  1. Check what is listening on ports 80 and 443. If another web server (e.g., `apache2`, `caddy`, `httpd`) holds port 80/443, warn clearly and abort unless `--force`.
  2. Count existing enabled sites in `/etc/nginx/sites-enabled/` (excluding `default`).
  3. Ensure `/var/www/projetos` and `/var/www/letsencrypt` exist with proper permissions.
  4. Check `/etc/nginx/sites-available/default`:
     - If it does **not** exist or is already LaunchInfra's default (`# Default server - LaunchInfra`) or `--force` is passed: back up existing `default` (if any) to `/etc/launchinfra/backups/default.<timestamp>.bak`, write the LaunchInfra wildcard default config, test with `nginx -t` (rolling back on failure), and reload.
     - If a **custom** `default` already exists and `--force` is **not** passed: do **not** overwrite it! Back it up, leave it untouched, log a clear message explaining that existing sites were preserved and LaunchInfra is ready to run side-by-side (new projects with explicit `server_name` work immediately without replacing `default`).
  5. Print a short summary of existing sites detected and next steps (`launchinfra adopt` or `launchinfra <projeto>`).

#### B. Creating a Project Pointing to an Existing Folder (`--root <dir>`)
- `launchinfra <projeto> --root /caminho/existente [--domain dom] [--preset spa] [--no-ssl]`
- Validates the directory exists and resolves its canonical path (`realpath`).
- **Ownership check (builder call — security):** non-root users may only use `--root` pointing to a directory they own (`stat -c '%U'` equals `$REAL_USER`). `root` may point `--root` to any directory. This prevents a lab user from pointing Nginx (`www-data`) at another user's `/var/www/projetos/<other>` directory.
- Does **not** create/overwrite `index.html` inside the existing folder.
- Sets `root <dir>;` in the generated Nginx vhost.
- Checks whether `www-data` can traverse/read the path; if not, prints an actionable hint (e.g., `chmod o+rx` on parent dirs) without blindly `chown`-ing the user's existing repo.
- Works seamlessly with `--preset`, `--domain`, `--no-ssl`, and `--dry-run`.

#### D. Lifecycle Behavior for `--root` and `adopt`ed Projects (builder call)
- **`--info <projeto>`:** reads the actual `root` directive from `$config_file` when present, falling back to `$USER_DIR/$project`.
- **`rm` / `--remove <projeto>`:** NEVER deletes files outside `/var/www/projetos/`. If the project's `root` is outside `$USER_DIR/$project` (external `--root` or `adopt`ed path), `rm` removes only the Nginx vhost (and optionally SSL cert) and logs `Diretorio externo (<root>) preservado.`, even when `-y` is passed.
- **`--backup <projeto>`:** always archives the Nginx config; archives web files only when inside `/var/www/projetos/` (preserving `launchinfra-helper`'s strict `check_www_path` whitelist) and logs a clear note if an external `root` directory was skipped.

#### C. Adopting an Existing Nginx Virtual Host (`launchinfra adopt`)
- `launchinfra adopt <arquivo-nginx> [nome-projeto] [--dry-run]`
  - `<arquivo-nginx>` can be a filename inside `/etc/nginx/sites-available/` (e.g., `meusite.conf`) or a full path.
  - `[nome-projeto]` defaults to a sanitized version of `<arquivo-nginx>` (stripping `.conf` and invalid chars).
- **Access control:**
  - `root` can adopt any vhost in `/etc/nginx/sites-available/`.
  - Non-root users can adopt only if the file is readable and they are adopting into their own `$REAL_USER-$PROJETO` namespace (wait — modifying/disabling another system vhost affects global Nginx, so `adopt` should either require `root` OR let `root` specify `--owner <user>` to assign ownership to a lab user!).
  - **Decision (builder call):** `launchinfra adopt` requires `root` (`sudo launchinfra adopt <arquivo> [projeto] [--owner <user>]`) because it reads/disables arbitrary existing Nginx vhosts on the server. When `--owner <user>` is given, the adopted vhost is named `<user>-<projeto>` so that user can manage it with `launchinfra` going forward.
- **Flow:**
  1. Back up the original file to `/etc/launchinfra/backups/<orig>.<timestamp>.bak`.
  2. Copy content to `/etc/nginx/sites-available/$NGINX_NAME`.
  3. Prepend `# Projeto: $PROJETO | Usuario: $OWNER (adotado de $ORIG)` header if missing.
  4. Inject `# --- [launchinfra:snippets:start] ---` and `# --- [launchinfra:snippets:end] ---` inside the first `server {` block (if not already present) so `launchinfra mod` works immediately.
  5. Disable the old symlink in `/etc/nginx/sites-enabled/` and enable `$NGINX_NAME` (avoiding duplicate `server_name` conflicts).
  6. Run `nginx -t`. If it fails, automatically restore the old symlink, remove the new file, and report the error. If it succeeds, reload Nginx.

### 5.4 Lab User Organizer (`launchinfra user`)

**Location:** New module `src/lib/users.sh` (sourced by `src/launchinfra.sh`, installed by `Makefile`), CLI dispatch in `src/lib/cli.sh`, bash completion updated.

All `launchinfra user` commands require `root` (`[ "$(id -u)" != "0" ]` -> error: `Execute como root: sudo launchinfra user ...`).

#### Subcommands
- `launchinfra user add <usuario> [opcoes]` — **Zero-friction default:** running just `sudo launchinfra user add joao` works out of the box using system defaults (configurable once via `launchinfra user defaults` or `/etc/launchinfra/launchinfra.conf`).
  - `--quota <tamanho|none>` (disk quota for the user's workspace, e.g. `5G`, `10G`, `500M`, `none`; default from `USER_DISK_QUOTA`, built-in default `5G`).
  - `--ssh-key "<pubkey>"` or `--ssh-key-file <path>` (optional; validates `ssh-ed25519|ssh-rsa|ecdsa-sha2-*`). **Auto-generation default:** if neither `--ssh-key` nor `--ssh-key-file` is passed, LaunchInfra automatically generates an Ed25519 login keypair (`ssh-keygen -t ed25519 -N ""`), installs the public key into `/home/<usuario>/.ssh/authorized_keys`, saves the private key securely at `/root/launchinfra-keys/<usuario>_id_ed25519` (`chmod 600`), and prints the ready-to-send file path and `ssh -i` command for the admin to hand to the user.
  - `--dir <caminho>` (override workspace path; default from `USER_WORKSPACE_BASE`, built-in default `/var/www/projetos/<usuario>`).
  - `--docker` / `--no-docker` (adds user to `docker` group if present; default from `USER_ENABLE_DOCKER`, built-in default `true` with a clear security notice).
  - `--no-lock` (skips the Bash workspace `cd`-lock if unrestricted navigation is wanted).
- `launchinfra deploy-key [nome] [--host <host>]` — **User-facing (no sudo required):** generates an Ed25519 deploy key in `~/.ssh/deploy_<nome>` (default `github`), configures `~/.ssh/config` with `IdentityFile` and `IdentitiesOnly yes` (using `Host github.com` for default or `Host github-<nome>` with `HostName github.com` for per-repo deploy keys), sets `chmod 600`, prints the public key ready to paste in GitHub -> Settings -> Deploy keys, and shows the exact `git clone` URL to use. Also supports `launchinfra deploy-key ls` to list existing deploy keys.
- `launchinfra user defaults [--quota <tam>] [--dir-base <dir>] [--docker <true|false>] [--show]` — sets/displays the global defaults in `/etc/launchinfra/launchinfra.conf` so admins only need to run `sudo launchinfra user add <usuario>`.
- `launchinfra user ls | list` — lists users managed by LaunchInfra (showing username, workspace, disk usage/quota, SSH key count, Docker access, lock status, and project count).
- `launchinfra user info <usuario>` — detailed status of a lab user (including `df -h` disk usage vs quota).
- `launchinfra user key <usuario> <add|rm|ls> [chave|indice]` — manages `~/.ssh/authorized_keys` cleanly.
- `launchinfra user rm <usuario> [--remove-files] [-y]` — **Builder call:**
  - Registry `/etc/launchinfra/users.conf` records `CREATED_BY_LAUNCHINFRA=1|0`, `WORKSPACE`, `QUOTA`, `DISK_IMG`. `user rm` only deletes the Linux account (`userdel`) when `CREATED_BY_LAUNCHINFRA=1`; for pre-existing accounts it only removes them from `launchinfra`, cleans up the SSH drop-in, and restores/removes the workspace guard.
  - Active Nginx vhosts (`<usuario>-*`): by default `user rm` disables them (removes symlinks in `sites-enabled` and reloads Nginx) so nothing is silently destroyed; with `--remove-files`, it also removes the user's vhosts, unmounts and deletes their loopback disk image (`/var/lib/launchinfra/disks/<usuario>.img` + `/etc/fstab` entry), and removes their workspace/home.

#### Workspace Isolation, Disk Quota & "VM-like" Experience
1. **User creation:** `useradd -m -s /bin/bash <usuario>` (if user does not exist), locked password (`passwd -l` so SSH key login is enforced by default), added to group `launchinfra` (and `docker` if enabled), explicitly **not** in `sudo`/`wheel`.
2. **Per-User Disk Quota (Universal Loopback Virtual Disk):**
   - When quota is enabled (default `5G`), creates a sparse ext4 disk image at `/var/lib/launchinfra/disks/<usuario>.img` (`truncate -s <QUOTA>` + `mkfs.ext4 -q -F`), mounts it at the user's workspace (`/var/www/projetos/<usuario>`), and registers a tagged entry in `/etc/fstab` (`# launchinfra-user:<usuario>`) so it remounts automatically after reboot.
   - Works on **any standard Linux server** without needing `usrquota` mount flags on `/`, gives a hard kernel-enforced disk ceiling (`df -h .` shows the user's exact quota like a VM!), and ensures both dev code and hosted web projects share the same quota.
   - Graceful fallback: if loopback mounting is unavailable (e.g., inside an unprivileged container), tries `setquota` if available, or creates a regular directory with a clear warning.
3. **Filesystem isolation:**
   - `/home/<usuario>`: `chmod 700`, owned by `<usuario>:<usuario>` (hosts `~/.ssh` and `~/.config/launchinfra`).
   - Workspace `/var/www/projetos/<usuario>` (the mounted quota disk): `chmod 750`, owned by `<usuario>:www-data` (so Nginx can serve static files while other lab users cannot read it!).
   - Symlink `/home/<usuario>/projetos -> /var/www/projetos/<usuario>` and login shell lands directly inside `/var/www/projetos/<usuario>`.
   - `umask 027` in their shell profile.
4. **Zero-dependency Workspace `cd`-Lock (`/etc/launchinfra/workspace-guard.sh`):**
   - Installed as root-owned `644`.
   - Sourced from a root-owned `/home/<usuario>/.bash_profile` and `/home/<usuario>/.bashrc` (`root:root 644`), with best-effort `chattr +i` (**builder call:** prevents the user from deleting/renaming `.bashrc`/`.bash_profile` inside their own `$HOME` on ext4/xfs, degrading gracefully on filesystems without immutable attributes; `user rm` / `user add` runs `chattr -i` before modifying or cleaning up). User-editable aliases/exports can live in `~/.bashrc.user`, sourced *after* the readonly guard is active.
   - Automatically `cd`s into the user's workspace on login and overrides `cd`, `pushd`, `popd` with `readonly -f` Bash functions:
     - Resolves the target path with `realpath -m` (or `readlink -f`).
     - Allows navigation anywhere inside their workspace (`/var/www/projetos/<usuario>` and `/home/<usuario>`) including creating and entering any subfolders.
     - Blocks navigation outside those roots (`Acesso restrito ao seu workspace: /var/www/projetos/<usuario>`).
     - Keeps `node`, `npm`, `npx`, `python3`, `git`, `docker`, `docker compose`, `launchinfra`, pipes, subshells, etc. working 100% natively.
   - Marks `LAUNCHINFRA_WORKSPACE` as `readonly` and tracks managed users in `/etc/launchinfra/users.conf` (simple key-value / colon-delimited registry).
5. **SSH Rules Respect (`/etc/ssh/sshd_config` & `sshd_config.d`):**
   - Reads `/etc/ssh/sshd_config` and `/etc/ssh/sshd_config.d/*.conf`.
   - Checks if `PubkeyAuthentication no` is set -> warns the admin.
   - Checks if `AllowUsers` or `AllowGroups` is active:
     - If `AllowGroups` is active and doesn't include `launchinfra`, or if `AllowUsers` is active: writes a managed drop-in `/etc/ssh/sshd_config.d/90-launchinfra-users.conf` (when `Include /etc/ssh/sshd_config.d/*.conf` is present) adding the user/group, validates with `sshd -t`, and reloads `sshd` (rolling back the drop-in if `sshd -t` fails).
     - If `sshd_config` does not have `Include /etc/ssh/sshd_config.d/*.conf`, warns and prints the exact line to add to `/etc/ssh/sshd_config` rather than mutating the main file destructively.
   - Never alters existing `Port`, `PasswordAuthentication`, `PermitRootLogin`, or firewall rules.

---

## 6. What's Left to the Builder

- Exact column width calculations and truncation rules for `launchinfra ports` on narrow terminals.
- Exact `launchinfra-helper` action names and path/argument validation for any new helper actions (e.g., `docker-ps`, `backup-nginx`).
- Updating `src/bash-completion/launchinfra`, `debian/postinst` (inline completion + helper), `Makefile`, and `show_help()` / subcommand help functions (`show_user_help`, `show_adopt_help`).
- Writing verification test scripts (dry-run / unit tests for parsing functions like `parse_ports`, `workspace-guard.sh`, CLI dispatch) and running `shellcheck`.
