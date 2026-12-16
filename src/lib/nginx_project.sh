#!/bin/bash
set -eo pipefail
# nginx / project operations: create, remove, disable, restore, dry-run, edit

create_project() {
    local PROJETO="" PORTA="" NO_SSL="" FORCE="" DRY_RUN="" CUSTOM_DOMAIN="" TEMPLATE="" FORCE_SSL="" MAX_BODY="" PRESET="" CUSTOM_ROOT=""

    local prev_arg=""
    for arg in "$@"; do
        case "$arg" in
        --no-ssl) NO_SSL="--no-ssl" ;;
        --force) FORCE="--force" ;;
        --dry-run) DRY_RUN="--dry-run" ;;
        --domain | --dominio) ;;
        --template) ;;
        --max-body) ;;
        --preset) ;;
        --root) ;;
        *)
            if [ -z "$PROJETO" ]; then
                PROJETO="$arg"
            elif [ "$prev_arg" = "--domain" ] || [ "$prev_arg" = "--dominio" ]; then
                CUSTOM_DOMAIN="$arg"
            elif [ "$prev_arg" = "--template" ]; then
                TEMPLATE="$arg"
            elif [ "$prev_arg" = "--max-body" ]; then
                MAX_BODY="$arg"
            elif [ "$prev_arg" = "--preset" ]; then
                PRESET="$arg"
            elif [ "$prev_arg" = "--root" ]; then
                CUSTOM_ROOT="$arg"
            elif [ -z "$PORTA" ]; then
                if [[ "$arg" =~ ^[0-9]+$ ]]; then
                    PORTA="$arg"
                fi
            fi
            ;;
        esac
        prev_arg="$arg"
    done

    MAX_BODY="${MAX_BODY:-50M}"

    if [ -z "$PROJETO" ]; then
        log_error "Nome do projeto e obrigatorio"
        return 1
    fi

    if [[ ! "$PROJETO" =~ ^[a-zA-Z0-9_-]+$ ]] || [[ "$PROJETO" =~ \.\. ]]; then
        log_error "Nome de projeto invalido. Use apenas letras, numeros, hifen e underscore."
        return 1
    fi

    local NGINX_NAME
    if [ "$REAL_USER" = "root" ]; then
        NGINX_NAME="$PROJETO"
    else
        NGINX_NAME="$REAL_USER-$PROJETO"
    fi

    if [ "$NO_SSL" != "--no-ssl" ]; then
        [ -z "$EMAIL" ] && {
            log_error "EMAIL nao configurado."
            return 1
        }
        [ -z "$CUSTOM_DOMAIN" ] && [ -z "$DOMINIO_BASE" ] && {
            log_error "DOMINIO_BASE nao configurado."
            return 1
        }
    fi

    local DOMINIO
    if [ -n "$CUSTOM_DOMAIN" ]; then
        DOMINIO="$CUSTOM_DOMAIN"
    else
        DOMINIO="$PROJETO.$DOMINIO_BASE"
    fi

    local DIR="$USER_DIR/$PROJETO"
    if [ -n "$CUSTOM_ROOT" ]; then
        if [ ! -d "$CUSTOM_ROOT" ]; then
            log_error "Diretorio --root nao encontrado: $CUSTOM_ROOT"
            return 1
        fi
        local real_root
        real_root=$(realpath "$CUSTOM_ROOT" 2>/dev/null || readlink -f "$CUSTOM_ROOT")
        if [ -z "$real_root" ] || [ ! -d "$real_root" ]; then
            log_error "Nao foi possivel resolver o caminho: $CUSTOM_ROOT"
            return 1
        fi
        if [ "$(id -u)" != "0" ]; then
            local root_owner actual_user
            actual_user=$(id -un)
            root_owner=$(stat -c '%U' "$real_root" 2>/dev/null || true)
            if [ "$root_owner" != "$actual_user" ]; then
                log_error "Acesso negado: diretorio '$real_root' nao pertence a voce (dono: ${root_owner:-desconhecido})."
                return 1
            fi
        fi
        DIR="$real_root"
    fi

    if [ "$DRY_RUN" = "--dry-run" ]; then
        echo -e "\n${BLUE}=== DRY RUN ===${NC}"
        echo "  Usuario:      $REAL_USER"
        echo "  Projeto:      $PROJETO"
        echo "  Nginx name:   $NGINX_NAME"
        echo "  Dominio:      $DOMINIO"
        echo "  Porta:        ${PORTA:-N/A (site estatico)}"
        echo "  SSL:          $([ "$NO_SSL" = "--no-ssl" ] && echo 'Nao' || echo 'Sim')"
        echo "  Diretorio:    $DIR"
        echo "  Template:     ${TEMPLATE:-padrao}"
        echo "  Preset:       ${PRESET:-nenhum}"
        echo "  Forcar:       $([ "$FORCE" = "--force" ] && echo 'Sim' || echo 'Nao')"
        echo -e "${BLUE}================${NC}\n"
        log_info "DRY RUN: $REAL_USER/$PROJETO ($DOMINIO)"
        return 0
    fi

    # Verificacoes de conflito
    if [ -z "$FORCE" ]; then
        [ -f "$NGINX_AVAILABLE/$NGINX_NAME" ] && {
            log_error "Projeto $PROJETO ja existe!"
            return 1
        }
        if [ "$NO_SSL" != "--no-ssl" ] && check_domain "$DOMINIO"; then
            log_error "Dominio $DOMINIO ja esta em uso!"
            return 1
        fi
        # Porta em uso e esperado em proxy reverso (container rodando)
        # Apenas avisa como warning, nao bloqueia
        if [ -n "$PORTA" ] && check_port "$PORTA"; then
            log_warning "Porta $PORTA esta em uso (sera usada como backend no proxy reverso)"
        fi
    fi

    log_info "Criando projeto: $REAL_USER/$PROJETO ($DOMINIO)"

    if [ -n "$CUSTOM_ROOT" ]; then
        log_info "Usando diretorio existente (sem alterar arquivos): $DIR"
        local dir_mode
        dir_mode=$(stat -c '%A' "$DIR" 2>/dev/null || true)
        if [[ "$dir_mode" != *"r-x" ]] && [[ "$dir_mode" != *"rwx" ]]; then
            log_warning "Verifique se o usuario www-data tem permissao de leitura/travessia em $DIR (ex: chmod o+rx nos diretorios pai)."
        fi
    else
        run_helper mkdir "$REAL_USER" "$USER_DIR"
        run_helper mkdir "$REAL_USER" "$DIR"

        if [ -n "$TEMPLATE" ] && [ -d "$TEMPLATE" ]; then
            run_helper cp-template "$TEMPLATE" "$DIR"
        elif [ -n "$TEMPLATE" ]; then
            log_warning "Diretorio template '$TEMPLATE' nao existe. Usando template padrao."
            echo "<!DOCTYPE html><html lang=\"pt-br\"><head><meta charset=\"utf-8\"><title>$PROJETO</title></head><body><h1>$PROJETO</h1><p>$REAL_USER @ LaunchInfra</p></body></html>" | run_helper tee-nginx "$DIR/index.html"
        else
            echo "<!DOCTYPE html><html lang=\"pt-br\"><head><meta charset=\"utf-8\"><title>$PROJETO</title></head><body><h1>$PROJETO</h1><p>$REAL_USER @ LaunchInfra</p></body></html>" | run_helper tee-nginx "$DIR/index.html"
        fi

        run_helper chown-www "$REAL_USER" "$DIR"
    fi

    if [ -n "$PORTA" ]; then
        cat <<NGINX | run_helper tee-nginx "$NGINX_AVAILABLE/$NGINX_NAME"
