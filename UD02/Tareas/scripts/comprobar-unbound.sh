#!/usr/bin/env bash
# =============================================================================
# comprobar-unbound.sh - Comprobación de las prácticas de Unbound:
#   T2.3.1 (resolutor recursivo) y T2.3.2 (reenviador, alternativa a la T2.3.1)
# Servicios de Red e Internet - 2.º ASIR
#
# Uso:
#   En el router (donde está Unbound):   sudo bash comprobar-unbound.sh router
#   En un cliente de la LAN (Xubuntu):   bash comprobar-unbound.sh cliente
#
# En el router detecta la versión: si hay un forward-zone para ".", es la T2.3.2.
# En el cliente lo pregunta (o se pasa con TIPO=recursivo | TIPO=reenviador).
#
# Genera un informe de texto (informe-T2.3.x-...txt) que se entrega en Aules.
# El script NO cambia nada en el sistema: solo consulta y comprueba.
# Se puede ejecutar tantas veces como se quiera; entrega el último informe.
# =============================================================================

set -u
export LC_ALL=C

MODO="${1:-}"
if [[ "$MODO" != "router" && "$MODO" != "cliente" ]]; then
    echo "Uso: sudo bash $0 router    (en el router con Unbound)"
    echo "     bash $0 cliente        (en un cliente de la LAN)"
    exit 1
fi

if ! command -v dig >/dev/null 2>&1; then
    echo "Falta la orden dig. Instálala con: sudo apt install -y bind9-dnsutils"
    exit 1
fi

# --- Datos del alumno y del escenario (se pueden pasar como variables) -------
[[ -z "${NOMBRE:-}" ]]   && read -r -p "Nombre y apellidos: " NOMBRE
[[ -z "${APELLIDO:-}" ]] && read -r -p "Tu apellido en el dominio (minúsculas, sin tildes; p. ej. garcia): " APELLIDO
# El apellido forma el dominio (apellido.test) y el nombre del informe:
# solo minúsculas, cifras y guiones (sin espacios ni tildes)
APELLIDO="${APELLIDO,,}"
until [[ "$APELLIDO" =~ ^[a-z0-9-]+$ ]]; do
    echo "«$APELLIDO» no vale: escribe solo el apellido del dominio, sin espacios ni tildes (p. ej. garcia)."
    read -r -p "Tu apellido en el dominio: " APELLIDO || exit 1
    APELLIDO="${APELLIDO,,}"
done
[[ -z "${ROUTER:-}" ]]   && { read -r -p "IP del router en la LAN [10.0.0.1]: " ROUTER; ROUTER="${ROUTER:-10.0.0.1}"; }
DOMINIO="${APELLIDO}.test"
BLOQUEADO="tiktok.com"

