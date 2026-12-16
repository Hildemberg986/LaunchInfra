# LaunchInfra Expansion Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Implement a `docker ps`-style `ports` table, `--renew <proj> --new`, brownfield server/project adoption (`--root`, safe `setup-nginx`, `adopt`), user-facing GitHub `deploy-key` management, and a universal root-only Lab User Organizer (`launchinfra user`) with auto-generated SSH keys, loopback disk quotas, and Bash workspace locking.

**Architecture:** Extend LaunchInfra's modular Bash CLI (`src/launchinfra.sh` + `src/lib/*.sh`) by enhancing `utils.sh` and `nginx_project.sh`, adding focused modules `src/lib/deploy_key.sh` and `src/lib/users.sh` plus the standalone `/etc/launchinfra/workspace-guard.sh`, updating `cli.sh`, `Makefile`, `debian/postinst`, and bash completion. Every feature is backed by executable Bash unit/integration tests under `tests/` using isolated temp directories and stubbed system commands, plus `shellcheck`.

**Tech Stack:** Bash, GNU coreutils (`awk`, `sed`, `realpath`, `truncate`, `stat`), `ss`/`netstat`, `nginx`, `certbot`, `ssh-keygen`, `sshd`, `mkfs.ext4`, `shellcheck`.

**Spec:** [docs/superpowers/specs/2026-12-16-launchinfra-expansion-design.md](../specs/2026-12-16-launchinfra-expansion-design.md)

## Global Constraints

- Pure Bash CLI following `src/launchinfra.sh` + `src/lib/*.sh` architecture; no external runtime dependencies like `lshell`, `podman`, or `dockerd-rootless`.
- All scripts in `src/*.sh` and `src/lib/*.sh` must pass `shellcheck`.
- Non-root privileged Nginx/Certbot operations must go through `run_helper` (`/usr/local/bin/launchinfra-helper`), never raw `sudo`.
- Administrative operations (`setup-nginx`, `adopt`, `user`) must enforce `[ "$(id -u)" != "0" ]` and NEVER be exposed through `launchinfra-helper`.
- `launchinfra rm` (even with `-y`) must NEVER delete files outside `/var/www/projetos/`.
- Non-root `--root <dir>` must validate canonicalized directory ownership (`$REAL_USER`).

## Review Focus

- Dual-stack IPv4/IPv6 listeners and `docker-proxy` lines with multiple port mappings in `ss -tulnp` / `docker ps` output must render cleanly without duplicate noise or misaligned columns.
- `launchinfra --renew <proj> --new` called on a project that already has SSL (without `--force`) must warn and refuse to overwrite, while calling `--renew <proj>` without `--new` on an HTTP-only project must print the `--new` hint.
- `launchinfra rm -y` on a `--root /home/user/myapp` or `adopt`ed project must preserve `/home/user/myapp` untouched while removing only the Nginx vhost.
- `workspace-guard.sh` must block `cd /etc`, `cd ..` above the workspace root, and `cd /var/www/projetos/otheruser` while allowing `mkdir sub && cd sub && cd ..` inside the workspace.
- `launchinfra user add` when `sshd_config` has `AllowGroups` or `AllowUsers` without `Include /etc/ssh/sshd_config.d/*.conf` must not corrupt `/etc/ssh/sshd_config` and must print the exact manual directive; when `Include` is present and `sshd -t` fails, it must roll back the drop-in.

---

### Task 1: `launchinfra ports` (`docker ps`-style aligned table)

**Files:**
- Modify: `src/lib/utils.sh:44-103`
- Modify: `debian/postinst:200-206` (add read-only `docker-ps` action to `launchinfra-helper`)
- Create: `tests/test_ports.sh`

**Interfaces:**
- Consumes: `NGINX_AVAILABLE`, `REAL_USER`, `LAUNCHINFRA_HELPER`, `run_helper`
- Produces: `get_docker_ports_map()`, `get_nginx_ports_map()`, `parse_ports(ss_output, docker_map, nginx_map)`, `list_ports()`