# Projeto: $PROJETO | Usuario: $REAL_USER
server {
    listen 80;
    server_name $DOMINIO;

    client_max_body_size $MAX_BODY;

    # --- [launchinfra:snippets:start] ---
    # --- [launchinfra:snippets:end] ---

    location / {
        proxy_pass http://127.0.0.1:$PORTA;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_cache_bypass \$http_upgrade;
    }
}
NGINX
    else
        cat <<NGINX | run_helper tee-nginx "$NGINX_AVAILABLE/$NGINX_NAME"
# Projeto: $PROJETO | Usuario: $REAL_USER
server {
    listen 80;
    server_name $DOMINIO;
    client_max_body_size $MAX_BODY;

    # --- [launchinfra:snippets:start] ---
    # --- [launchinfra:snippets:end] ---
    root $DIR;
    index index.html;
    location / {
        try_files \$uri \$uri/ =404;
    }
}
NGINX
    fi

    run_helper ln-nginx "$NGINX_AVAILABLE/$NGINX_NAME" "$NGINX_ENABLED/$NGINX_NAME"
    if ! run_helper nginx-test; then
        log_error "Erro no Nginx. Verifique: nginx -t"
        return 1
    fi
    run_helper nginx-reload
    log_success "Nginx configurado com HTTP"

    # Aplica preset se solicitado
    if [ -n "$PRESET" ]; then
        apply_preset "$PROJETO" "$PRESET"
    fi

    if [ "$NO_SSL" != "--no-ssl" ]; then
        # Valida que o backend responde antes de solicitar SSL
        # (necessario para o desafio HTTP-01 do Certbot e evitar rate limit da Let's Encrypt)
        local skip_ssl=0
        if [ -n "$PORTA" ]; then
            log_info "Validando backend na porta $PORTA..."
            backend_test=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: $DOMINIO" "http://127.0.0.1/" 2>/dev/null || echo "000")
            if [ "$backend_test" = "000" ] || [ "$backend_test" = "502" ] || [ "$backend_test" = "503" ]; then
                log_warning "Backend na porta $PORTA nao respondeu adequadamente (HTTP $backend_test)."
                if [ "$FORCE" = "--force" ] || [ "$FORCE_SSL" = "--force-ssl" ]; then
                    log_info "Flag --force ativa. Continuando solicitacao de SSL mesmo com backend instavel."
                elif [ -t 0 ]; then
                    read -r -p "Deseja solicitar o certificado SSL mesmo assim? (s/N): " resp_ssl
                    if [[ ! "$resp_ssl" =~ ^[Ss]$ ]]; then
                        skip_ssl=1
                    fi
                else
                    log_warning "Modo nao-interativo: SSL abortado para evitar bloqueio por rate limit da Let's Encrypt."
                    skip_ssl=1
                fi

                if [ "$skip_ssl" -eq 1 ]; then
                    log_warning "SSL nao configurado. O projeto foi mantido em HTTP."
                    log_info "Assim que o servico na porta $PORTA estiver ativo, emita o SSL com: launchinfra --renew $PROJETO --new"
                    NO_SSL="--no-ssl"
                fi
            else
                log_info "Backend respondendo HTTP $backend_test"
            fi
        fi

        # Valida propagacao de DNS antes de solicitar SSL
        if [ "$NO_SSL" != "--no-ssl" ] && ! check_dns_propagation "$DOMINIO"; then
            if [ "$FORCE" = "--force" ] || [ "$FORCE_SSL" = "--force-ssl" ]; then
                log_info "Flag --force ativa. Continuando solicitacao de SSL mesmo com DNS pendente."
            elif [ -t 0 ]; then
                read -r -p "Deseja solicitar o certificado SSL mesmo com DNS pendente? (s/N): " resp_dns
                if [[ ! "$resp_dns" =~ ^[Ss]$ ]]; then
                    skip_ssl=1
                fi
            else
                log_warning "Modo nao-interativo: SSL abortado para evitar bloqueio por rate limit da Let's Encrypt."
                skip_ssl=1
            fi

            if [ "$skip_ssl" -eq 1 ]; then
                log_warning "SSL nao configurado. O projeto foi mantido em HTTP."
                log_info "Apos configurar o apontamento DNS de $DOMINIO, ative o SSL com: launchinfra --renew $PROJETO --new"
                NO_SSL="--no-ssl"
            fi
        fi

        if [ "$NO_SSL" != "--no-ssl" ]; then
            log_info "Obtendo certificado SSL para $DOMINIO..."

        # CRITICO: Garante que o SSL seja aplicado ao arquivo do projeto, NAO ao default.
        # O problema: o default_server (de setup-nginx) responde a qualquer host,
        # entao o Certbot pode acabar modificando o arquivo 'default' em vez do projeto.
        #
        # Solucao robusta e segura: salvamos o conteudo do default em diretorio
        # temporario isolado com mktemp (evitando condicoes de corrida e symlink attacks)
        # e restauramos depois, garantindo que o Certbot so consiga modificar o arquivo do projeto.

        local default_backup_dir=""
        local default_backup_tmp=""
        local default_was_enabled=0

        # Detecta se default existe como link ou arquivo
        if [ -L "$NGINX_ENABLED/default" ] || [ -f "$NGINX_ENABLED/default" ]; then
            default_was_enabled=1
            default_backup_dir=$(mktemp -d "${TMPDIR:-/tmp}/launchinfra.XXXXXXXXXX")
            chmod 700 "$default_backup_dir"
            default_backup_tmp="$default_backup_dir/default.conf"

            # Salva tambem o original do sites-available (caso o sites-enabled seja um arquivo independente)
            run_helper cat-nginx "$NGINX_AVAILABLE/default" 2>/dev/null > "$default_backup_tmp" || true

            # Remove temporariamente o default de sites-enabled
            run_helper rm-nginx "$NGINX_ENABLED/default"

            # Recarrega nginx para aplicar a remocao
            run_helper nginx-reload
            sleep 1
        fi

        # Usa --preferred-challenges http para o desafio HTTP-01
        set +e
        cert_output=$(run_helper certbot --nginx -d "$DOMINIO" --non-interactive --agree-tos -m "$EMAIL" --redirect --preferred-challenges http 2>&1)
        cert_status=$?
        set -e
        echo "$cert_output" | grep -v "^Saving debug log" || true

        # SEMPRE restaura o default, mesmo em caso de erro
        if [ "$default_was_enabled" -eq 1 ]; then
            # Garante que o sites-available/default tem o conteudo original
            if [ -n "$default_backup_tmp" ] && [ -s "$default_backup_tmp" ]; then
                run_helper cp-backup "$default_backup_tmp" "$NGINX_AVAILABLE/default"
            fi
            # Recria o link em sites-enabled
            run_helper ln-nginx "$NGINX_AVAILABLE/default" "$NGINX_ENABLED/default"
            [ -n "$default_backup_dir" ] && rm -rf "$default_backup_dir"
            # Recarrega nginx
            run_helper nginx-reload
        fi

        # Verifica se o SSL foi realmente aplicado ao arquivo do projeto
        local ssl_in_correct_file=0
        if grep -q "ssl_certificate" "$NGINX_AVAILABLE/$NGINX_NAME" 2>/dev/null; then
            ssl_in_correct_file=1
        fi

        if [ $cert_status -eq 0 ] && [ "$ssl_in_correct_file" -eq 1 ]; then
            log_success "Certificado SSL instalado em $NGINX_NAME"
        elif [ $cert_status -eq 0 ]; then
            log_warning "Certificado criado, mas nao foi aplicado ao arquivo do projeto."
            run_helper nginx-reload
        else
            log_warning "Falha ao obter certificado SSL. Site continua em HTTP."
            log_info "Tente emitir o SSL manualmente: launchinfra --renew $PROJETO --new"
        fi
        fi
    else
        log_info "Projeto criado sem SSL (HTTP apenas)"
    fi

    log_success "Projeto $PROJETO criado!"
    [ "$NO_SSL" != "--no-ssl" ] && echo "  -> https://$DOMINIO" || echo "  -> http://$DOMINIO"
}

