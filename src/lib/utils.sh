#!/bin/bash
set -eo pipefail
# utility functions: ports, domain checks, listing, info, backup, ssl check
NGINX_AVAILABLE="/etc/nginx/sites-available"
NGINX_ENABLED="/etc/nginx/sites-enabled"

# Detecta qual ferramenta usar para listar portas (compatibilidade)
detect_port_scanner() {
    if command -v ss >/dev/null 2>&1; then
        echo "ss"
    elif command -v netstat >/dev/null 2>&1; then
        echo "netstat"
    elif command -v lsof >/dev/null 2>&1; then
        echo "lsof"
    else
        echo "none"
    fi
}

check_port() {
    local port=$1
    local scanner
    scanner=$(detect_port_scanner)
    case "$scanner" in
        ss)
            if ss -tuln 2>/dev/null | grep -q ":$port "; then
                return 0
            fi
            ;;
        netstat)
            if netstat -tuln 2>/dev/null | grep -q ":$port "; then
                return 0
            fi
            ;;
        lsof)
            if lsof -i :"$port" 2>/dev/null | grep -q LISTEN; then
                return 0
            fi
            ;;
    esac
    return 1
}

# Mapeia portas publicadas no Docker para "PORTA<TAB>container (status)"
get_docker_ports_map() {
    local docker_out=""
    if command -v docker >/dev/null 2>&1; then
        docker_out=$(docker ps --format '{{.Names}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null || true)
    fi
    if [ -z "$docker_out" ] && [ -x "${LAUNCHINFRA_HELPER:-}" ]; then
        docker_out=$(run_helper docker-ps 2>/dev/null || true)
    fi
    [ -z "$docker_out" ] && return 0

    printf '%s\n' "$docker_out" | awk -F'\t' '{
        name = $1; status = $2; ports = $3
        if (ports == "") next
        n = split(ports, parts, ",")
        for (i = 1; i <= n; i++) {
            p = parts[i]
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", p)
            arrow = index(p, "->")
            if (arrow > 0) {
                host_part = substr(p, 1, arrow - 1)
                c = split(host_part, hp, ":")
                port = hp[c]
                if (port ~ /^[0-9]+$/) {
                    if (!seen[port]++) {
                        printf "%s\t%s (%s)\n", port, name, status
                    }
                }
            }
        }
    }'
}

# Mapeia portas proxy_pass configuradas no Nginx para "PORTA<TAB>projeto (dominio)"
get_nginx_ports_map() {
    [ -d "$NGINX_AVAILABLE" ] || return 0
    local pattern
    if [ "${REAL_USER:-root}" = "root" ]; then
        pattern="$NGINX_AVAILABLE/*"
    else
        pattern="$NGINX_AVAILABLE/${REAL_USER}-*"
    fi

    local config fullname project domain port
    for config in $pattern; do
        [ -f "$config" ] || continue
        port=$(grep -m1 "proxy_pass" "$config" 2>/dev/null | sed -nE 's/.*(127\.0\.0\.1|localhost):([0-9]+).*/\2/p' || true)
        [ -n "$port" ] || continue
        fullname=$(basename "$config")
        if [ "${REAL_USER:-root}" = "root" ]; then
            project="$fullname"
        else
            project="${fullname#"${REAL_USER}"-}"
        fi
        domain=$(grep -m1 "server_name" "$config" 2>/dev/null | awk '{print $2}' | tr -d ';' || true)
        if [ -n "$domain" ]; then
            printf '%s\t%s (%s)\n' "$port" "$project" "$domain"
        else
            printf '%s\t%s\n' "$port" "$project"
        fi
    done
}