- [ ] **Step 1: Write failing test `tests/test_ports.sh`**

Test cases:
- `test_ports_table_header_and_alignment`: feed mocked `ss -tulnp` output (IPv4 `0.0.0.0:80`, `127.0.0.1:5432`, IPv6 `[::]:3000` + `0.0.0.0:3000` dual-stack), mocked Docker map (`3000` -> `meu-api (Up 2 hours)`), and mocked Nginx config (`api` -> `proxy_pass http://127.0.0.1:3000`, `server_name api.lab.com`). Assert header contains `PORT`, `PROTO`, `BIND`, `PID/PROCESS`, `CONTAINER / DOCKER`, `LAUNCHINFRA PROJECT`; assert row for `3000` shows `meu-api (Up 2 hours)` and `api (api.lab.com)`; assert `5432` shows `127.0.0.1` and `-`.
- `test_ports_dual_stack_dedup`: assert `0.0.0.0:3000` and `[::]:3000` with same process don't produce redundant broken lines.
- `test_ports_without_docker`: assert empty Docker map cleanly renders `-` in the container column.

- [ ] **Step 2: Run test to verify it fails**

Run: `bash tests/test_ports.sh`
Expected: FAIL (old `parse_ports` prints `  Porta 80: nginx` instead of aligned table).

- [ ] **Step 3: Implement `get_docker_ports_map`, `get_nginx_ports_map`, and updated `parse_ports` / `list_ports` in `src/lib/utils.sh` and `docker-ps` in `debian/postinst`**

- `get_docker_ports_map()`: if `docker` exists, run `docker ps --format '{{.Names}}\t{{.Status}}\t{{.Ports}}'` (fallback to `run_helper docker-ps` if non-root lacks Docker socket access), parse published host ports (`0.0.0.0:3000->3000/tcp`, `[::]:3000->3000/tcp`, `127.0.0.1:8080->80/tcp`) into `<port>\t<name> (<status>)` lines.
- `get_nginx_ports_map()`: scan `$NGINX_AVAILABLE/*` (filtered by `$REAL_USER-*` when non-root), extract `proxy_pass` localhost/127.0.0.1 port + project name + `server_name` into `<port>\t<project> (<domain>)` lines.
- `parse_ports(ports_data, docker_map, nginx_map)`: parse `ss -tulnp` / `netstat -tulnp` extracting protocol, bind address, port, PID/process, enrich with Docker + Nginx maps, and print formatted aligned table via `printf`.
- Add `docker-ps) [ -x /usr/bin/docker ] && /usr/bin/docker ps --format '{{.Names}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null || true ;;` to `launchinfra-helper` in `debian/postinst`.

- [ ] **Step 4: Run tests and shellcheck**

Run: `bash tests/test_ports.sh && shellcheck src/lib/utils.sh`
Expected: PASS and 0 shellcheck warnings.

- [ ] **Step 5: Commit**

```bash
git add src/lib/utils.sh debian/postinst tests/test_ports.sh
git commit -m "feat(ports): render docker-ps style table with container and project mapping"
```

---

### Task 2: `launchinfra --renew <projeto> --new [--force]`

**Files:**
- Modify: `src/lib/nginx_project.sh:208,232,301,423-493`
- Modify: `src/lib/cli.sh:68,358-365`
- Create: `tests/test_renew_new.sh`

**Interfaces:**
- Consumes: `check_dns_propagation`, `get_domain_from_config`, `run_helper`, `EMAIL`, `NGINX_AVAILABLE`, `NGINX_ENABLED`, `REAL_USER`
- Produces: `renew_ssl <project> [--new] [--force]`

- [ ] **Step 1: Write failing test `tests/test_renew_new.sh`**