remove_project() {
    local project="" do_backup=0 assume_yes=0
    for arg in "$@"; do
        case "$arg" in
        --backup) do_backup=1 ;;
        -y | --yes) assume_yes=1 ;;
        *)
            if [ -z "$project" ]; then
                project="$arg"
            fi
            ;;
        esac
    done

    [ -z "$project" ] && {
        log_error "Nome do projeto e obrigatorio"
        return 1
    }
    [[ "$project" =~ \.\. ]] || [[ "$project" =~ / ]] && {
        log_error "Nome de projeto invalido"
        return 1
    }

    local NGINX_NAME
    [ "$REAL_USER" = "root" ] && NGINX_NAME="$project" || NGINX_NAME="$REAL_USER-$project"

    if [ "$REAL_USER" != "root" ] && [ ! -f "$NGINX_AVAILABLE/$NGINX_NAME" ]; then
        log_error "Projeto '$project' nao encontrado ou nao pertence a voce"
        return 1
    fi

    [ "$do_backup" -eq 1 ] && backup_project "$project"

    # Le o dominio e root reais do arquivo nginx ANTES de remover o config
    local domain configured_root
    domain=$(get_domain_from_config "$NGINX_AVAILABLE/$NGINX_NAME")
    [ -z "$domain" ] && domain="$project.$DOMINIO_BASE"
    configured_root=$(get_root_from_config "$NGINX_AVAILABLE/$NGINX_NAME" || true)

    log_info "Removendo projeto: $project"
    run_helper rm-nginx "$NGINX_ENABLED/$NGINX_NAME" "$NGINX_AVAILABLE/$NGINX_NAME"

    local remove_ssl="n"
    if [ "$assume_yes" -eq 1 ]; then
        remove_ssl="s"
    elif [ -t 0 ]; then
        read -r -p "Remover certificado SSL? (s/N): " remove_ssl
    fi
    if [[ $remove_ssl =~ ^[Ss]$ ]]; then
        run_helper certbot delete --cert-name "$domain" --quiet 2>/dev/null || true
    fi

    local is_external_root=0
    if [ -n "$configured_root" ] && [ "$configured_root" != "$USER_DIR/$project" ]; then
        is_external_root=1
    fi

    if [ "$is_external_root" -eq 1 ]; then
        log_info "Diretorio externo ($configured_root) preservado."
    else
        local remove_files="n"
        if [ "$assume_yes" -eq 1 ]; then
            remove_files="s"
        elif [ -t 0 ]; then
            read -r -p "Remover arquivos em $USER_DIR/$project? (s/N): " remove_files
        fi
        [[ $remove_files =~ ^[Ss]$ ]] && run_helper rm-files "$USER_DIR/$project"
    fi

    run_helper nginx-test && run_helper nginx-reload
    log_success "Projeto $project removido"
}