# Renderiza tabela alinhada estilo docker ps a partir de ss/netstat -tulnp
# Uso: parse_ports "$ports_data" ["$docker_map"] ["$nginx_map"]
parse_ports() {
    local ports_data="$1"
    local docker_map="${2:-}"
    local nginx_map="${3:-}"

    local rows
    rows=$(printf '%s\n' "$ports_data" | awk '/LISTEN/ {
        proto = "tcp"
        if ($1 ~ /^tcp/) proto = "tcp"
        else if ($1 ~ /^udp/) proto = "udp"

        bind = "*"
        port = ""
        for (i = 1; i <= NF; i++) {
            # Encontra o primeiro campo com :PORTA (IPv4, IPv6 [::]:PORTA ou 127.0.0.53%lo:PORTA)
            n = split($i, a, ":")
            if (n > 1 && a[n] ~ /^[0-9]+$/) {
                port = a[n]
                bind = substr($i, 1, length($i) - length(port) - 1)
                gsub(/%[^]\t ]*/, "", bind)
                if (bind == "*" || bind == "") bind = "0.0.0.0"
                break
            }
        }
        if (port == "") next

        proc = "desconhecido"
        pid = ""
        # Formato ss: users:(("nome",pid=123,fd=4))
        for (i = 1; i <= NF; i++) {
            if (index($i, "users:((") == 1) {
                s = $i
                q1 = index(s, "\"")
                if (q1 > 0) {
                    rest = substr(s, q1 + 1)
                    q2 = index(rest, "\"")
                    if (q2 > 1) {
                        proc = substr(rest, 1, q2 - 1)
                        split(proc, w, " ")
                        proc = w[1]
                    }
                }
                pidx = index(s, "pid=")
                if (pidx > 0) {
                    prest = substr(s, pidx + 4)
                    sub(/[^0-9].*/, "", prest)
                    if (prest ~ /^[0-9]+$/) pid = prest
                }
                break
            }
        }
        # Formato netstat: "PID/nome" na ultima coluna
        if (proc == "desconhecido" && index($NF, "/") > 0) {
            split($NF, np, "/")
            if (np[1] ~ /^[0-9]+$/) pid = np[1]
            if (np[2] != "" && np[2] != "-") proc = np[2]
        }

        proc_col = (pid != "") ? (pid "/" proc) : proc
        # Dedup apenas dual-stack wildcard (0.0.0.0 e [::] na mesma porta+proto+processo);
        # preserva binds especificos distintos (ex: 127.0.0.1 vs 10.0.0.5)
        bind_group = (bind == "0.0.0.0" || bind == "[::]") ? "wildcard" : bind
        key = port "|" proto "|" proc "|" bind_group
        if (!(key in seen) || (seen_bind[key] == "[::]" && bind == "0.0.0.0")) {
            seen[key] = 1
            seen_bind[key] = bind
            seen_port[key] = port
            seen_proto[key] = proto
            seen_proc[key] = proc_col
        }
    }
    END {
        for (k in seen) {
            printf "%s\t%s\t%s\t%s\n", seen_port[k], seen_proto[k], seen_bind[k], seen_proc[k]
        }
    }' | sort -t$'\t' -k1,1n -k3,3)

    printf '%-7s %-6s %-15s %-20s %-24s %s\n' \
        "PORT" "PROTO" "BIND" "PID/PROCESS" "CONTAINER / DOCKER" "LAUNCHINFRA PROJECT"

    if [ -z "$rows" ]; then
        echo "  Nenhuma porta em escuta encontrada."
        return 0
    fi

    local port proto bind proc_col docker_info project_info
    while IFS=$'\t' read -r port proto bind proc_col; do
        [ -n "$port" ] || continue
        docker_info="-"
        project_info="-"
        if [ -n "$docker_map" ]; then
            local dmatch
            dmatch=$(printf '%s\n' "$docker_map" | awk -F'\t' -v p="$port" '$1 == p { print $2; exit }')
            [ -n "$dmatch" ] && docker_info="$dmatch"
        fi
        if [ -n "$nginx_map" ]; then
            local nmatch
            nmatch=$(printf '%s\n' "$nginx_map" | awk -F'\t' -v p="$port" '$1 == p { print $2; exit }')
            [ -n "$nmatch" ] && project_info="$nmatch"
        fi
        printf '%-7s %-6s %-15s %-20s %-24s %s\n' \
            "$port" "$proto" "${bind:0:15}" "${proc_col:0:20}" "${docker_info:0:24}" "$project_info"
    done <<< "$rows"
}

