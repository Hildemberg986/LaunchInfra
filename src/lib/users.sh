#!/bin/bash
set -eo pipefail
# Organizador de usuarios para Lab: SSH, cota de disco loopback, confinamento de workspace e acesso LaunchInfra

USERS_REGISTRY="${USERS_REGISTRY:-/etc/launchinfra/users.conf}"
DISKS_DIR="${DISKS_DIR:-/var/lib/launchinfra/disks}"
KEYS_EXPORT_DIR="${KEYS_EXPORT_DIR:-/root/launchinfra-keys}"
SSHD_CONFIG="${SSHD_CONFIG:-/etc/ssh/sshd_config}"
SSHD_DROPIN_DIR="${SSHD_DROPIN_DIR:-/etc/ssh/sshd_config.d}"
WORKSPACE_GUARD_SCRIPT="${WORKSPACE_GUARD_SCRIPT:-/etc/launchinfra/workspace-guard.sh}"
SSHD_BIN="${SSHD_BIN:-/usr/sbin/sshd}"
SSHD_RELOAD_CMD="${SSHD_RELOAD_CMD:-}"

_require_root_user_mgmt() {
    if [ "$(id -u)" != "0" ]; then
        log_error "Execute como root: sudo launchinfra user $*"
        return 1
    fi
}

validate_username() {
    local u="$1"
    [ -n "$u" ] || return 1
    [ "$u" = "root" ] && return 1
    [[ "$u" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]
}

validate_ssh_pubkey() {
    local key="$1"
    [[ "$key" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]]+.*)?$ ]]
}

validate_quota_size() {
    local q="$1"
    [ "$q" = "none" ] && return 0
    [[ "$q" =~ ^[1-9][0-9]*[MG]$ ]]
}

_save_system_config() {
    local key="$1" value="$2"
    local sys_cfg="${CONFIG_FILE_SYSTEM:-/etc/launchinfra/launchinfra.conf}"
    mkdir -p "$(dirname "$sys_cfg")"
    if [ -f "$sys_cfg" ] && grep -q "^${key}=" "$sys_cfg" 2>/dev/null; then
        awk -v k="$key" -v v="$value" \
            'BEGIN{FS=OFS="="} $1==k{$0=k"=\""v"\""}1' \
            "$sys_cfg" > "${sys_cfg}.tmp" && mv "${sys_cfg}.tmp" "$sys_cfg"
    else
        echo "${key}=\"${value}\"" >> "$sys_cfg"
    fi
}

_load_user_defaults() {
    local sys_cfg="${CONFIG_FILE_SYSTEM:-/etc/launchinfra/launchinfra.conf}"
    if [ -r "$sys_cfg" ]; then
        # shellcheck disable=SC1090
        . "$sys_cfg"
    fi
    USER_DISK_QUOTA="${USER_DISK_QUOTA:-5G}"
    USER_WORKSPACE_BASE="${USER_WORKSPACE_BASE:-/var/www/projetos}"
    USER_ENABLE_DOCKER="${USER_ENABLE_DOCKER:-true}"
}