disable_project() {
    local project=$1
    [ -z "$project" ] && {
        log_error "Nome do projeto e obrigatorio"
        return 1
    }
    [[ "$project" =~ \.\. ]] || [[ "$project" =~ / ]] && {
        log_error "Nome de projeto invalido"
        return 1
    }
    local NGINX_NAME
    [ "$REAL_USER" = "root" ] && NGINX_NAME="$project" || NGINX_NAME="$REAL_USER-$project"
    [ "$REAL_USER" != "root" ] && [ ! -f "$NGINX_AVAILABLE/$NGINX_NAME" ] && {
        log_error "Nao encontrado"
        return 1
    }
    [ ! -L "$NGINX_ENABLED/$NGINX_NAME" ] && {
        log_warning "Ja desativado"
        return 0
    }
    run_helper rm-nginx "$NGINX_ENABLED/$NGINX_NAME"
    run_helper nginx-test && run_helper nginx-reload
    log_success "Projeto '$project' desativado"
}

restore_project() {
    local project=$1
    [ -z "$project" ] && {
        log_error "Nome do projeto e obrigatorio"
        return 1
    }
    [[ "$project" =~ \.\. ]] || [[ "$project" =~ / ]] && {
        log_error "Nome de projeto invalido"
        return 1
    }
    local NGINX_NAME
    [ "$REAL_USER" = "root" ] && NGINX_NAME="$project" || NGINX_NAME="$REAL_USER-$project"
    [ "$REAL_USER" != "root" ] && [ ! -f "$NGINX_AVAILABLE/$NGINX_NAME" ] && {
        log_error "Nao encontrado"
        return 1
    }
    [ -L "$NGINX_ENABLED/$NGINX_NAME" ] && {
        log_warning "Ja ativo"
        return 0
    }
    run_helper ln-nginx "$NGINX_AVAILABLE/$NGINX_NAME" "$NGINX_ENABLED/$NGINX_NAME"
    run_helper nginx-test && run_helper nginx-reload
    log_success "Projeto '$project' restaurado"
}