list_ports() {
    echo ""
    local scanner
    scanner=$(detect_port_scanner)
    local ports_data=""
    case "$scanner" in
        ss)
            # Helper privilegiado enxerga o processo de TODAS as portas
            if [ -x "$LAUNCHINFRA_HELPER" ]; then
                ports_data=$(run_helper ss-ports 2>/dev/null) || true
            fi
            # Fallback: ss local (nao ve processo de sockets alheios)
            if ! printf '%s' "$ports_data" | grep -q LISTEN; then
                ports_data=$(ss -tulnp 2>/dev/null || true)
            fi
            ;;
        netstat)
            ports_data=$(netstat -tulnp 2>/dev/null || true)
            ;;
        *)
            echo "  Nenhuma ferramenta disponivel para escanear portas."
            return 0
            ;;
    esac

    local docker_map nginx_map
    docker_map=$(get_docker_ports_map)
    nginx_map=$(get_nginx_ports_map)
    parse_ports "$ports_data" "$docker_map" "$nginx_map"
}

check_domain() {
    local domain=$1
    [ -z "$domain" ] && return 1

    # Verifica arquivo direto
    [ -f "$NGINX_AVAILABLE/$domain" ] && return 0

    # Busca server_name em todos os configs
    # Usa grep com regex que pega o dominio como palavra inteira ou seguido de espaco/ponto-e-virgula
    local base_domain
    base_domain=$(printf '%s' "$domain" | sed 's/\./\\./g')
    if grep -qr "server_name.*[[:space:]]${base_domain}\([[:space:]]\|;\|$\)" "$NGINX_AVAILABLE/" 2>/dev/null; then
        return 0
    fi
    if grep -qr "server_name.*[[:space:]]${base_domain}\([[:space:]]\|;\|$\)" "$NGINX_ENABLED/" 2>/dev/null; then
        return 0
    fi
    return 1
}