user_defaults() {
    _load_user_defaults
    local quota_arg="" dir_base_arg="" docker_arg="" show_only=0
    local prev=""
    for arg in "$@"; do
        case "$arg" in
        --show) show_only=1 ;;
        --quota | --dir-base | --docker) ;;
        *)
            if [ "$prev" = "--quota" ]; then
                quota_arg="$arg"
            elif [ "$prev" = "--dir-base" ]; then
                dir_base_arg="$arg"
            elif [ "$prev" = "--docker" ]; then
                docker_arg="$arg"
            fi
            ;;
        esac
        prev="$arg"
    done

    if [ "$show_only" -eq 1 ] || { [ -z "$quota_arg" ] && [ -z "$dir_base_arg" ] && [ -z "$docker_arg" ]; }; then
        echo -e "\n${BLUE}=== Padroes de Usuarios LaunchInfra ===${NC}"
        echo "  Cota de disco padrao (USER_DISK_QUOTA):     $USER_DISK_QUOTA"
        echo "  Diretorio base (USER_WORKSPACE_BASE):       $USER_WORKSPACE_BASE"
        echo "  Docker habilitado (USER_ENABLE_DOCKER):     $USER_ENABLE_DOCKER"
        echo "  Arquivo de configuracao:                    ${CONFIG_FILE_SYSTEM:-/etc/launchinfra/launchinfra.conf}"
        return 0
    fi

    if [ -n "$quota_arg" ]; then
        if ! validate_quota_size "$quota_arg"; then
            log_error "Tamanho de cota invalido: '$quota_arg' (ex: 5G, 10G, 500M ou none)"
            return 1
        fi
        _save_system_config "USER_DISK_QUOTA" "$quota_arg"
        log_success "USER_DISK_QUOTA salvo: $quota_arg"
    fi

    if [ -n "$dir_base_arg" ]; then
        if [[ ! "$dir_base_arg" =~ ^/[a-zA-Z0-9._/-]+$ ]] || [[ "$dir_base_arg" =~ \.\. ]]; then
            log_error "Diretorio base deve ser um caminho absoluto seguro (sem espacos ou metacaracteres): $dir_base_arg"
            return 1
        fi
        _save_system_config "USER_WORKSPACE_BASE" "$dir_base_arg"
        log_success "USER_WORKSPACE_BASE salvo: $dir_base_arg"
    fi

    if [ -n "$docker_arg" ]; then
        if [ "$docker_arg" != "true" ] && [ "$docker_arg" != "false" ]; then
            log_error "--docker deve ser 'true' ou 'false'"
            return 1
        fi
        _save_system_config "USER_ENABLE_DOCKER" "$docker_arg"
        log_success "USER_ENABLE_DOCKER salvo: $docker_arg"
    fi
}

_reload_sshd() {
    if [ -n "$SSHD_RELOAD_CMD" ]; then
        eval "$SSHD_RELOAD_CMD"
        return $?
    fi
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        systemctl reload sshd 2>/dev/null || systemctl reload ssh 2>/dev/null || true
    elif command -v service >/dev/null 2>&1; then
        service sshd reload 2>/dev/null || service ssh reload 2>/dev/null || true
    fi
}