# --- Versión de la práctica: recursivo (T2.3.1) o reenviador (T2.3.2) ---------
# reenvia_todo: hay un bloque forward-zone con name: "." en la configuración
reenvia_todo() {
    cat /etc/unbound/unbound.conf /etc/unbound/unbound.conf.d/*.conf 2>/dev/null | awk '
        /^[[:space:]]*forward-zone:/ { f = 1; next }
        /^[[:space:]]*[a-z-]+:[[:space:]]*(#.*)?$/ { f = 0 }
        f && /^[[:space:]]*name:[[:space:]]*"?\."?[[:space:]]*(#.*)?$/ { ok = 1 }
        END { exit !ok }'
}
no_reenvia() { ! reenvia_todo; }
if [[ -z "${TIPO:-}" ]]; then
    if [[ "$MODO" == "router" ]]; then
        if reenvia_todo; then TIPO=reenviador; else TIPO=recursivo; fi
    else
        read -r -p "¿Qué versión has hecho: recursivo (T2.3.1) o reenviador (T2.3.2)? [recursivo]: " TIPO
    fi
fi
if [[ "${TIPO:-}" == reen* ]]; then
    TIPO=reenviador; PRACTICA="T2.3.2"; TITULO="Resolutor reenviador con Unbound"
else
    TIPO=recursivo;  PRACTICA="T2.3.1"; TITULO="Resolutor recursivo con Unbound"
fi

INFORME="informe-${PRACTICA}-${MODO}-${APELLIDO}-$(date +%Y%m%d-%H%M).txt"
exec 3>&1 4>&2
exec > >(tee "$INFORME") 2>&1
TEE_PID=$!

OK=0
FALLOS=0

seccion() { printf '\n=== %s ===\n' "$1"; }

# comprobar "descripción" orden [argumentos...]
comprobar() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        printf '[ OK  ] %s\n' "$desc"; OK=$((OK + 1))
    else
        printf '[FALLO] %s\n' "$desc"; FALLOS=$((FALLOS + 1))
    fi
}

# evidencia "título" orden [argumentos...]: muestra la salida de una orden
evidencia() {
    local titulo="$1"; shift
    printf '\n--- %s ---\n$ %s\n' "$titulo" "$*"
    "$@" 2>&1 | head -n 40
}

q()      { dig +tries=1 +time=5 "$@" 2>/dev/null; }
estado() { q "$@" | awk -F'status: ' '/status:/ {split($2, a, ","); print a[1]; exit}'; }
flags()  { q "$@" | awk '/;; flags:/ {print; exit}'; }
contiene()     { [[ "$1" == *"$2"* ]]; }
escucha_en()   { ss -lnu | grep -qF "$1:53 "; }
no_escucha_en(){ ! ss -lnu | grep -qF "$1:53 "; }
no_escucha_todas() { ! ss -lnup | grep unbound | grep -qE '(0\.0\.0\.0|\*):53 '; }
no_revela()    { ! q @"$ROUTER" "$1" chaos txt +short | grep -qiF "$2"; }
dhcp_tiene()   { grep -qE "$1" <<< "$DHCP"; }
# aviso_concesion: qué ha recibido el cliente por DHCP, hace cuánto y cómo renovarlo.
# NetworkManager no actualiza estos datos hasta que renueva la concesión.
aviso_concesion() {
    local ifz con opc dns dom exp dur
    ifz="$(ip route show default 2>/dev/null | awk '{print $5; exit}')"
    [[ -z "$ifz" ]] && return
    con="$(nmcli -g GENERAL.CONNECTION device show "$ifz" 2>/dev/null)"
    opc="$(nmcli -t -f DHCP4 device show "$ifz" 2>/dev/null)"
    dns="$(awk -F' = ' '/:domain_name_servers = / {print $2}' <<< "$opc")"
    dom="$(awk -F' = ' '/:domain_(name|search) = / {print $2}' <<< "$opc" | paste -sd' ')"
    exp="$(awk -F' = ' '/:expiry = / {print $2}' <<< "$opc")"
    dur="$(awk -F' = ' '/:dhcp_lease_time = / {print $2}' <<< "$opc")"
    echo "        Recibido por DHCP en $ifz: DNS ${dns:-ninguno}; dominio ${dom:-ninguno}"
    if [[ "$exp" =~ ^[0-9]+$ && "$dur" =~ ^[0-9]+$ ]]; then
        echo "        Concesión obtenida hace $(( ($(date +%s) - exp + dur) / 60 )) min."
    fi
    echo "        Si has cambiado Kea después, renueva la concesión y repite la comprobación:"
    echo "          sudo nmcli connection up \"${con:-<conexión>}\""
}

# >>> huella-laboratorio v1 >>>
# Bloque común a TODOS los scripts de comprobación (copia de programación/herramientas/huella.sh).

# huella: datos que identifican la máquina (virtual) del alumno. Son los mismos
# en todos los informes de una misma máquina durante todo el curso.
huella() {
    local valor
    printf '\n=== Huella del laboratorio ===\n'
    valor="$(cat /etc/machine-id 2>/dev/null)"
    echo "HUELLA machine-id: ${valor:-?}"
    valor="$(cat /sys/class/dmi/id/product_uuid 2>/dev/null)"
    echo "HUELLA vm-uuid: ${valor:-?}"
    valor="$(stat -c %W / 2>/dev/null)"
    if [[ "${valor:-0}" =~ ^[0-9]+$ && "${valor:-0}" -gt 0 ]]; then
        valor="$(date -d "@$valor" '+%Y-%m-%d %H:%M')"
    elif [[ -d /var/log/installer ]]; then
        valor="$(date -r /var/log/installer '+%Y-%m-%d %H:%M')"
    else
        valor=""
    fi
    echo "HUELLA instalado: ${valor:-?}"
    valor="$(ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null | awk '{print $2}')"
    echo "HUELLA ssh-host: ${valor:-?}"
    ip -o link show 2>/dev/null | awk '{
        n = $2; sub(/@.*/, "", n); sub(/:$/, "", n)
        if (n ~ /^(veth|docker|br-|virbr)/) next
        for (i = 1; i < NF; i++)
            if ($i == "link/ether" && $(i + 1) != "00:00:00:00:00:00") print "HUELLA mac: " n " " $(i + 1)
    }'
}