list_projects() {
    if [ "$REAL_USER" = "root" ]; then
        echo -e "\n=== Todos os projetos (root) ==="
        local found=0
        for config in "$NGINX_AVAILABLE"/*; do
            [ -f "$config" ] || continue
            found=1
            project_name=$(basename "$config")
            if [ -L "$NGINX_ENABLED/$project_name" ]; then
                echo "  ✓ $project_name (ativo)"
            else
                echo "  ○ $project_name (inativo)"
            fi
        done
        [ "$found" -eq 0 ] && echo "  Nenhum projeto."
    else
        echo -e "\n=== Projetos de $REAL_USER ==="
        local found=0
        for config in "$NGINX_AVAILABLE/$REAL_USER-"*; do
            [ -f "$config" ] || continue
            found=1
            local fullname
            fullname=$(basename "$config")
            local project="${fullname#"$REAL_USER"-}"
            if [ -L "$NGINX_ENABLED/$fullname" ]; then
                echo "  ✓ $project (ativo)"
            else
                echo "  ○ $project (inativo)"
            fi
        done
        [ "$found" -eq 0 ] && echo "  Nenhum projeto."
    fi
}

show_project_info() {
    local project=$1
    [[ "$project" =~ \.\. ]] || [[ "$project" =~ / ]] && {
        log_error "Nome de projeto invalido"
        return 1
    }
    local NGINX_NAME
    [ "$REAL_USER" = "root" ] && NGINX_NAME="$project" || NGINX_NAME="$REAL_USER-$project"
    local config_file="$NGINX_AVAILABLE/$NGINX_NAME"

    [ ! -f "$config_file" ] && {
        log_error "Projeto '$project' nao encontrado"
        return 1
    }

    local domain port ssl enabled dir created ssl_expiry
    domain=$(grep -m1 "server_name" "$config_file" 2>/dev/null | awk '{print $2}' | tr -d ';' || true)
    port=$(grep -m1 "proxy_pass" "$config_file" 2>/dev/null | grep -oE '[0-9]+' | tail -1 || true)
    ssl="Nao"
    grep -q "ssl_certificate" "$config_file" 2>/dev/null && ssl="Sim"
    enabled="Nao"
    [ -L "$NGINX_ENABLED/$NGINX_NAME" ] && enabled="Sim"
    local configured_root
    configured_root=$(get_root_from_config "$config_file" || true)
    if [ -n "$configured_root" ]; then
        dir="$configured_root"
    else
        dir="$USER_DIR/$project"
    fi
    [ ! -d "$dir" ] && dir="$dir (nao encontrado)"
    # Usa stat que funciona em Linux (GNU coreutils)
    if command -v stat >/dev/null 2>&1; then
        created=$(stat -c '%y' "$config_file" 2>/dev/null | cut -d. -f1)
    else
        created=$(find "$config_file" -maxdepth 0 -printf '%t' 2>/dev/null)
    fi
    ssl_expiry="N/A"
    if [ "$ssl" = "Sim" ]; then
        local cert_path
        cert_path=$(grep -m1 "ssl_certificate[[:space:]]" "$config_file" 2>/dev/null | awk '{print $2}' | tr -d ';')
        local target="${cert_path:-$domain}"
        if [ -n "$target" ]; then
            ssl_expiry=$(echo | run_helper openssl-check "$target" 2>/dev/null | cut -d= -f2)
        fi
        [ -z "$ssl_expiry" ] && ssl_expiry="Nao foi possivel verificar"
    fi

    echo -e "\n${BLUE}=== $project ===${NC}"
    echo "  Dono:       $REAL_USER"
    echo "  Dominio:    ${domain:-N/A}"
    echo "  Porta:      ${port:-N/A (site estatico)}"
    echo "  SSL:        $ssl"
    echo "  Ativo:      $enabled"
    echo "  Diretorio:  $dir"
    echo "  Criado em:  ${created:-N/A}"
    if [ "$ssl" = "Sim" ]; then
        echo "  SSL expira: $ssl_expiry"
    fi
    return 0
}

check_all_ssl() {
    echo -e "\n${BLUE}=== Verificacao de Certificados SSL ===${NC}"
    local found=0
    local pattern
    if [ "$REAL_USER" = "root" ]; then
        pattern="$NGINX_AVAILABLE/*"
    else
        pattern="$NGINX_AVAILABLE/$REAL_USER-*"
    fi

    for config in $pattern; do
        [ -f "$config" ] || continue
        if grep -q "ssl_certificate" "$config" 2>/dev/null; then
            found=1
            local project domain
            project=$(basename "$config")
            domain=$(grep -m1 "server_name" "$config" | awk '{print $2}' | tr -d ';')
            local cert_path
            cert_path=$(grep -m1 "ssl_certificate[[:space:]]" "$config" 2>/dev/null | awk '{print $2}' | tr -d ';')
            local target="${cert_path:-$domain}"
            if [ -n "$target" ]; then
                local expiry
                expiry=$(echo | run_helper openssl-check "$target" 2>/dev/null | cut -d= -f2)
                if [ -n "$expiry" ]; then
                    local expiry_epoch now_epoch days_left
                    expiry_epoch=$(date -d "$expiry" +%s 2>/dev/null)
                    now_epoch=$(date +%s)
                    days_left=$(((expiry_epoch - now_epoch) / 86400))
                    if [ "$days_left" -lt 30 ]; then
                        echo -e "  ${RED}⚠ $project ($domain): $days_left dias restantes - RENOVE!${NC}"
                    else
                        echo -e "  ${GREEN}✓ $project ($domain): $days_left dias restantes${NC}"
                    fi
                else
                    echo -e "  ${YELLOW}? $project ($domain): Nao foi possivel verificar${NC}"
                fi
            fi
        fi
    done
    [ "$found" -eq 0 ] && echo "  Nenhum projeto com SSL encontrado."
}

backup_project() {
    local project=$1
    [[ "$project" =~ \.\. ]] || [[ "$project" =~ / ]] && {
        log_error "Nome de projeto invalido"
        return 1
    }

    local NGINX_NAME
    [ "$REAL_USER" = "root" ] && NGINX_NAME="$project" || NGINX_NAME="$REAL_USER-$project"
    local config_file="$NGINX_AVAILABLE/$NGINX_NAME"
    local dir="$USER_DIR/$project"

    local configured_root
    configured_root=$(get_root_from_config "$config_file" || true)
    if [ -n "$configured_root" ]; then
        case "$configured_root" in
            /var/www/projetos/*) dir="$configured_root" ;;
            *)
                log_warning "Diretorio externo ($configured_root) nao e incluido no tar-backup; fazendo backup apenas do Nginx."
                dir=""
                ;;
        esac
    fi

    if [ -z "$dir" ] && [ ! -f "$config_file" ]; then
        log_error "Projeto '$project' nao encontrado"
        return 1
    elif [ -n "$dir" ] && [ ! -d "$dir" ] && [ ! -f "$config_file" ]; then
        log_error "Projeto '$project' nao encontrado"
        return 1
    fi

    local backup_name backup_dir
    backup_name="$project-$(date +%Y%m%d-%H%M%S).tar.gz"
    backup_dir="${BACKUP_DIR:-$HOME_DIR/backups/launchinfra}"
    mkdir -p "$backup_dir" 2>/dev/null || {
        backup_dir="${TMPDIR:-/tmp}/launchinfra-backups-$REAL_USER"
        mkdir -p "$backup_dir"
        chmod 700 "$backup_dir" 2>/dev/null || true
    }

    log_info "Criando backup de $project..."
    if run_helper tar-backup "$backup_dir/$backup_name" "$REAL_USER" "$dir" "$config_file"; then
        log_success "Backup salvo em: $backup_dir/$backup_name"
    else
        log_error "Falha ao criar backup"
        return 1
    fi
}

# Extrai o dominio principal de um arquivo de config nginx
# Usa o primeiro server_name encontrado
get_domain_from_config() {
    local config_file="$1"
    [ ! -f "$config_file" ] && return 1
    grep -m1 "server_name" "$config_file" 2>/dev/null | awk '{print $2}' | tr -d ';' || true
}

# Extrai a diretiva root de um arquivo de config nginx
get_root_from_config() {
    local config_file="$1"
    [ ! -f "$config_file" ] && return 1
    grep -m1 -E '^[[:space:]]*root[[:space:]]+' "$config_file" 2>/dev/null | awk '{print $2}' | tr -d ';'
}

# Obtem o IP publico do servidor
get_public_ip() {
    local ip
    ip=$(curl -s -m 3 https://ifconfig.me 2>/dev/null || curl -s -m 3 https://api.ipify.org 2>/dev/null || curl -s -m 3 https://icanhazip.com 2>/dev/null || echo "")
    echo "$ip" | grep -oE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$' || true
}

# Resolve o IP de um dominio via getent ahosts
resolve_domain_ip() {
    local domain="$1"
    getent ahosts "$domain" 2>/dev/null | awk '{print $1}' | grep -oE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$' | head -1
}

# Valida se o dominio ja propaga para este servidor antes de chamar Certbot
check_dns_propagation() {
    local domain="$1"
    local resolved_ip
    resolved_ip=$(resolve_domain_ip "$domain")
    if [ -z "$resolved_ip" ]; then
        log_warning "O dominio '$domain' ainda nao resolve para nenhum IP."
        return 1
    fi

    local public_ip
    public_ip=$(get_public_ip)
    if [ -n "$public_ip" ] && [ "$resolved_ip" != "$public_ip" ]; then
        log_warning "O dominio '$domain' aponta para $resolved_ip, mas o IP publico deste servidor e $public_ip."
        return 1
    fi

    return 0
}
