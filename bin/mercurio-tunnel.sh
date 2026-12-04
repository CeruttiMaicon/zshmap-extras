#!/usr/bin/env bash
#
# mercurio-tunnel.sh — encaminha para o localhost do notebook todas as portas
# que estão a escutar no mercurio (via Tailscale + SSH), sem mexer no /etc/hosts.
#
# Uso (no notebook):
#   mercurio          abre os túneis e fica a vigiar: serviços que sobem ou descem
#                     no mercurio entram e saem sozinhos (Ctrl+C fecha tudo)
#   mercurio ls       só lista o que está a correr no mercurio
#   mercurio stop     fecha um túnel que tenha ficado aberto
#
# Variáveis opcionais:
#   MERCURIO_HOST          nome do nó no Tailscale (padrão: mercurio)
#   MERCURIO_USER          utilizador SSH no mercurio; se definido, não pergunta
#                          (sem ele, pergunta sempre; Enter repete o último usado)
#   MERCURIO_INTERVAL      segundos entre verificações (padrão: 10)
#   MERCURIO_IGNORE_PORTS  portas a ignorar (padrão: "22 53 631")
#   MERCURIO_IGNORE_PROCS  processos a ignorar, regex (padrão: "claude|orca-ide|ssh|sshd")
#
# Porta local: a mesma do mercurio. Se estiver ocupada no notebook (ou for < 1024),
# usa +10000 (ex.: 80 -> 10080, 3306 ocupada -> 13306).

set -uo pipefail

host_name="${MERCURIO_HOST:-mercurio}"
ssh_user="${MERCURIO_USER:-}"
user_cache="${XDG_CACHE_HOME:-$HOME/.cache}/mercurio-tunnel.user"
interval="${MERCURIO_INTERVAL:-10}"
ignore_ports="${MERCURIO_IGNORE_PORTS:-22 53 631}"
ignore_procs="${MERCURIO_IGNORE_PROCS:-claude|orca-ide|ssh|sshd}"
sock="${XDG_RUNTIME_DIR:-$HOME/.ssh}/mercurio-tunnel.sock"

c_ok=$'\e[32m' c_off=$'\e[31m' c_dim=$'\e[2m' c_b=$'\e[1m' c_0=$'\e[0m'

# Corre no mercurio: imprime "porta<TAB>rótulo" de cada serviço TCP útil.
read -r -d '' REMOTE_DISCOVER <<'EOF'
ignore_ports=" $1 "; ignore_procs="$2"
read -r eph_min _ < /proc/sys/net/ipv4/ip_local_port_range
declare -A dk seen
if command -v docker >/dev/null 2>&1; then
    while IFS=$'\t' read -r name ports; do
        for hp in $(grep -oE ':[0-9]+->' <<<"$ports" | sed -E 's/^:([0-9]+)->$/\1/'); do
            dk[$hp]=$name
        done
    done < <(docker ps --format '{{.Names}}{{"\t"}}{{.Ports}}' 2>/dev/null)