# Respeita regras existentes do sshd_config; so cria drop-in se houver AllowGroups/AllowUsers restritivo
update_sshd_dropin() {
    local username="$1"
    [ -f "$SSHD_CONFIG" ] || return 0

    if grep -qiE '^[[:space:]]*PubkeyAuthentication[[:space:]]+no' "$SSHD_CONFIG" 2>/dev/null; then
        log_warning "Aviso SSH: 'PubkeyAuthentication no' esta ativo em $SSHD_CONFIG. Habilite para login por chave."
    fi

    local allow_groups_line allow_users_line
    local scan_files=("$SSHD_CONFIG")
    if [ -d "$SSHD_DROPIN_DIR" ]; then
        local df
        for df in "$SSHD_DROPIN_DIR"/*.conf; do
            [ -f "$df" ] || continue
            [ "$(basename "$df")" = "90-launchinfra-users.conf" ] && continue
            scan_files+=("$df")
        done
    fi
    allow_groups_line=$(grep -hiE '^[[:space:]]*AllowGroups[[:space:]]+' "${scan_files[@]}" 2>/dev/null | head -1 | sed 's/#.*//' | sed 's/[[:space:]]*$//' || true)
    allow_users_line=$(grep -hiE '^[[:space:]]*AllowUsers[[:space:]]+' "${scan_files[@]}" 2>/dev/null | head -1 | sed 's/#.*//' | sed 's/[[:space:]]*$//' || true)

    # Se nao ha restricao AllowGroups/AllowUsers, SSH ja aceita o usuario normalmente
    if [ -z "$allow_groups_line" ] && [ -z "$allow_users_line" ]; then
        return 0
    fi

    local has_include=0
    if grep -qiE '^[[:space:]]*Include[[:space:]]+.*sshd_config\.d' "$SSHD_CONFIG" 2>/dev/null; then
        has_include=1
    fi

    if [ "$has_include" -eq 0 ]; then
        log_warning "SSH possui restricao em $SSHD_CONFIG sem 'Include .../sshd_config.d/*.conf'."
        if [ -n "$allow_groups_line" ]; then
            log_info "Adicione manualmente 'launchinfra' a diretiva AllowGroups em $SSHD_CONFIG."
        fi
        if [ -n "$allow_users_line" ]; then
            log_info "Adicione manualmente '$username' a diretiva AllowUsers em $SSHD_CONFIG."
        fi
        return 0
    fi

    mkdir -p "$SSHD_DROPIN_DIR"
    local dropin="$SSHD_DROPIN_DIR/90-launchinfra-users.conf"
    local backup=""
    if [ -f "$dropin" ]; then
        backup=$(mktemp)
        cp "$dropin" "$backup"
    fi

    {
        echo "# Gerenciado pelo LaunchInfra — nao edite manualmente"
        if [ -n "$allow_groups_line" ]; then
            local groups_val
            groups_val=$(printf '%s' "$allow_groups_line" | sed -E 's/^[[:space:]]*AllowGroups[[:space:]]+//I')
            if [[ " $groups_val " != *" launchinfra "* ]]; then
                echo "AllowGroups $groups_val launchinfra"
            else
                echo "AllowGroups $groups_val"
            fi
        fi
        if [ -n "$allow_users_line" ]; then
            local users_val
            users_val=$(printf '%s' "$allow_users_line" | sed -E 's/^[[:space:]]*AllowUsers[[:space:]]+//I')
            local extra_users=""
            [ -n "$username" ] && extra_users="$username"
            if [ -f "$USERS_REGISTRY" ]; then
                local reg_u
                while IFS='|' read -r reg_u _; do
                    [ -n "$reg_u" ] || continue
                    [[ "$reg_u" == \#* ]] && continue
                    if [[ " $extra_users " != *" $reg_u "* ]]; then
                        extra_users="${extra_users:+$extra_users }$reg_u"
                    fi
                done < "$USERS_REGISTRY"
            fi
            echo "AllowUsers ${users_val}${extra_users:+ $extra_users}"
        fi
    } > "$dropin"
    chmod 644 "$dropin"

    if [ -x "$SSHD_BIN" ]; then
        if ! "$SSHD_BIN" -t >/dev/null 2>&1; then
            log_error "sshd -t falhou apos criar $dropin! Revertendo..."
            if [ -n "$backup" ] && [ -f "$backup" ]; then
                mv "$backup" "$dropin"
            else
                rm -f "$dropin"
            fi
            return 1
        fi
    fi
    [ -n "$backup" ] && rm -f "$backup"
    _reload_sshd
    log_info "Regra SSH atualizada em $dropin"
}

_setup_user_disk_quota() {
    local username="$1" workspace="$2" quota="$3"
    mkdir -p "$workspace"

    if [ "$quota" = "none" ] || [ -z "$quota" ]; then
        echo ""
        return 0
    fi

    mkdir -p "$DISKS_DIR"
    chmod 700 "$DISKS_DIR"
    local img_path="$DISKS_DIR/${username}.img"

    if ! command -v mkfs.ext4 >/dev/null 2>&1; then
        log_warning "mkfs.ext4 nao encontrado; criando workspace sem disco virtual de cota." >&2
        echo ""
        return 0
    fi

    if [ ! -f "$img_path" ]; then
        truncate -s "$quota" "$img_path"
        mkfs.ext4 -q -F -L "li_${username:0:12}" "$img_path" >/dev/null 2>&1
    fi

    if ! mountpoint -q "$workspace" 2>/dev/null; then
        if ! mount -o loop "$img_path" "$workspace" 2>/dev/null; then
            log_warning "Mount loopback indisponivel neste ambiente (ex: container sem loop). Usando pasta normal sem limite de disco." >&2
            rm -f "$img_path"
            echo ""
            return 0
        fi
    fi

    if [ -w /etc/fstab ] && ! grep -q "^# launchinfra-user:${username}$" /etc/fstab 2>/dev/null; then
        printf '# launchinfra-user:%s\n%s %s ext4 loop,defaults,nofail 0 0\n' "$username" "$img_path" "$workspace" >> /etc/fstab
    fi

    echo "$img_path"
}

_install_workspace_guard() {
    local username="$1" home_dir="$2" workspace="$3"
    local guard_src="$WORKSPACE_GUARD_SCRIPT"
    if [ ! -f "$guard_src" ]; then
        local repo_guard
        repo_guard="$(dirname "${BASH_SOURCE[0]}")/workspace-guard.sh"
        if [ -f "$repo_guard" ]; then
            mkdir -p "$(dirname "$guard_src")"
            cp "$repo_guard" "$guard_src"
            chmod 644 "$guard_src"
        fi
    fi

    local f
    for f in "$home_dir/.bash_profile" "$home_dir/.bashrc"; do
        if command -v chattr >/dev/null 2>&1; then
            chattr -i "$f" 2>/dev/null || true
        fi
    done

    cat > "$home_dir/.bash_profile" <<EOF
# Gerenciado pelo LaunchInfra
if [ -f "\$HOME/.bashrc" ]; then
    . "\$HOME/.bashrc"
fi
EOF

    cat > "$home_dir/.bashrc" <<EOF
# Gerenciado pelo LaunchInfra
case \$- in
    *i*) ;;
    *) return;;
esac

export PATH="\$HOME/.local/bin:\$PATH"
if [ "\${_LI_GUARD_LOADED:-0}" != "1" ]; then
    export LAUNCHINFRA_WORKSPACE="${workspace}"
    export LAUNCHINFRA_ALLOWED_ROOTS="${workspace}:${home_dir}"
    if [ -r "${guard_src}" ]; then
        . "${guard_src}"
    fi
fi

if [ -r "\$HOME/.bashrc.user" ]; then
    . "\$HOME/.bashrc.user"
fi
EOF

    chown root:root "$home_dir/.bash_profile" "$home_dir/.bashrc"
    chmod 644 "$home_dir/.bash_profile" "$home_dir/.bashrc"
    if command -v chattr >/dev/null 2>&1; then
        chattr +i "$home_dir/.bash_profile" "$home_dir/.bashrc" 2>/dev/null || true
    fi
}