Test cases:
- `test_renew_without_new_on_http_only_fails_with_hint`: config without `ssl_certificate` -> `renew_ssl meu-site` returns non-zero and output contains `--renew meu-site --new`.
- `test_renew_new_on_existing_ssl_warns_without_force`: config with `ssl_certificate` -> `renew_ssl meu-site --new` returns non-zero and tells user SSL already exists.
- `test_renew_new_requires_email`: empty `EMAIL` -> `renew_ssl meu-site --new` returns non-zero with email error.
- `test_renew_new_issues_cert_and_isolates_default`: config without `ssl_certificate`, mocked `run_helper` & `check_dns_propagation` -> `renew_ssl meu-site --new --force` temporarily disables `default`, invokes `certbot --nginx -d ...`, restores `default`, and succeeds.

- [ ] **Step 2: Run test to verify it fails**

Run: `bash tests/test_renew_new.sh`
Expected: FAIL (`renew_ssl` ignores `--new` and rejects HTTP-only projects).

- [ ] **Step 3: Implement `--new` and `--force` in `renew_ssl` (`src/lib/nginx_project.sh`) and update `cli.sh`**

- Parse `<project>`, `--new`, `--force` in `renew_ssl "$@"`.
- In `cli.sh`, pass `shift; renew_ssl "$@"` for `--renew`.
- When `--new` is NOT set and `ssl_certificate` is missing: log warning/error with hint `Use: launchinfra --renew $project --new` and return 1.
- When `--new` IS set:
  - If `ssl_certificate` already exists and `--force` is not set: log warning and return 1.
  - Validate `EMAIL` is non-empty and `domain` is extracted from `server_name`.
  - Check DNS via `check_dns_propagation "$domain"` (interactive prompt / `--force` bypass / non-interactive abort).
  - Isolate `default`, run `certbot --nginx -d "$domain" --non-interactive --agree-tos -m "$EMAIL" --redirect --preferred-challenges http`, always restore `default`, verify `ssl_certificate` in `$config_file`, and print `https://$domain`.
- Update hints in `create_project` (lines 208, 232, 301) to mention `launchinfra --renew $PROJETO --new`.

- [ ] **Step 4: Run tests and shellcheck**

Run: `bash tests/test_renew_new.sh && shellcheck src/lib/nginx_project.sh src/lib/cli.sh`
Expected: PASS and 0 shellcheck warnings.

- [ ] **Step 5: Commit**

```bash
git add src/lib/nginx_project.sh src/lib/cli.sh tests/test_renew_new.sh
git commit -m "feat(ssl): add --new flag to --renew for issuing initial SSL certificates"
```

---

### Task 3: Brownfield Migration (`--root`, safe `setup-nginx`, `launchinfra adopt`)

**Files:**
- Modify: `src/lib/nginx_project.sh` (`create_project`, `remove_project`, `setup_nginx_default`, add `adopt_project`)
- Modify: `src/lib/utils.sh` (`show_project_info`, `backup_project`, add `get_root_from_config`)
- Modify: `src/lib/cli.sh` (`dispatch_cli` for `adopt` and `setup-nginx --force`)
- Create: `tests/test_migration.sh`

**Interfaces:**
- Consumes: `run_helper`, `NGINX_AVAILABLE`, `NGINX_ENABLED`, `USER_DIR`, `REAL_USER`, `check_port`
- Produces: `get_root_from_config(config_file)`, `create_project ... --root <dir>`, `setup_nginx_default [--force]`, `adopt_project <nginx_file> [project_name] [--owner <user>] [--dry-run]`

- [ ] **Step 1: Write failing test `tests/test_migration.sh`**

Test cases:
- `test_create_with_root_points_to_existing_dir_without_overwriting`: existing dir with custom `index.html` -> `create_project app --root "$EXT_DIR" --domain app.test --no-ssl` writes `root $EXT_DIR;` and leaves custom `index.html` intact.
- `test_create_with_root_blocks_non_owner`: non-root user passing a directory owned by someone else fails with `Acesso negado`.
- `test_remove_preserves_external_root_even_with_yes`: `remove_project app -y` removes Nginx vhost but `$EXT_DIR` still exists with its files intact.
- `test_info_reads_external_root`: `show_project_info app` displays `$EXT_DIR`.
- `test_setup_nginx_preserves_custom_default_without_force`: custom `/etc/nginx/sites-available/default` (without `# Default server - LaunchInfra`) is backed up and NOT overwritten unless `--force` is passed.
- `test_adopt_injects_markers_and_rolls_back_on_nginx_error`: `adopt_project` backs up original vhost, creates `$NGINX_NAME` with `# --- [launchinfra:snippets:start] ---` / `end` markers, disables old symlink; and when mocked `nginx-test` fails, restores old symlink and removes new file.