fi
while read -r _ _ _ local _ rest; do
    port=${local##*:}; addr=${local%:*}
    case $addr in 127.0.0.1|0.0.0.0|'*'|'[::]'|'[::1]') ;; *) continue ;; esac
    [[ $port =~ ^[0-9]+$ ]] || continue
    [[ -n ${seen[$port]:-} || $ignore_ports == *" $port "* ]] && continue
    proc="" pid="" label=""
    if [[ $rest =~ users:\(\(\"([^\"]+)\",pid=([0-9]+) ]]; then
        proc=${BASH_REMATCH[1]} pid=${BASH_REMATCH[2]}
    fi
    [[ -n $proc && $proc =~ ^($ignore_procs)$ ]] && continue
    if [[ -n ${dk[$port]:-} ]]; then
        label="🐳 ${dk[$port]}"
    else
        # Portas efémeras sem contentor são quase sempre ruído (IDEs, agentes...).
        (( port >= eph_min )) && continue
        # Nome do projeto a partir da pasta do processo (repo git + subpasta).
        label=${proc:-?}
        [[ $label == MainThread ]] && label=node
        cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null || true)
        if [[ -n $cwd && $cwd != "$HOME" && $cwd != / ]]; then
            top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null || true)
            proj=${cwd##*/}
            [[ -n $top && $top != "$cwd" ]] && proj="${top##*/}/${cwd#"$top"/}"
            [[ -n $top && $top == "$cwd" ]] && proj=${top##*/}
            label="$proj ($label)"
        fi
    fi
    seen[$port]=1
    printf '%s\t%s\n' "$port" "$label"
done < <(ss -Hltnp 2>/dev/null) | sort -n
EOF

die() { echo "❌ $*" >&2; exit 1; }

ask_user() {
    [[ -n $ssh_user ]] && return
    local last="" answer
    [[ -r $user_cache ]] && last=$(<"$user_cache")
    read -r -p "👤 Utilizador SSH no $host_name${last:+ [$last]}: " answer </dev/tty || exit 1
    ssh_user=${answer:-$last}
    [[ -n $ssh_user ]] || die "indica o utilizador SSH"
    mkdir -p "${user_cache%/*}" && printf '%s\n' "$ssh_user" >"$user_cache"
}

resolve_target() {
    local ip
    ip=$(tailscale ip -4 "$host_name" 2>/dev/null | head -n 1)
    echo "$ssh_user@${ip:-$host_name}"
}

ssh_opts=(-o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o ConnectTimeout=8)

master_alive() { ssh -S "$sock" -O check "$target" >/dev/null 2>&1; }

discover() {
    # Reutiliza a ligação mestre se existir (rápido); senão abre uma.
    ssh "${ssh_opts[@]}" -S "$sock" "$target" \
        bash -s -- "'$ignore_ports'" "'$ignore_procs'" <<<"$REMOTE_DISCOVER"
}

local_busy() { [[ -n $(ss -Hltn "sport = :$1" 2>/dev/null) ]]; }

pick_local_port() {
    local p=$1
    (( p < 1024 )) && p=$((p + 10000))
    while local_busy "$p"; do
        p=$((p + 10000))
        (( p > 65535 )) && return 1
    done
    echo "$p"
}

cmd_ls() {
    local out
    out=$(discover) || die "não consegui ligar ao $host_name ($target)"
    [[ -z $out ]] && { echo "Nada a correr no $host_name."; return; }
    printf "${c_b}%-7s %s${c_0}\n" PORTA SERVIÇO
    while IFS=$'\t' read -r port label; do printf '%-7s %s\n' "$port" "$label"; done <<<"$out"
}

cmd_stop() {
    if master_alive; then
        ssh -S "$sock" -O exit "$target" >/dev/null 2>&1
        echo "🔌 Túnel para o $host_name fechado."
    else
        echo "Não há túnel aberto para o $host_name."
    fi
}

declare -A fwd_local fwd_label

forward_add() {
    local rp=$1 label=$2 lp
    lp=$(pick_local_port "$rp") || { echo "${c_off}⚠ sem porta local livre para $rp${c_0}"; return; }
    if ssh -S "$sock" -O forward -L "127.0.0.1:$lp:localhost:$rp" "$target" >/dev/null 2>&1; then
        fwd_local[$rp]=$lp fwd_label[$rp]=$label
        local note=""; [[ $lp != "$rp" ]] && note=" ${c_dim}(no mercurio: $rp)${c_0}"
        printf "${c_ok}+${c_0} %-28s localhost:%s%s\n" "$label" "$lp" "$note"
    fi
}

forward_remove() {
    local rp=$1 lp=${fwd_local[$1]}
    ssh -S "$sock" -O cancel -L "127.0.0.1:$lp:localhost:$rp" "$target" >/dev/null 2>&1
    printf "${c_off}-${c_0} %-28s localhost:%s ${c_dim}(parou no mercurio)${c_0}\n" "${fwd_label[$rp]}" "$lp"
    unset "fwd_local[$rp]" "fwd_label[$rp]"
}

sync_forwards() {
    local out rp label
    out=$(discover) || return 1
    declare -A now=()
    while IFS=$'\t' read -r rp label; do
        [[ -z $rp ]] && continue
        now[$rp]=1
        [[ -z ${fwd_local[$rp]:-} ]] && forward_add "$rp" "$label"
    done <<<"$out"
    for rp in "${!fwd_local[@]}"; do
        [[ -z ${now[$rp]:-} ]] && forward_remove "$rp"
    done
    return 0
}

connect() {
    ssh "${ssh_opts[@]}" -f -N -M -S "$sock" -o ControlPersist=no -o ExitOnForwardFailure=no "$target"
}

cmd_up() {
    master_alive && die "já há um túnel aberto para o $host_name (fecha com: mercurio stop)"
    trap 'echo; cmd_stop; exit 0' INT TERM HUP
    echo "🛰  A ligar ao $host_name ($target)..."
    connect || die "não consegui ligar ao $host_name. O Tailscale está ligado? (tailscale status)"
    sync_forwards
    echo "${c_dim}A vigiar novos serviços a cada ${interval}s — Ctrl+C para fechar.${c_0}"
    while sleep "$interval"; do
        if ! master_alive; then
            echo "${c_off}⚠ ligação perdida, a reconectar...${c_0}"
            fwd_local=() fwd_label=()
            connect 2>/dev/null || continue
            echo "${c_ok}✔ reconectado${c_0}"
        fi
        sync_forwards
    done
}

[[ $(hostname -s) == "$host_name" ]] && die "já estás no $host_name — corre isto no notebook."
command -v ssh >/dev/null || die "ssh não encontrado"
# O stop só fala com o socket local: não precisa de utilizador.
[[ ${1:-up} == stop || ${1:-up} == down ]] || ask_user
target=$(resolve_target)

case "${1:-up}" in
    up) cmd_up ;;
    ls | list) cmd_ls ;;
    stop | down) cmd_stop ;;
    *) echo "Uso: mercurio [up|ls|stop]"; exit 1 ;;
esac