_registry_set() {
    local username="$1" created_by_li="$2" workspace="$3" quota="$4" disk_img="$5" locked="$6"
    mkdir -p "$(dirname "$USERS_REGISTRY")"
    touch "$USERS_REGISTRY"
    chmod 600 "$USERS_REGISTRY"
    local tmp
    tmp=$(mktemp)
    grep -v "^${username}|" "$USERS_REGISTRY" > "$tmp" 2>/dev/null || true
    printf '%s|%s|%s|%s|%s|%s\n' "$username" "$created_by_li" "$workspace" "$quota" "$disk_img" "$locked" >> "$tmp"
    mv "$tmp" "$USERS_REGISTRY"
    chmod 600 "$USERS_REGISTRY"
}

_registry_get() {
    local username="$1"
    [ -f "$USERS_REGISTRY" ] || return 1
    grep -m1 "^${username}|" "$USERS_REGISTRY" 2>/dev/null
}

user_add() {
    _load_user_defaults

    local username="" quota="$USER_DISK_QUOTA" workspace="" ssh_key="" ssh_key_file=""
    local enable_docker="$USER_ENABLE_DOCKER" locked=1
    local prev=""
    for arg in "$@"; do
        case "$arg" in
        --docker) enable_docker="true" ;;
        --no-docker) enable_docker="false" ;;
        --no-lock) locked=0 ;;
        --quota | --dir | --ssh-key | --ssh-key-file) ;;
        *)
            if [ "$prev" = "--quota" ]; then
                quota="$arg"
            elif [ "$prev" = "--dir" ]; then
                workspace="$arg"
            elif [ "$prev" = "--ssh-key" ]; then
                ssh_key="$arg"
            elif [ "$prev" = "--ssh-key-file" ]; then
                ssh_key_file="$arg"
            elif [ -z "$username" ] && [[ "$arg" != -* ]]; then
                username="$arg"
            fi
            ;;
        esac
        prev="$arg"
    done

    if ! validate_username "$username"; then
        log_error "Nome de usuario invalido: '$username' (use letras minusculas, numeros, _ ou -; nao pode ser root)."
        return 1
    fi
    if ! validate_quota_size "$quota"; then
        log_error "Cota invalida: '$quota' (ex: 5G, 10G, 500M ou none)."
        return 1
    fi

    if [ -n "$ssh_key_file" ]; then
        if [ ! -r "$ssh_key_file" ]; then
            log_error "Arquivo de chave SSH nao encontrado: $ssh_key_file"
            return 1
        fi
        ssh_key=$(head -1 "$ssh_key_file")
    fi
    if [ -n "$ssh_key" ] && ! validate_ssh_pubkey "$ssh_key"; then
        log_error "Chave SSH publica invalida. Use formato ssh-ed25519, ssh-rsa ou ecdsa-sha2-*."
        return 1
    fi

    if [ -n "$workspace" ]; then
        if [[ ! "$workspace" =~ ^/[a-zA-Z0-9._/-]+$ ]] || [[ "$workspace" =~ \.\. ]]; then
            log_error "Diretorio --dir invalido: '$workspace' (use caminho absoluto seguro sem espacos ou ':')."
            return 1
        fi
    else
        workspace="${USER_WORKSPACE_BASE}/${username}"
    fi

    local created_by_li=0
    if id "$username" >/dev/null 2>&1; then
        log_info "Usuario '$username' ja existe no sistema; configurando para LaunchInfra."
    else
        useradd -m -s /bin/bash "$username"
        passwd -l "$username" >/dev/null 2>&1 || true
        created_by_li=1
        log_success "Usuario Linux '$username' criado (sem senha, login apenas via SSH)."
    fi

    if ! getent group launchinfra >/dev/null 2>&1; then
        groupadd launchinfra
    fi
    usermod -aG launchinfra "$username"

    if [ "$enable_docker" = "true" ]; then
        if getent group docker >/dev/null 2>&1; then
            usermod -aG docker "$username"
            log_warning "Usuario '$username' adicionado ao grupo 'docker' (aviso: docker no host tem privilegios elevados; use para labs confiaveis)."
        else
            log_info "Grupo 'docker' nao encontrado neste servidor; pulando acesso Docker."
        fi
    fi

    local home_dir
    home_dir=$(getent passwd "$username" | cut -d: -f6)
    [ -z "$home_dir" ] && home_dir="/home/$username"

    local disk_img=""
    disk_img=$(_setup_user_disk_quota "$username" "$workspace" "$quota")

    # Permissoes isoladas: home 700, workspace 750 (usuario:www-data para Nginx servir estaticos)
    chmod 700 "$home_dir"
    chown "$username:$username" "$home_dir"
    chown "$username:www-data" "$workspace" 2>/dev/null || chown "$username:$username" "$workspace"
    chmod 750 "$workspace"
    ln -sfn "$workspace" "$home_dir/projetos"
    chown -h "$username:$username" "$home_dir/projetos" 2>/dev/null || true

    # SSH authorized_keys (usa chave informada ou gera par Ed25519 pronto para entrega)
    local ssh_dir="$home_dir/.ssh"
    mkdir -p "$ssh_dir"
    chmod 700 "$ssh_dir"
    touch "$ssh_dir/authorized_keys"
    chmod 600 "$ssh_dir/authorized_keys"

    local generated_key_path=""
    if [ -n "$ssh_key" ]; then
        if ! grep -qxF "$ssh_key" "$ssh_dir/authorized_keys" 2>/dev/null; then
            echo "$ssh_key" >> "$ssh_dir/authorized_keys"
        fi
    else
        mkdir -p "$KEYS_EXPORT_DIR"
        chmod 700 "$KEYS_EXPORT_DIR"
        generated_key_path="$KEYS_EXPORT_DIR/${username}_id_ed25519"
        rm -f "$generated_key_path" "${generated_key_path}.pub"
        ssh-keygen -t ed25519 -N "" -C "${username}@launchinfra" -f "$generated_key_path" >/dev/null
        chmod 600 "$generated_key_path"
        chmod 644 "${generated_key_path}.pub"
        cat "${generated_key_path}.pub" >> "$ssh_dir/authorized_keys"
    fi
    chown -R "$username:$username" "$ssh_dir"

    if [ "$locked" -eq 1 ]; then
        _install_workspace_guard "$username" "$home_dir" "$workspace"
    fi

    _registry_set "$username" "$created_by_li" "$workspace" "$quota" "$disk_img" "$locked"
    update_sshd_dropin "$username" || true

    echo ""
    log_success "Usuario '$username' pronto!"
    echo "  Workspace:       $workspace"
    echo "  Cota de disco:   $([ -n "$disk_img" ] && echo "$quota ($disk_img)" || echo "sem limite loopback")"
    echo "  Trava de pasta:  $([ "$locked" -eq 1 ] && echo "Ativa (Bash workspace-guard)" || echo "Desativada")"
    echo "  Sudo:            Bloqueado (apenas comandos LaunchInfra via grupo launchinfra)"
    if [ -n "$generated_key_path" ]; then
        echo ""
        echo -e "${BOLD}${YELLOW}Chave privada SSH gerada para enviar ao usuario:${NC}"
        echo "  Arquivo: $generated_key_path"
        echo "  Acesso:  ssh -i ${username}_id_ed25519 ${username}@<IP-DO-SERVIDOR>"
    fi
    echo ""
    echo "  Dica para repos privados GitHub (o proprio usuario roda sem sudo):"
    echo "    launchinfra deploy-key meu-repo"
}