# sellar: cierra el informe y añade un resumen (hash) de su contenido.
# Si alguien edita el informe después, el sello deja de coincidir.
sellar() {
    exec 1>&3 2>&4 3>&- 4>&-
    wait "$TEE_PID" 2>/dev/null
    local s
    s="$(sha256sum < "$INFORME" | cut -c1-16)"
    echo "SELLO: $s" | tee -a "$INFORME"
    echo "No edites el informe: si cambia, el sello deja de ser válido."
}
# <<< huella-laboratorio v1 <<<

# --- Cabecera del informe ----------------------------------------------------
echo "INFORME DE COMPROBACIÓN - $PRACTICA $TITULO"
echo "Alumno/a:  $NOMBRE"
echo "Dominio:   $DOMINIO"
echo "Modo:      $MODO"
echo "Versión:   $TIPO"
echo "Equipo:    $(hostname)"
echo "Fecha:     $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "Usuario:   $(id -un)"
echo "Sistema:   $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
echo "IPv4:      $(ip -4 -br addr 2>/dev/null | awk '$1 != "lo" {printf "%s %s  ", $1, $3}')"

# =============================================================================
if [[ "$MODO" == "router" ]]; then
    if [[ $EUID -ne 0 ]]; then
        echo; echo "En modo router hay que ejecutar el script con sudo."; exit 1
    fi

    EXT_IF="$(ip route show default 2>/dev/null | awk '{print $5; exit}')"
    EXT_IP="$(ip -4 -br addr show dev "$EXT_IF" 2>/dev/null | awk '{print $3}' | cut -d/ -f1)"
    echo "Interfaz externa: ${EXT_IF:-?} (${EXT_IP:-?})"

    seccion "Parte guiada: servicio"
    comprobar "Unbound está instalado" command -v unbound
    comprobar "La configuración no tiene errores (unbound-checkconf)" unbound-checkconf
    comprobar "El servicio está en marcha" systemctl is-active --quiet unbound
    comprobar "El servicio arranca con el sistema" systemctl is-enabled --quiet unbound
    comprobar "Escucha en $ROUTER:53" escucha_en "$ROUTER"
    comprobar "No escucha en todas las interfaces (0.0.0.0)" no_escucha_todas
    if [[ -n "$EXT_IP" ]]; then
        comprobar "No escucha en la interfaz externa ($EXT_IP)" no_escucha_en "$EXT_IP"
    fi

    if [[ "$TIPO" == "recursivo" ]]; then
        comprobar "Es recursivo: resuelve desde la raíz, sin reenviar (no hay forward-zone \".\")" no_reenvia
    else
        comprobar "Reenvía todas las consultas a otro resolutor (forward-zone \".\")" reenvia_todo
        comprobar "Unbound tiene cargado el reenvío (unbound-control list_forwards)" \
            bash -c "unbound-control list_forwards 2>/dev/null | grep -qE '^\. IN forward'"
    fi

    seccion "Parte guiada: resolución"
    comprobar "Resuelve nombres de Internet (www.example.org)" test -n "$(q @"$ROUTER" www.example.org +short)"
    comprobar "Valida DNSSEC (flag ad en www.example.org)" contiene "$(flags @"$ROUTER" www.example.org)" " ad"
    comprobar "Rechaza firmas DNSSEC incorrectas (dnssec-failed.org: SERVFAIL)" test "$(estado @"$ROUTER" dnssec-failed.org +time=15 +tries=2)" = "SERVFAIL"

    ANTES="$(unbound-control stats_noreset 2>/dev/null | awk -F= '/^total.num.cachehits=/ {print $2}')"
    q @"$ROUTER" es.wikipedia.org >/dev/null
    q @"$ROUTER" es.wikipedia.org >/dev/null
    DESPUES="$(unbound-control stats_noreset 2>/dev/null | awk -F= '/^total.num.cachehits=/ {print $2}')"
    comprobar "La caché responde las consultas repetidas (cachehits ${ANTES:-?} -> ${DESPUES:-?})" \
        test "${DESPUES:-0}" -gt "${ANTES:-0}"

    if [[ "$TIPO" == "reenviador" ]]; then
        if cat /etc/unbound/unbound.conf.d/*.conf 2>/dev/null | grep -qE '^[[:space:]]*forward-tls-upstream:[[:space:]]*yes'; then
            comprobar "Las consultas salen cifradas por DNS sobre TLS (conexión al puerto 853)" \
                bash -c "ss -tnH state established '( dport = :853 )' | grep -q ."
        else
            echo "[AVISO] Reenvío sin cifrar (puerto 53): solo se acepta si tu red bloquea el puerto 853. Indícalo en la entrega."
        fi
    fi

    seccion "Reto"
    comprobar "R2: $BLOQUEADO está bloqueado (NXDOMAIN)" test "$(estado @"$ROUTER" "$BLOQUEADO")" = "NXDOMAIN"
    comprobar "R2: sus subdominios también (www.$BLOQUEADO: NXDOMAIN)" test "$(estado @"$ROUTER" "www.$BLOQUEADO")" = "NXDOMAIN"
    comprobar "R2: el resto de dominios sigue funcionando (www.upv.es)" test -n "$(q @"$ROUTER" www.upv.es +short)"
    comprobar "R3: no revela su versión (version.server)" no_revela version.server unbound
    comprobar "R3: no revela su nombre (id.server)" no_revela id.server "$(hostname)"

    seccion "Evidencias"
    evidencia "Comprobación de la configuración" unbound-checkconf
    for f in /etc/unbound/unbound.conf.d/*.conf; do
        evidencia "Fichero $f" grep -vE '^\s*(#|$)' "$f"
    done
    evidencia "Puertos a la escucha" bash -c "ss -lntup | grep ':53 '"
    if [[ "$TIPO" == "reenviador" ]]; then
        evidencia "Reenvíos cargados" unbound-control list_forwards
        evidencia "Conexiones salientes de Unbound" bash -c "ss -tnp state established '( dport = :853 or dport = :53 )' | grep -E 'unbound|Peer'"
    fi
    evidencia "Estadísticas de la caché" bash -c "unbound-control stats_noreset | grep -E 'total.num.(queries|cachehits|cachemiss)|msg.cache.count|rrset.cache.count'"
    evidencia "Consulta con validación DNSSEC" dig @"$ROUTER" www.example.org +noall +comments +answer
fi

# =============================================================================
if [[ "$MODO" == "cliente" ]]; then
    seccion "Parte guiada: el cliente usa el resolutor"
    comprobar "El resolutor $ROUTER responde a la LAN (es.wikipedia.org)" test -n "$(q @"$ROUTER" es.wikipedia.org +short)"
    comprobar "El resolutor del sistema resuelve nombres de Internet (getent hosts www.upv.es)" getent hosts www.upv.es

    seccion "Reto"
    if command -v nmcli >/dev/null 2>&1; then
        DHCP="$(nmcli -t -f DHCP4 device show 2>/dev/null)"
        comprobar "R1: el DHCP entrega $ROUTER como único servidor DNS" dhcp_tiene "domain_name_servers = ${ROUTER//./\\.}\$"
        comprobar "R1: el DHCP entrega el dominio de búsqueda $DOMINIO" dhcp_tiene "domain_(name|search) = .*${DOMINIO//./\\.}"
        if ! dhcp_tiene "domain_name_servers = ${ROUTER//./\\.}\$" || ! dhcp_tiene "domain_(name|search) = .*${DOMINIO//./\\.}"; then
            aviso_concesion
        fi
    else
        echo "[AVISO] No hay nmcli: comprueba a mano que el cliente recibe el DNS y el dominio por DHCP."
    fi
    comprobar "R2: $BLOQUEADO está bloqueado también para el cliente" test "$(estado @"$ROUTER" "$BLOQUEADO")" = "NXDOMAIN"

    seccion "Evidencias"
    command -v nmcli >/dev/null 2>&1 && evidencia "Opciones recibidas por DHCP" bash -c "nmcli -t -f DHCP4 device show | grep -E 'domain_name|domain_search|routers|ip_address'"
    command -v resolvectl >/dev/null 2>&1 && evidencia "Resolutor del sistema" resolvectl status
    evidencia "Consulta desde la LAN" dig @"$ROUTER" es.wikipedia.org +noall +comments +answer
    evidencia "Dominio bloqueado" dig @"$ROUTER" "$BLOQUEADO" +noall +comments
fi

# =============================================================================
huella

seccion "Resumen"
echo "Comprobaciones correctas: $OK"
echo "Comprobaciones fallidas:  $FALLOS"
echo
echo "Informe guardado en: $(pwd)/$INFORME"

sellar