- [ ] **Step 2: Run test to verify it fails**

Run: `bash tests/test_migration.sh`
Expected: FAIL (`--root` not parsed, `adopt_project` not defined, `remove_project` tries to delete `$USER_DIR/$project`).

- [ ] **Step 3: Implement `--root`, safe `setup-nginx`, `adopt_project`, and external-root lifecycle safety**

- Add `get_root_from_config(config_file)` in `src/lib/utils.sh` extracting `root <path>;`.
- Update `show_project_info` and `backup_project` in `src/lib/utils.sh` to inspect `get_root_from_config` and preserve `check_www_path` safety.
- Update `create_project` in `src/lib/nginx_project.sh`:
  - Parse `--root <dir>`, resolve via `realpath`, validate existence, enforce ownership for non-root (`stat -c '%U' "$real_root"` == `$REAL_USER`), skip `mkdir`/`index.html`/`chown-www` on external root, check `www-data` traversal and warn if needed, write `root $real_root;`.
- Update `remove_project` in `src/lib/nginx_project.sh`: check `get_root_from_config`; if root is outside `$USER_DIR/$project`, never call `rm-files` and log preservation message.
- Update `setup_nginx_default` in `src/lib/nginx_project.sh`: accept `--force`, detect non-nginx listeners on 80/443, back up existing `default` to `/etc/launchinfra/backups/`, skip overwrite if custom `default` exists without `--force`, test/rollback with `nginx -t`.
- Implement `adopt_project` in `src/lib/nginx_project.sh` (root-only, supports `--owner <user>` and `--dry-run`, backs up original, injects snippet markers inside first `server {`, swaps symlinks, tests with `nginx -t`, rolls back on failure).
- Wire `adopt` and `setup-nginx "$@"` in `src/lib/cli.sh`.

- [ ] **Step 4: Run tests and shellcheck**

Run: `bash tests/test_migration.sh && shellcheck src/lib/nginx_project.sh src/lib/utils.sh src/lib/cli.sh`
Expected: PASS and 0 shellcheck warnings.

- [ ] **Step 5: Commit**

```bash
git add src/lib/nginx_project.sh src/lib/utils.sh src/lib/cli.sh tests/test_migration.sh
git commit -m "feat(migration): add --root, safe setup-nginx, and launchinfra adopt"
```

---

### Task 4: Workspace Guard Script & `launchinfra deploy-key`

**Files:**
- Create: `src/lib/workspace-guard.sh`
- Create: `src/lib/deploy_key.sh`
- Modify: `src/launchinfra.sh:13` (source `deploy_key`)
- Modify: `src/lib/cli.sh` (dispatch `deploy-key`)
- Create: `tests/test_deploy_key_and_guard.sh`

**Interfaces:**
- Consumes: `REAL_USER`, `HOME_DIR`, `log_info`, `log_success`, `log_error`, `log_warning`
- Produces: `src/lib/workspace-guard.sh` (sources `LAUNCHINFRA_WORKSPACE` + `LAUNCHINFRA_ALLOWED_ROOTS` and defines readonly `cd`/`pushd`/`popd`), `manage_deploy_key(...)`

- [ ] **Step 1: Write failing test `tests/test_deploy_key_and_guard.sh`**