user_list() {
    echo ""
    printf '%-16s %-28s %-10s %-8s %-8s %s\n' \
        "USUARIO" "WORKSPACE" "COTA" "LOCK" "DOCKER" "PROJETOS"

    local found=0
    if [ -f "$USERS_REGISTRY" ]; then
        local u created ws quota img locked has_docker proj_count
        while IFS='|' read -r u created ws quota img locked; do
            [ -n "$u" ] || continue
            [[ "$u" == \#* ]] && continue
            found=1
            has_docker="nao"
            id -nG "$u" 2>/dev/null | grep -qw docker && has_docker="sim"
            proj_count=$(find "$NGINX_AVAILABLE" -maxdepth 1 -name "${u}-*" 2>/dev/null | wc -l | tr -d ' ')
            printf '%-16s %-28s %-10s %-8s %-8s %s\n' \
                "$u" "${ws:0:28}" "${quota:-none}" "$([ "$locked" = "1" ] && echo "sim" || echo "nao")" "$has_docker" "$proj_count"
        done < "$USERS_REGISTRY"
    fi
    [ "$found" -eq 0 ] && echo "  Nenhum usuario gerenciado. Use: sudo launchinfra user add <usuario>"
}

user_info() {
    local username="$1"
    if [ -z "$username" ]; then
        log_error "Uso: sudo launchinfra user info <usuario>"
        return 1
    fi
    local entry
    entry=$(_registry_get "$username" || true)
    if [ -z "$entry" ]; then
        log_error "Usuario '$username' nao encontrado no registro do LaunchInfra."
        return 1
    fi

    local u created ws quota img locked
    IFS='|' read -r u created ws quota img locked <<< "$entry"
    local home_dir
    home_dir=$(getent passwd "$u" 2>/dev/null | cut -d: -f6)
    [ -z "$home_dir" ] && home_dir="/home/$u"
    local key_count=0
    if [ -f "$home_dir/.ssh/authorized_keys" ]; then
        key_count=$(grep -cE '^(ssh-|ecdsa-)' "$home_dir/.ssh/authorized_keys" 2>/dev/null || true)
        [ -z "$key_count" ] && key_count=0
    fi
    local disk_usage="N/A"
    [ -d "$ws" ] && disk_usage=$(df -h "$ws" 2>/dev/null | awk 'NR==2 {print $3 " / " $2 " (" $5 ")"}' || echo "N/A")

    echo -e "\n${BLUE}=== Usuario: $u ===${NC}"
    echo "  Workspace:       $ws"
    echo "  Home:            $home_dir"
    echo "  Cota configurada:$quota"
    echo "  Uso de disco:    $disk_usage"
    echo "  Disco virtual:   ${img:-nenhum}"
    echo "  Trava de pasta:  $([ "$locked" = "1" ] && echo "Sim" || echo "Nao")"
    echo "  Chaves SSH:      $key_count"
    echo "  Criado pelo LI:  $([ "$created" = "1" ] && echo "Sim" || echo "Nao (pre-existente)")"
}

user_key() {
    local username="$1" action="$2" value="$3"
    if [ -z "$username" ] || [ -z "$action" ]; then
        log_error "Uso: sudo launchinfra user key <usuario> <ls|add|rm> [chave|indice]"
        return 1
    fi
    local home_dir
    home_dir=$(getent passwd "$username" 2>/dev/null | cut -d: -f6)
    if [ -z "$home_dir" ]; then
        log_error "Usuario '$username' nao encontrado no sistema."
        return 1
    fi
    local auth_keys="$home_dir/.ssh/authorized_keys"

    case "$action" in
    ls | list)
        if [ ! -f "$auth_keys" ] || [ ! -s "$auth_keys" ]; then
            echo "  Nenhuma chave SSH cadastrada para $username."
            return 0
        fi
        nl -ba "$auth_keys"
        ;;
    add)
        if ! validate_ssh_pubkey "$value"; then
            log_error "Chave SSH publica invalida."
            return 1
        fi
        mkdir -p "$home_dir/.ssh"
        chmod 700 "$home_dir/.ssh"
        echo "$value" >> "$auth_keys"
        chmod 600 "$auth_keys"
        chown -R "$username:$username" "$home_dir/.ssh"
        log_success "Chave SSH adicionada para $username."
        ;;
    rm | remove | del)
        if [[ ! "$value" =~ ^[1-9][0-9]*$ ]] || [ ! -f "$auth_keys" ]; then
            log_error "Informe um numero de linha valido >= 1 (veja com 'user key $username ls')."
            return 1
        fi
        sed -i "${value}d" "$auth_keys"
        log_success "Chave #$value removida de $username."
        ;;
    *)
        log_error "Acao invalida: $action (use ls, add ou rm)"
        return 1
        ;;
    esac
}