renew_ssl() {
    local project="" is_new=0 force=0
    for arg in "$@"; do
        case "$arg" in
        --new) is_new=1 ;;
        --force) force=1 ;;
        *)
            if [ -z "$project" ]; then
                project="$arg"
            fi
            ;;
        esac
    done

    [ -z "$project" ] && {
        log_error "Nome do projeto e obrigatorio"
        return 1
    }
    [[ "$project" =~ \.\. ]] || [[ "$project" =~ / ]] && {
        log_error "Nome de projeto invalido"
        return 1
    }
    local NGINX_NAME
    [ "$REAL_USER" = "root" ] && NGINX_NAME="$project" || NGINX_NAME="$REAL_USER-$project"
    local config_file="$NGINX_AVAILABLE/$NGINX_NAME"
    [ ! -f "$config_file" ] && {
        log_error "Projeto nao encontrado"
        return 1
    }

    local has_ssl=0
    grep -q "ssl_certificate" "$config_file" 2>/dev/null && has_ssl=1

    if [ "$is_new" -eq 0 ] && [ "$has_ssl" -eq 0 ]; then
        log_warning "Projeto '$project' ainda nao possui SSL."
        log_info "Para emitir um novo certificado, use: launchinfra --renew $project --new"
        return 1
    fi

    if [ "$is_new" -eq 1 ] && [ "$has_ssl" -eq 1 ] && [ "$force" -eq 0 ]; then
        log_warning "Projeto '$project' ja possui SSL configurado."
        log_info "Use 'launchinfra --renew $project' para renovar ou passe '--force' para reemitir."
        return 1
    fi

    local domain
    domain=$(get_domain_from_config "$config_file")
    if [ -z "$domain" ]; then
        log_error "Nao foi possivel identificar o dominio (server_name) em $config_file"
        return 1
    fi

    if [ "$is_new" -eq 1 ]; then
        if [ -z "${EMAIL:-}" ]; then
            log_error "EMAIL nao configurado. Configure com: launchinfra config --email seu@email.com"
            return 1
        fi

        if ! check_dns_propagation "$domain"; then
            if [ "$force" -eq 1 ]; then
                log_info "Flag --force ativa. Continuando emissao de SSL mesmo com DNS pendente."
            elif [ -t 0 ]; then
                local resp_dns=""
                read -r -p "Deseja emitir o certificado SSL mesmo com DNS pendente? (s/N): " resp_dns
                if [[ ! "$resp_dns" =~ ^[Ss]$ ]]; then
                    log_warning "Emissao de SSL cancelada."
                    return 1
                fi
            else
                log_warning "Modo nao-interativo: SSL abortado (DNS pendente). Use --force para ignorar."
                return 1
            fi
        fi
        log_info "Emitindo novo certificado SSL para $domain..."
    else
        log_info "Renovando SSL para $domain..."
        if run_helper certbot renew --cert-name "$domain" --quiet 2>/dev/null; then
            log_success "SSL renovado"
            return 0
        fi
    fi

    # CRITICO: Remove default_server temporariamente e salva backup
    # em diretorio temporario isolado com mktemp (evitando condicoes de corrida e symlink attacks)
    # para garantir que o Certbot atue no arquivo do projeto, nao no default
    local default_backup_dir=""
    local default_backup_tmp=""
    local default_was_enabled=0

    if [ -L "$NGINX_ENABLED/default" ] || [ -f "$NGINX_ENABLED/default" ]; then
        default_was_enabled=1
        default_backup_dir=$(mktemp -d "${TMPDIR:-/tmp}/launchinfra.XXXXXXXXXX")
        chmod 700 "$default_backup_dir"
        default_backup_tmp="$default_backup_dir/default.conf"

        # Salva o backup do default
        run_helper cat-nginx "$NGINX_AVAILABLE/default" 2>/dev/null > "$default_backup_tmp" || true

        # Remove temporariamente
        run_helper rm-nginx "$NGINX_ENABLED/default"
        run_helper nginx-reload
        sleep 1
    fi

    local cert_output cert_status
    set +e
    cert_output=$(run_helper certbot --nginx -d "$domain" --non-interactive --agree-tos -m "$EMAIL" --redirect --preferred-challenges http 2>&1)
    cert_status=$?
    set -e
    echo "$cert_output" | grep -v "^Saving debug log" || true

    # SEMPRE restaura o default
    if [ "$default_was_enabled" -eq 1 ]; then
        if [ -n "$default_backup_tmp" ] && [ -s "$default_backup_tmp" ]; then
            run_helper cp-backup "$default_backup_tmp" "$NGINX_AVAILABLE/default"
        fi
        run_helper ln-nginx "$NGINX_AVAILABLE/default" "$NGINX_ENABLED/default"
        [ -n "$default_backup_dir" ] && rm -rf "$default_backup_dir"
        run_helper nginx-reload
    fi

    if [ "$cert_status" -ne 0 ]; then
        if [ "$is_new" -eq 1 ]; then
            log_warning "Falha ao emitir novo certificado SSL para $domain"
        else
            log_warning "Falha ao renovar SSL"
        fi
        return 1
    fi

    if [ "$is_new" -eq 1 ]; then
        if grep -q "ssl_certificate" "$config_file" 2>/dev/null; then
            log_success "Certificado SSL emitido e instalado em $NGINX_NAME"
            echo "  -> https://$domain"
        else
            log_warning "Certificado emitido, mas diretiva ssl_certificate nao foi encontrada em $NGINX_NAME."
            run_helper nginx-reload
        fi
    else
        log_success "SSL renovado"
    fi
}