Test cases:
- `test_workspace_guard_allows_subfolders_and_blocks_escape`: in a subshell with `LAUNCHINFRA_WORKSPACE="$TMP/ws"` and `LAUNCHINFRA_ALLOWED_ROOTS="$TMP/ws:$TMP/home"`, source `src/lib/workspace-guard.sh`:
  - `mkdir -p sub/nested && cd sub/nested && cd ..` succeeds.
  - `cd /etc` fails with non-zero and prints `Acesso restrito`.
  - `cd ../..` (escaping above root) fails with non-zero.
  - `pushd /tmp` fails with non-zero.
- `test_deploy_key_generates_ed25519_and_updates_ssh_config`: with `HOME_DIR="$TMP/home"`, run `manage_deploy_key meu-repo`:
  - Creates `$HOME_DIR/.ssh/deploy_meu-repo` (`600`) and `.pub`.
  - Appends `Host github-meu-repo` with `HostName github.com`, `IdentityFile`, `IdentitiesOnly yes` to `$HOME_DIR/.ssh/config` (`600`).
  - Prints the public key and `git clone git@github-meu-repo:<usuario>/<repo>.git`.
- `test_deploy_key_list`: `manage_deploy_key ls` lists `meu-repo`.

- [ ] **Step 2: Run test to verify it fails**

Run: `bash tests/test_deploy_key_and_guard.sh`
Expected: FAIL (`workspace-guard.sh` and `deploy_key.sh` do not exist).

- [ ] **Step 3: Implement `src/lib/workspace-guard.sh`, `src/lib/deploy_key.sh`, and wire `deploy-key` in `src/launchinfra.sh` & `src/lib/cli.sh`**

- `src/lib/workspace-guard.sh`:
  - Validates `LAUNCHINFRA_WORKSPACE`, sets `umask 027`, checks resolved target via `realpath -m` against colon-separated `LAUNCHINFRA_ALLOWED_ROOTS` (defaulting to `$LAUNCHINFRA_WORKSPACE:$HOME`).
  - Defines `readonly -f cd pushd popd` and `readonly LAUNCHINFRA_WORKSPACE LAUNCHINFRA_ALLOWED_ROOTS`.
  - On interactive login, `builtin cd "$LAUNCHINFRA_WORKSPACE"` if cwd is outside allowed roots.
- `src/lib/deploy_key.sh`:
  - `manage_deploy_key`: supports `ls|list`, `rm <nome>`, `--help`, and `<nome> [--host <host>]` (default name `github`, default host `github.com`).
  - Validates `<nome>` (`^[a-zA-Z0-9_-]+$`), runs `ssh-keygen -t ed25519 -N "" -C "$REAL_USER-$name@launchinfra" -f "$key_path"`, sets `700`/`600` permissions, updates `~/.ssh/config` idempotently (avoiding duplicate `Host` blocks), prints the `.pub` key and clone instructions.

- [ ] **Step 4: Run tests and shellcheck**

Run: `bash tests/test_deploy_key_and_guard.sh && shellcheck src/launchinfra.sh src/lib/workspace-guard.sh src/lib/deploy_key.sh src/lib/cli.sh`
Expected: PASS and 0 shellcheck warnings.

- [ ] **Step 5: Commit**

```bash
git add src/lib/workspace-guard.sh src/lib/deploy_key.sh src/launchinfra.sh src/lib/cli.sh tests/test_deploy_key_and_guard.sh
git commit -m "feat(lab): add pure-bash workspace-guard and user deploy-key generator"
```

---

### Task 5: Lab User Organizer (`launchinfra user`)

**Files:**
- Create: `src/lib/users.sh`
- Modify: `src/launchinfra.sh:13` (source `users`)
- Modify: `src/lib/cli.sh` (dispatch `user`)
- Create: `tests/test_users.sh`

**Interfaces:**
- Consumes: `CONFIG_FILE_SYSTEM`, `NGINX_AVAILABLE`, `NGINX_ENABLED`, `log_info`, `log_success`, `log_warning`, `log_error`, `/etc/launchinfra/workspace-guard.sh`
- Produces: `manage_users`, `user_defaults`, `user_add`, `user_list`, `user_info`, `user_key`, `user_remove`, `validate_ssh_pubkey`, `validate_quota_size`, `update_sshd_dropin`