user_remove() {
    local username="" remove_files=0 assume_yes=0
    for arg in "$@"; do
        case "$arg" in
        --remove-files) remove_files=1 ;;
        -y | --yes) assume_yes=1 ;;
        *)
            [ -z "$username" ] && username="$arg"
            ;;
        esac
    done

    if [ -z "$username" ]; then
        log_error "Uso: sudo launchinfra user rm <usuario> [--remove-files] [-y]"
        return 1
    fi

    local entry
    entry=$(_registry_get "$username" || true)
    local created="0" ws="" img=""
    if [ -n "$entry" ]; then
        IFS='|' read -r _ created ws _ img _ <<< "$entry"
    fi

    if [ "$assume_yes" -eq 0 ]; then
        if [ -t 0 ]; then
            local confirm=""
            read -r -p "Remover usuario '$username' do LaunchInfra? (s/N): " confirm
            if [[ ! "$confirm" =~ ^[Ss]$ ]]; then
                log_info "Operacao cancelada."
                return 0
            fi
        else
            log_error "Modo nao-interativo exige '-y' para confirmar a remocao do usuario '$username'."
            return 1
        fi
    fi

    # Desativa (ou remove se --remove-files) vhosts Nginx do usuario
    local cfg base nginx_changed=0
    for cfg in "$NGINX_AVAILABLE/${username}-"*; do
        [ -f "$cfg" ] || continue
        base=$(basename "$cfg")
        rm -f "$NGINX_ENABLED/$base"
        nginx_changed=1
        if [ "$remove_files" -eq 1 ]; then
            rm -f "$cfg"
        fi
    done
    if [ "$nginx_changed" -eq 1 ]; then
        local nginx_bin
        nginx_bin=$(command -v nginx || echo "/usr/sbin/nginx")
        if [ -x "$nginx_bin" ] && "$nginx_bin" -t >/dev/null 2>&1; then
            systemctl reload nginx 2>/dev/null || service nginx reload 2>/dev/null || true
        fi
        if [ "$remove_files" -eq 1 ]; then
            log_info "Vhosts Nginx de '$username' removidos."
        else
            log_info "Vhosts Nginx de '$username' desativados (configs mantidas em sites-available)."
        fi
    fi

    # Destrava .bashrc/.bash_profile se estavam com chattr +i e limpa guard para contas pre-existentes
    local home_dir
    home_dir=$(getent passwd "$username" 2>/dev/null | cut -d: -f6 || echo "/home/$username")
    if command -v chattr >/dev/null 2>&1; then
        chattr -i "$home_dir/.bash_profile" "$home_dir/.bashrc" 2>/dev/null || true
    fi
    if [ "$created" != "1" ]; then
        local rc_f
        for rc_f in "$home_dir/.bash_profile" "$home_dir/.bashrc"; do
            if [ -f "$rc_f" ] && grep -q "^# Gerenciado pelo LaunchInfra" "$rc_f" 2>/dev/null; then
                rm -f "$rc_f"
            fi
        done
    fi

    # Remove do grupo launchinfra
    gpasswd -d "$username" launchinfra >/dev/null 2>&1 || true

    # Desmonta e limpa disco virtual se --remove-files
    if [ "$remove_files" -eq 1 ]; then
        if [ -n "$ws" ] && mountpoint -q "$ws" 2>/dev/null; then
            umount "$ws" 2>/dev/null || umount -l "$ws" 2>/dev/null || true
        fi
        if [ -w /etc/fstab ]; then
            sed -i "/^# launchinfra-user:${username}$/,+1d" /etc/fstab 2>/dev/null || true
        fi
        [ -n "$img" ] && [ -f "$img" ] && rm -f "$img"
        if [ -n "$ws" ] && [ -d "$ws" ] && ! mountpoint -q "$ws" 2>/dev/null; then
            rm -rf "$ws"
        fi
    fi

    # Deleta conta Linux APENAS se foi criada pelo LaunchInfra
    if [ "$created" = "1" ] && id "$username" >/dev/null 2>&1; then
        if [ "$remove_files" -eq 1 ]; then
            userdel -r "$username" 2>/dev/null || userdel "$username" 2>/dev/null || true
        else
            userdel "$username" 2>/dev/null || true
        fi
        log_info "Conta Linux '$username' removida."
    elif id "$username" >/dev/null 2>&1; then
        log_info "Conta pre-existente '$username' preservada (removida apenas do LaunchInfra)."
    fi

    # Remove do registro e atualiza/limpa drop-in SSH
    if [ -f "$USERS_REGISTRY" ]; then
        local tmp
        tmp=$(mktemp)
        grep -v "^${username}|" "$USERS_REGISTRY" > "$tmp" 2>/dev/null || true
        mv "$tmp" "$USERS_REGISTRY"
    fi
    if [ -f "$SSHD_DROPIN_DIR/90-launchinfra-users.conf" ]; then
        if [ -s "$USERS_REGISTRY" ]; then
            update_sshd_dropin "" || true
        else
            rm -f "$SSHD_DROPIN_DIR/90-launchinfra-users.conf"
            _reload_sshd
        fi
    fi

    log_success "Usuario '$username' removido do LaunchInfra."
}

manage_users() {
    local subcmd="${1:-}"
    if [ -z "$subcmd" ] || [ "$subcmd" = "--help" ] || [ "$subcmd" = "-h" ] || [ "$subcmd" = "help" ]; then
        show_user_help
        return 0
    fi

    _require_root_user_mgmt "$@" || return 1
    shift

    case "$subcmd" in
    add | create)
        user_add "$@"
        ;;
    ls | list)
        user_list
        ;;
    info)
        user_info "$@"
        ;;
    key | keys)
        user_key "$@"
        ;;
    rm | remove | del)
        user_remove "$@"
        ;;
    defaults | config)
        user_defaults "$@"
        ;;
    *)
        log_error "Subcomando invalido: $subcmd (consulte 'launchinfra user --help')"
        return 1
        ;;
    esac
}