edit_project() {
    local project=$1
    [ -z "$project" ] && {
        log_error "Nome do projeto e obrigatorio"
        return 1
    }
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

    # Edição segura: o editor NUNCA deve ser executado como root via helper
    local tmp_dir="$USER_CONFIG_DIR/tmp"
    mkdir -p "$tmp_dir"
    local tmp_file="$tmp_dir/${NGINX_NAME}-edit-$$.conf"
    local backup_file="$tmp_dir/${NGINX_NAME}-backup-$$.conf"

    # Copia a configuração atual para o arquivo temporário do usuário
    if ! run_helper cat-nginx "$config_file" > "$tmp_file" 2>/dev/null; then
        cat "$config_file" > "$tmp_file" 2>/dev/null || {
            log_error "Nao foi possivel ler a configuracao atual"
            rm -f "$tmp_file"
            return 1
        }
    fi
    cp "$tmp_file" "$backup_file"

    # Executa o editor no contexto do usuário não-privilegiado
    if [ "$(id -u)" = "0" ] && [ -n "$SUDO_USER" ]; then
        chown "$SUDO_USER:" "$tmp_file" "$backup_file" 2>/dev/null || true
        sudo -u "$SUDO_USER" "${EDITOR:-nano}" "$tmp_file"
    else
        "${EDITOR:-nano}" "$tmp_file"
    fi

    # Se não houve alterações
    if cmp -s "$tmp_file" "$backup_file" 2>/dev/null; then
        log_info "Nenhuma alteracao realizada na configuracao."
        rm -f "$tmp_file" "$backup_file"
        return 0
    fi

    # Aplica a nova configuração via helper e valida com nginx-test
    run_helper tee-nginx "$config_file" < "$tmp_file"

    if run_helper nginx-test; then
        run_helper nginx-reload
        rm -f "$tmp_file" "$backup_file"
        log_success "Configuracao editada e Nginx recarregado com sucesso"
        return 0
    else
        log_error "Erro na sintaxe da nova configuracao do Nginx! Revertendo..."
        run_helper tee-nginx "$config_file" < "$backup_file"
        run_helper nginx-reload 2>/dev/null || true
        rm -f "$backup_file"
        log_warning "As alteracoes que causaram erro foram mantidas em: $tmp_file"
        log_info "Corrija a sintaxe antes de tentar novamente."
        return 1
    fi
}