- [ ] **Step 1: Write failing test `tests/test_users.sh`**

Test cases (using temp directories via overridable path vars `USERS_REGISTRY`, `DISKS_DIR`, `SSHD_CONFIG`, `SSHD_DROPIN_DIR`, `SYSTEM_CONFIG_FILE` and stubbed `sshd`):
- `test_validate_ssh_pubkey_and_quota`: validates `ssh-ed25519 AAAA...`, rejects garbage; validates `5G`, `500M`, `none`, rejects `abc`.
- `test_user_defaults_save_and_load`: `user_defaults --quota 10G --dir-base /srv/lab --docker false` writes to temp system config and `--show` prints them.
- `test_sshd_dropin_respects_allowgroups_and_rolls_back_on_error`:
  - When `sshd_config` has `Include .../sshd_config.d/*.conf` and `AllowGroups admins`: `update_sshd_dropin` writes `90-launchinfra-users.conf` with `AllowGroups admins launchinfra`, runs `sshd -t`, and keeps it on success.
  - When stubbed `sshd -t` returns 1: `update_sshd_dropin` deletes the drop-in and returns non-zero.
  - When `sshd_config` has `AllowUsers root` WITHOUT `Include`: `update_sshd_dropin` does NOT modify `sshd_config` and prints manual instruction.
- `test_user_registry_and_non_root_guard`: `manage_users` rejects non-root execution cleanly.

- [ ] **Step 2: Run test to verify it fails**

Run: `bash tests/test_users.sh`
Expected: FAIL (`src/lib/users.sh` does not exist).

- [ ] **Step 3: Implement `src/lib/users.sh` and wire `user` in `src/launchinfra.sh` & `src/lib/cli.sh`**

- Overridable paths for testability: `USERS_REGISTRY="${USERS_REGISTRY:-/etc/launchinfra/users.conf}"`, `DISKS_DIR="${DISKS_DIR:-/var/lib/launchinfra/disks}"`, `KEYS_EXPORT_DIR="${KEYS_EXPORT_DIR:-/root/launchinfra-keys}"`, `SSHD_CONFIG="${SSHD_CONFIG:-/etc/ssh/sshd_config}"`, `SSHD_DROPIN_DIR="${SSHD_DROPIN_DIR:-/etc/ssh/sshd_config.d}"`, `WORKSPACE_GUARD_SCRIPT="${WORKSPACE_GUARD_SCRIPT:-/etc/launchinfra/workspace-guard.sh}"`.
- `user_defaults`: reads/writes `USER_DISK_QUOTA` (default `5G`), `USER_WORKSPACE_BASE` (default `/var/www/projetos`), `USER_ENABLE_DOCKER` (default `true`) in `$CONFIG_FILE_SYSTEM`.
- `user_add`:
  - Validates username (`^[a-z_][a-z0-9_-]{0,31}$`, not `root`).
  - Loads defaults from `$CONFIG_FILE_SYSTEM`, applies flag overrides (`--quota`, `--dir`, `--ssh-key`, `--ssh-key-file`, `--docker`, `--no-docker`, `--no-lock`).
  - Creates Linux user if missing (`useradd -m -s /bin/bash`, `passwd -l`, records `created_by_li=1`; else `created_by_li=0`).
  - Adds to `launchinfra` group (and `docker` if enabled and group exists, printing security notice); never adds to `sudo`/`wheel`.
  - Sets up loopback ext4 disk image (`truncate -s`, `mkfs.ext4 -q -F`, `mount -o loop`, `/etc/fstab` tagged `# launchinfra-user:<user>`) with graceful fallback to `setquota` or regular dir + warning if loopback mount fails.
  - Configures permissions (`chmod 700 /home/<user>`, `chmod 750 <workspace>`, `chown <user>:www-data <workspace>`, symlink `~/projetos -> <workspace>`).
  - Installs workspace guard in root-owned `.bash_profile` and `.bashrc` (`root:root 644` + best-effort `chattr +i`, sourcing `~/.bashrc.user` after guard) unless `--no-lock`.
  - SSH key: if `--ssh-key` or `--ssh-key-file` provided, validates and adds to `~/.ssh/authorized_keys`; otherwise auto-generates Ed25519 pair, adds `.pub` to `authorized_keys`, saves private key to `/root/launchinfra-keys/<user>_id_ed25519` (`chmod 600`), and prints `ssh -i` connection instructions.
  - Calls `update_sshd_dropin` respecting existing `sshd_config`.
  - Saves entry to `$USERS_REGISTRY`.
