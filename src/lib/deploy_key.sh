#!/bin/bash
set -eo pipefail
# Gerenciamento de chaves de deploy SSH (GitHub / GitLab / Bitbucket) para o usuario atual

_deploy_key_remove_ssh_block() {
    local cfg="$1" host_alias="$2"
    [ -f "$cfg" ] || return 0
    local tmp
    tmp=$(mktemp)
    awk -v start="# --- launchinfra:deploy-key:${host_alias}:start ---" \
        -v end="# --- launchinfra:deploy-key:${host_alias}:end ---" '
        $0 == start { skip = 1; next }
        $0 == end { skip = 0; next }
        !skip { print }
    ' "$cfg" > "$tmp"
    mv "$tmp" "$cfg"
    chmod 600 "$cfg"
}

manage_deploy_key() {
    local ssh_dir="${HOME_DIR}/.ssh"
    local ssh_cfg="$ssh_dir/config"

    case "${1:-}" in
    ls | list)
        echo -e "\n${BLUE}=== Chaves de Deploy SSH ($REAL_USER) ===${NC}"
        local found=0
        local f name
        for f in "$ssh_dir"/deploy_*.pub; do
            [ -f "$f" ] || continue
            found=1
            name=$(basename "$f" .pub)
            name="${name#deploy_}"
            echo "  - $name  ($f)"
        done
        [ "$found" -eq 0 ] && echo "  Nenhuma chave de deploy criada. Use: launchinfra deploy-key <nome>"
        return 0
        ;;
    show)
        local name="${2:-github}"
        local pub_file="$ssh_dir/deploy_${name}.pub"
        if [ ! -f "$pub_file" ]; then
            log_error "Chave de deploy '$name' nao encontrada."
            return 1
        fi
        cat "$pub_file"
        return 0
        ;;
    rm | remove | del)
        local name="${2:-}"
        if [ -z "$name" ] || [[ ! "$name" =~ ^[a-zA-Z0-9_-]+$ ]]; then
            log_error "Informe o nome da chave para remover: launchinfra deploy-key rm <nome>"
            return 1
        fi
        local key_file="$ssh_dir/deploy_${name}"
        if [ ! -f "$key_file" ] && [ ! -f "${key_file}.pub" ]; then
            log_error "Chave de deploy '$name' nao encontrada."
            return 1
        fi
        rm -f "$key_file" "${key_file}.pub"
        _deploy_key_remove_ssh_block "$ssh_cfg" "$name"
        log_success "Chave de deploy '$name' removida."
        return 0
        ;;
    --help | -h | help)
        show_deploy_key_help
        return 0
        ;;
    esac

    local name="github" host="github.com"
    local prev=""
    for arg in "$@"; do
        case "$arg" in
        --host) ;;
        *)
            if [ "$prev" = "--host" ]; then
                host="$arg"
            elif [ "$name" = "github" ] && [[ "$arg" != -* ]]; then
                name="$arg"
            fi
            ;;
        esac
        prev="$arg"
    done

    if [[ ! "$name" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        log_error "Nome invalido para chave de deploy: '$name' (use letras, numeros, hifen ou underscore)."
        return 1
    fi
    if [[ ! "$host" =~ ^[a-zA-Z0-9._-]+$ ]]; then
        log_error "Host invalido para chave de deploy: '$host' (ex: github.com, gitlab.com)."
        return 1
    fi

    mkdir -p "$ssh_dir"
    chmod 700 "$ssh_dir"

    local key_file="$ssh_dir/deploy_${name}"
    local pub_file="${key_file}.pub"
    local host_alias
    if [ "$name" = "github" ] && [ "$host" = "github.com" ]; then
        host_alias="github.com"
    else
        local host_prefix="${host%%.*}"
        host_alias="${host_prefix}-${name}"
    fi

    if [ ! -f "$key_file" ]; then
        ssh-keygen -t ed25519 -N "" -C "${REAL_USER}-${name}@launchinfra" -f "$key_file" >/dev/null
        chmod 600 "$key_file"
        chmod 644 "$pub_file"
        log_success "Chave de deploy Ed25519 gerada: $key_file"
    else
        log_info "Chave de deploy '$name' ja existe; exibindo chave publica."
    fi

    touch "$ssh_cfg"
    chmod 600 "$ssh_cfg"
    _deploy_key_remove_ssh_block "$ssh_cfg" "$name"
    cat >> "$ssh_cfg" <<EOF
# --- launchinfra:deploy-key:${name}:start ---
Host ${host_alias}
    HostName ${host}
    User git
    IdentityFile ${key_file}
    IdentitiesOnly yes
# --- launchinfra:deploy-key:${name}:end ---
EOF
    chmod 600 "$ssh_cfg"

    echo ""
    echo -e "${BOLD}${YELLOW}Chave publica (cole em GitHub -> Repo -> Settings -> Deploy keys):${NC}"
    echo ""
    cat "$pub_file"
    echo ""
    echo -e "${BOLD}${GREEN}Como clonar o repositorio privado:${NC}"
    echo "  git clone git@${host_alias}:<usuario-ou-org>/<repositorio>.git"
}