setup_nginx_default() {
    if [ "$(id -u)" != "0" ]; then
        log_error "Execute como root: sudo launchinfra setup-nginx"
        return 1
    fi

    local force=0
    for arg in "$@"; do
        case "$arg" in
        --force) force=1 ;;
        esac
    done

    local backup_dir="${LAUNCHINFRA_BACKUP_DIR:-/etc/launchinfra/backups}"
    mkdir -p "$backup_dir" 2>/dev/null || true

    # Audita portas 80/443 para detectar outro servidor web ativo (Apache, Caddy, etc.)
    if command -v ss >/dev/null 2>&1; then
        local conflict_proc
        conflict_proc=$(ss -tulnp 2>/dev/null | awk '/LISTEN/ && ($0 ~ /:80[[:space:]]/ || $0 ~ /:443[[:space:]]/) && $0 !~ /nginx/ { print; exit }')
        if [ -n "$conflict_proc" ] && [ "$force" -eq 0 ]; then
            log_warning "Detectado outro servico escutando na porta 80/443 (nao-Nginx):"
            echo "  $conflict_proc"
            log_error "Libere as portas 80/443 ou use 'sudo launchinfra setup-nginx --force' para continuar."
            return 1
        fi
    fi

    # Conta sites existentes ativos (exceto default)
    local existing_count=0
    local site
    for site in "$NGINX_ENABLED"/*; do
        [ -e "$site" ] || continue
        [ "$(basename "$site")" = "default" ] && continue
        existing_count=$((existing_count + 1))
    done

    run_helper mkdir root /var/www/letsencrypt

    local default_file="$NGINX_AVAILABLE/default"
    local default_backup=""
    if [ -f "$default_file" ]; then
        default_backup="$backup_dir/default.$(date +%Y%m%d-%H%M%S).bak"
        cp "$default_file" "$default_backup" 2>/dev/null || true

        if ! grep -q "# Default server - LaunchInfra" "$default_file" 2>/dev/null && [ "$force" -eq 0 ]; then
            log_info "Arquivo default customizado detectado — preservado sem sobrescrever."
            [ -n "$default_backup" ] && log_info "Backup salvo em: $default_backup"
            log_info "Sites ativos detectados no servidor: $existing_count"
            log_success "LaunchInfra pronto para operar lado a lado com os sites existentes!"
            echo "  - Novos projetos:       launchinfra <nome> [porta] --domain <dom>"
            echo "  - Migrar pasta pronta:  launchinfra <nome> --root /caminho/da/pasta --domain <dom>"
            echo "  - Adotar vhost Nginx:   sudo launchinfra adopt <arquivo-nginx> [nome]"
            echo "  - Sobrescrever default: sudo launchinfra setup-nginx --force"
            return 0
        fi
    fi

    log_info "Configurando Nginx default para wildcard..."

    run_helper tee-nginx "$default_file" <<'NGINX'
# Default server - LaunchInfra
server {
    listen 80 default_server;
    listen [::]:80 default_server;

    root /var/www/projetos;
    index index.html index.htm;

    server_name _;

    location / {
        try_files $uri $uri/ =404;
    }

    location /.well-known/acme-challenge/ {
        root /var/www/letsencrypt;
    }
}
NGINX

    if ! run_helper nginx-test; then
        log_error "Erro na configuracao do Nginx! Revertendo..."
        if [ -n "$default_backup" ] && [ -f "$default_backup" ]; then
            run_helper cp-backup "$default_backup" "$default_file"
            run_helper nginx-reload 2>/dev/null || true
        else
            run_helper rm-nginx "$default_file"
        fi
        return 1
    fi
    run_helper nginx-reload
    log_success "Nginx default configurado para wildcard SSL."
    [ "$existing_count" -gt 0 ] && log_info "Sites existentes preservados: $existing_count"
    echo "  Agora o servidor responde a qualquer dominio na porta 80."
    echo "  Use: launchinfra NOME para criar projetos com SSL."
}

adopt_project() {
    if [ "$(id -u)" != "0" ]; then
        log_error "Execute como root: sudo launchinfra adopt <arquivo-nginx> [nome-projeto] [--owner <usuario>]"
        return 1
    fi

    local src_arg="" project="" owner="root" dry_run=0
    local prev=""
    for arg in "$@"; do
        case "$arg" in
        --dry-run) dry_run=1 ;;
        --owner) ;;
        *)
            if [ "$prev" = "--owner" ]; then
                owner="$arg"
            elif [ -z "$src_arg" ]; then
                src_arg="$arg"
            elif [ -z "$project" ]; then
                project="$arg"
            fi
            ;;
        esac
        prev="$arg"
    done

    if [ -z "$src_arg" ]; then
        log_error "Uso: sudo launchinfra adopt <arquivo-nginx> [nome-projeto] [--owner <usuario>] [--dry-run]"
        return 1
    fi

    if [ "$owner" != "root" ] && [[ ! "$owner" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        log_error "Nome de usuario (--owner) invalido: $owner"
        return 1
    fi

    local src_file=""
    if [ -f "$src_arg" ]; then
        src_file=$(realpath "$src_arg" 2>/dev/null || readlink -f "$src_arg")
    elif [ -f "$NGINX_AVAILABLE/$src_arg" ]; then
        src_file=$(realpath "$NGINX_AVAILABLE/$src_arg" 2>/dev/null || readlink -f "$NGINX_AVAILABLE/$src_arg")
    else
        log_error "Arquivo de configuracao Nginx nao encontrado: $src_arg"
        return 1
    fi

    local orig_base
    orig_base=$(basename "$src_file")
    if [ -z "$project" ]; then
        project="${orig_base%.conf}"
        project=$(printf '%s' "$project" | tr '.' '-' | sed 's/[^a-zA-Z0-9_-]/-/g')
    fi

    if [[ ! "$project" =~ ^[a-zA-Z0-9_-]+$ ]] || [[ "$project" =~ \.\. ]]; then
        log_error "Nome de projeto invalido: $project"
        return 1
    fi

    local nginx_name
    if [ "$owner" = "root" ]; then
        nginx_name="$project"
    else
        nginx_name="$owner-$project"
    fi

    local target_file="$NGINX_AVAILABLE/$nginx_name"
    if [ -f "$target_file" ] && [ "$target_file" != "$src_file" ]; then
        log_error "Ja existe um projeto LaunchInfra com o nome '$nginx_name'."
        return 1
    fi

    if [ "$dry_run" -eq 1 ]; then
        echo -e "\n${BLUE}=== DRY RUN (ADOPT) ===${NC}"
        echo "  Origem:       $src_file"
        echo "  Projeto:      $project"
        echo "  Dono:         $owner"
        echo "  Destino:      $target_file"
        echo -e "${BLUE}=======================${NC}\n"
        return 0
    fi

    local backup_dir="${LAUNCHINFRA_BACKUP_DIR:-/etc/launchinfra/backups}"
    mkdir -p "$backup_dir" 2>/dev/null || true
    local backup_file
    backup_file="$backup_dir/${orig_base}.$(date +%Y%m%d-%H%M%S).bak"
    cp "$src_file" "$backup_file"

    # Prepara conteudo com cabecalho e marcadores de snippets do LaunchInfra
    local tmp_conf
    tmp_conf=$(mktemp)
    {
        if ! grep -q "^# Projeto:" "$src_file" 2>/dev/null; then
            echo "# Projeto: $project | Usuario: $owner (adotado de $orig_base)"
        fi
        if grep -q "# --- \[launchinfra:snippets:start\] ---" "$src_file" 2>/dev/null; then
            cat "$src_file"
        else
            awk '
                !inserted && /^[[:space:]]*server[[:space:]]*\{/ {
                    print
                    print "    # --- [launchinfra:snippets:start] ---"
                    print "    # --- [launchinfra:snippets:end] ---"
                    inserted = 1
                    next
                }
                { print }
            ' "$src_file"
        fi
    } > "$tmp_conf"

    local old_enabled="$NGINX_ENABLED/$orig_base"
    local old_was_enabled=0
    local old_link_target=""
    if [ -L "$old_enabled" ]; then
        old_was_enabled=1
        old_link_target=$(readlink "$old_enabled" 2>/dev/null || echo "$src_file")
    elif [ -f "$old_enabled" ]; then
        old_was_enabled=2
    fi

    run_helper tee-nginx "$target_file" < "$tmp_conf"
    rm -f "$tmp_conf"

    if [ "$old_was_enabled" -gt 0 ] && [ "$old_enabled" != "$NGINX_ENABLED/$nginx_name" ]; then
        run_helper rm-nginx "$old_enabled"
    fi
    run_helper ln-nginx "$target_file" "$NGINX_ENABLED/$nginx_name"

    if ! run_helper nginx-test; then
        log_error "nginx -t falhou apos adocao! Revertendo alteracoes..."
        run_helper rm-nginx "$NGINX_ENABLED/$nginx_name"
        if [ "$target_file" = "$src_file" ]; then
            run_helper cp-backup "$backup_file" "$target_file"
        else
            run_helper rm-nginx "$target_file"
        fi
        if [ "$old_was_enabled" -eq 1 ]; then
            run_helper ln-nginx "${old_link_target:-$src_file}" "$old_enabled"
        elif [ "$old_was_enabled" -eq 2 ]; then
            run_helper cp-backup "$backup_file" "$old_enabled"
        fi
        return 1
    fi

    run_helper nginx-reload
    log_success "Projeto '$project' adotado com sucesso para o usuario '$owner'!"
    echo "  Backup original: $backup_file"
    echo "  Config ativa:    $target_file"
    echo "  Agora voce pode usar: launchinfra --info $project | launchinfra mod $project list"
}