- `user_list`, `user_info`, `user_key (add|rm|ls)`, `user_remove [--remove-files] [-y]` (unlocks `chattr -i`, disables or removes `<user>-*` Nginx vhosts, unmounts + cleans `/etc/fstab` + deletes `.img` when `--remove-files`, calls `userdel` only when `created_by_li=1`).

- [ ] **Step 4: Run tests and shellcheck**

Run: `bash tests/test_users.sh && shellcheck src/launchinfra.sh src/lib/users.sh src/lib/cli.sh`
Expected: PASS and 0 shellcheck warnings.

- [ ] **Step 5: Commit**

```bash
git add src/lib/users.sh src/launchinfra.sh src/lib/cli.sh tests/test_users.sh
git commit -m "feat(user): add lab user organizer with SSH keys, disk quotas, and workspace lock"
```

---

### Task 6: Packaging, Help Docs, Bash Completion & Full Verification

**Files:**
- Modify: `Makefile:32-44` (install `deploy_key.sh`, `users.sh`, and `/etc/launchinfra/workspace-guard.sh`)
- Modify: `debian/postinst` (ensure `/var/lib/launchinfra/disks` and `/etc/launchinfra/backups` dirs exist; sync inline completion)
- Modify: `src/bash-completion/launchinfra` (add `adopt`, `user`, `deploy-key`, `--new`, `--root`, `--quota`, etc.)
- Modify: `src/lib/cli.sh` (update `show_help`, add `show_user_help`, `show_adopt_help`, `show_deploy_key_help`, and `help user|adopt|deploy-key`)

**Interfaces:**
- Consumes: all commands added in Tasks 1–5
- Produces: complete packaged CLI + help + completions

- [ ] **Step 1: Update `Makefile`, `debian/postinst`, `src/bash-completion/launchinfra`, and help text in `src/lib/cli.sh`**

- Install `src/lib/deploy_key.sh`, `src/lib/users.sh` to `/usr/share/launchinfra/lib/` and `src/lib/workspace-guard.sh` to `/etc/launchinfra/workspace-guard.sh` in `Makefile`.
- Ensure `debian/postinst` creates `/etc/launchinfra/backups` and `/var/lib/launchinfra/disks` and stays synced on completion commands.
- Add concise help screens for `help user`, `help adopt`, `help deploy-key`, and update main `show_help()`.

- [ ] **Step 2: Run full test suite, CLI smoke tests, and ShellCheck across the entire codebase**

Run:
```bash
shellcheck src/*.sh src/lib/*.sh src/bash-completion/launchinfra
bash tests/test_ports.sh
bash tests/test_renew_new.sh
bash tests/test_migration.sh
bash tests/test_deploy_key_and_guard.sh
bash tests/test_users.sh
bash src/launchinfra.sh --help >/dev/null
bash src/launchinfra.sh help user >/dev/null
bash src/launchinfra.sh help adopt >/dev/null
bash src/launchinfra.sh help deploy-key >/dev/null
```
Expected: All tests PASS, 0 shellcheck errors/warnings, all help commands exit 0.

- [ ] **Step 3: Commit**

```bash
git add Makefile debian/postinst src/bash-completion/launchinfra src/lib/cli.sh
git commit -m "chore(packaging): wire new modules, help docs, and bash completions"
```
