#!/bin/bash
# LaunchInfra Workspace Guard — confinamento de navegacao em Bash puro (zero dependencias)
# Carregado a partir de ~/.bash_profile e ~/.bashrc gerenciados pelo LaunchInfra.

if [ "${_LI_GUARD_LOADED:-0}" = "1" ]; then
    return 0
fi

umask 027
CDPATH=""

LAUNCHINFRA_WORKSPACE="${LAUNCHINFRA_WORKSPACE:-$HOME}"
LAUNCHINFRA_ALLOWED_ROOTS="${LAUNCHINFRA_ALLOWED_ROOTS:-$LAUNCHINFRA_WORKSPACE:$HOME}"

_li_resolve_path() {
    local target="$1"
    if command -v realpath >/dev/null 2>&1; then
        realpath -m "$target" 2>/dev/null
    else
        readlink -f "$target" 2>/dev/null || printf '%s' "$target"
    fi
}

_li_path_allowed() {
    local candidate="$1"
    local resolved
    resolved=$(_li_resolve_path "$candidate")
    [ -n "$resolved" ] || return 1

    local roots=()
    IFS=':' read -ra roots <<< "$LAUNCHINFRA_ALLOWED_ROOTS"
    local root resolved_root
    for root in "${roots[@]}"; do
        [ -n "$root" ] || continue
        resolved_root=$(_li_resolve_path "$root")
        if [ "$resolved" = "$resolved_root" ] || [[ "$resolved" == "$resolved_root"/* ]]; then
            return 0
        fi
    done
    return 1
}

cd() {
    local target="${1:-$LAUNCHINFRA_WORKSPACE}"
    if [ "$target" = "-" ]; then
        target="${OLDPWD:-$LAUNCHINFRA_WORKSPACE}"
    fi
    if ! _li_path_allowed "$target"; then
        echo "Acesso restrito ao seu workspace: $LAUNCHINFRA_WORKSPACE" >&2
        return 1
    fi
    builtin cd "$target" || return $?
}

pushd() {
    local target="${1:-$LAUNCHINFRA_WORKSPACE}"
    if ! _li_path_allowed "$target"; then
        echo "Acesso restrito ao seu workspace: $LAUNCHINFRA_WORKSPACE" >&2
        return 1
    fi
    builtin pushd "$@" || return $?
}

popd() {
    builtin popd "$@" || return $?
    if ! _li_path_allowed "$PWD"; then
        builtin cd "$LAUNCHINFRA_WORKSPACE" || true
        echo "Acesso restrito ao seu workspace: $LAUNCHINFRA_WORKSPACE" >&2
        return 1
    fi
}

# No login em $HOME (ou fora das raizes permitidas), aterrissa direto no workspace
if [ "$PWD" = "$HOME" ] && [ -d "$LAUNCHINFRA_WORKSPACE" ] && [ "$LAUNCHINFRA_WORKSPACE" != "$HOME" ]; then
    builtin cd "$LAUNCHINFRA_WORKSPACE" 2>/dev/null || true
elif ! _li_path_allowed "$PWD"; then
    builtin cd "$LAUNCHINFRA_WORKSPACE" 2>/dev/null || true
fi

_LI_GUARD_LOADED=1
readonly _LI_GUARD_LOADED CDPATH LAUNCHINFRA_WORKSPACE LAUNCHINFRA_ALLOWED_ROOTS
readonly -f _li_resolve_path _li_path_allowed cd pushd popd
