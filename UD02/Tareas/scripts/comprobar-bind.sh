#!/usr/bin/env bash
# =============================================================================
# comprobar-bind.sh - Comprobación de la práctica T4 (servidor autoritativo BIND)
# Servicios de Red e Internet - 2.º ASIR
#
# Uso:
#   En el primario:           sudo bash comprobar-bind.sh ns1
#   En el secundario:         sudo bash comprobar-bind.sh ns2   (AlmaLinux o Ubuntu)
#   En un cliente de la LAN:  bash comprobar-bind.sh cliente
#
# Genera un informe de texto (informe-T4-...txt) que se entrega en Aules.
# El script NO cambia nada en el sistema: solo consulta y comprueba.
# Se puede ejecutar tantas veces como se quiera; entrega el último informe.
# =============================================================================

set -u
export LC_ALL=C

MODO="${1:-}"
if [[ "$MODO" != "ns1" && "$MODO" != "ns2" && "$MODO" != "cliente" ]]; then
    echo "Uso: sudo bash $0 ns1 | sudo bash $0 ns2 | bash $0 cliente"
    exit 1
fi
if [[ "$MODO" != "cliente" && $EUID -ne 0 ]]; then
    echo "En los modos ns1 y ns2 hay que ejecutar el script con sudo."; exit 1
fi
if ! command -v dig >/dev/null 2>&1; then
    if command -v dnf >/dev/null 2>&1; then
        echo "Falta la orden dig. Instálala con: sudo dnf install -y bind-utils"
    else
        echo "Falta la orden dig. Instálala con: sudo apt install -y bind9-dnsutils"
    fi
    exit 1
fi

# --- Datos del alumno y del escenario (se pueden pasar como variables) -------
pedir() {   # pedir VARIABLE "pregunta" "valor por defecto"
    local var="$1" texto="$2" defecto="${3:-}" valor
    [[ -n "${!var:-}" ]] && return
    if [[ -n "$defecto" ]]; then read -r -p "$texto [$defecto]: " valor; else read -r -p "$texto: " valor; fi
    printf -v "$var" '%s' "${valor:-$defecto}"
}
pedir NOMBRE   "Nombre y apellidos"
pedir APELLIDO "Tu apellido en el dominio (minúsculas, sin tildes; p. ej. garcia)"
# El apellido forma el dominio (apellido.test) y el nombre del informe:
# solo minúsculas, cifras y guiones (sin espacios ni tildes)
APELLIDO="${APELLIDO,,}"
until [[ "$APELLIDO" =~ ^[a-z0-9-]+$ ]]; do
    echo "«$APELLIDO» no vale: escribe solo el apellido del dominio, sin espacios ni tildes (p. ej. garcia)."
    read -r -p "Tu apellido en el dominio: " APELLIDO || exit 1
    APELLIDO="${APELLIDO,,}"
done
pedir NS1      "IP de ns1" "10.0.0.10"
pedir NS2      "IP de ns2" "10.0.0.20"
pedir SRV      "IP de srv (servidor web y de correo)" "10.0.0.25"
WWW="$SRV"; MAIL="$SRV"
[[ "$MODO" == "cliente" ]] && pedir ROUTER "IP del router (resolutor Unbound)" "10.0.0.1"

D="${APELLIDO}.test"
INV="0.0.10.in-addr.arpa"

INFORME="informe-T4-${MODO}-${APELLIDO}-$(date +%Y%m%d-%H%M).txt"
exec 3>&1 4>&2
exec > >(tee "$INFORME") 2>&1
TEE_PID=$!

OK=0
FALLOS=0
seccion() { printf '\n=== %s ===\n' "$1"; }
comprobar() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        printf '[ OK  ] %s\n' "$desc"; OK=$((OK + 1))
    else
        printf '[FALLO] %s\n' "$desc"; FALLOS=$((FALLOS + 1))
    fi
}
evidencia() {
    local titulo="$1"; shift
    printf '\n--- %s ---\n$ %s\n' "$titulo" "$*"
    "$@" 2>&1 | head -n 80
}

q()        { dig +tries=1 +time=3 "$@" 2>/dev/null; }
corto()    { q +short "$@" | sort | tr '\n' ' ' | sed 's/ $//'; }
estado()   { q "$@" | awk -F'status: ' '/status:/ {split($2, a, ","); print a[1]; exit}'; }
flags()    { q "$@" | awk '/;; flags:/ {print; exit}'; }
serial()   { q +short "@$1" "$D" SOA | awk '{print $3}'; }
ttl()      { q +noall +answer "$@" | awk '{print $2; exit}'; }
igual()    { [[ "$1" == "$2" ]]; }
contiene() { [[ "$1" == *"$2"* ]]; }
sin_axfr() { ! q "@$1" "$2" AXFR | grep -qE '[[:space:]]IN[[:space:]]+SOA[[:space:]]'; }
no_version() { ! q "@$1" version.bind chaos txt +short | grep -qE '9\.[0-9]+'; }
servicio() { systemctl is-active --quiet named || systemctl is-active --quiet bind9; }
recursion_no() { named-checkconf -p 2>/dev/null | grep -qE 'recursion[[:space:]]+no;'; }
# Configuración completa en una sola línea, para buscar bloques como "allow-query { ... };"
conf_plana() { named-checkconf -p 2>/dev/null | tr -s ' \t\n' ' '; }
query_abierta() { ! conf_plana | grep -qE 'allow-query \{ "?localhost"?; \};'; }
# BIND escucha en el puerto 53 de alguna dirección que no es la de loopback
escucha_red() { ss -lnu 2>/dev/null | awk '$4 ~ /:53$/ {print $4}' | grep -qvE '^(127\.|\[::1\])'; }
# Fichero de configuración sin comentarios (// # y /* ... */ de una o varias líneas) ni líneas vacías
sin_comentarios() {
    awk '{
        while (1) {
            if (dentro) { i = index($0, "*/"); if (!i) { $0 = ""; break }; $0 = substr($0, i + 2); dentro = 0 }
            i = index($0, "/*"); if (!i) break
            resto = substr($0, i + 2); j = index(resto, "*/")
            if (j) { $0 = substr($0, 1, i - 1) substr(resto, j + 2) } else { $0 = substr($0, 1, i - 1); dentro = 1; break }
        }
        print
    }' "$1" | grep -vE '^[[:space:]]*(//|#|$)'
}
firewalld_dns() { firewall-cmd --state && firewall-cmd --query-service=dns; }
selinux_enforcing() { [[ "$(getenforce 2>/dev/null)" == "Enforcing" ]]; }

# Familia de la distribución en los servidores: Red Hat (AlmaLinux) o Debian (Ubuntu)
if [[ -f /etc/named.conf && -d /var/named ]]; then
    FAMILIA="rhel"; SECDIR="/var/named/slaves"
else
    FAMILIA="debian"; SECDIR="/var/cache/bind/secondary"
fi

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

echo "INFORME DE COMPROBACIÓN - T4 Servidor autoritativo con BIND"
echo "Alumno/a:  $NOMBRE"
echo "Zona:      $D"
echo "Modo:      $MODO"
echo "Equipo:    $(hostname)"
echo "Fecha:     $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "Usuario:   $(id -un)"
echo "Sistema:   $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
echo "IPv4:      $(ip -4 -br addr 2>/dev/null | awk '$1 != "lo" {printf "%s %s  ", $1, $3}')"

# =============================================================================
if [[ "$MODO" == "ns1" ]]; then
    seccion "Parte guiada: servidor primario"
    comprobar "BIND está en marcha" servicio
    comprobar "La configuración no tiene errores (named-checkconf)" named-checkconf
    comprobar "La recursión está desactivada en la configuración" recursion_no
    comprobar "Zona $D correcta (named-checkzone)" named-checkzone "$D" "/etc/bind/db.$D"
    comprobar "Zona $INV correcta (named-checkzone)" named-checkzone "$INV" /etc/bind/db.10.0.0

    seccion "Evidencias"
    evidencia "named.conf.options" grep -vE '^\s*(//|$)' /etc/bind/named.conf.options
    evidencia "named.conf.local" grep -vE '^\s*(//|$)' /etc/bind/named.conf.local
    evidencia "Zona directa" cat "/etc/bind/db.$D"
    evidencia "Zona inversa" cat /etc/bind/db.10.0.0
    evidencia "Comprobación de las zonas" named-checkzone "$D" "/etc/bind/db.$D"
fi

# =============================================================================
if [[ "$MODO" == "ns2" ]]; then
    seccion "Parte guiada: servidor secundario"
    comprobar "BIND está en marcha" servicio
    comprobar "La configuración no tiene errores (named-checkconf)" named-checkconf
    comprobar "La recursión está desactivada en la configuración" recursion_no
    comprobar "BIND escucha en la red, no solo en 127.0.0.1 (listen-on)" escucha_red
    comprobar "Acepta consultas de otras máquinas (allow-query)" query_abierta
    comprobar "Se ha transferido la zona $D" test -s "$SECDIR/db.$D"
    comprobar "Se ha transferido la zona $INV" test -s "$SECDIR/db.10.0.0"
    if [[ "$FAMILIA" == "rhel" ]]; then
        comprobar "firewalld está activo y permite el servicio dns" firewalld_dns
        comprobar "SELinux está en modo Enforcing" selinux_enforcing
    fi

    seccion "Evidencias"
    if [[ "$FAMILIA" == "rhel" ]]; then
        evidencia "named.conf (sin comentarios)" sin_comentarios /etc/named.conf
    else
        evidencia "named.conf.local" grep -vE '^\s*(//|$)' /etc/bind/named.conf.local
    fi
    evidencia "Zonas transferidas" ls -lZ "$SECDIR/"
    evidencia "Contenido de la zona transferida" named-compilezone -f raw -F text -o - "$D" "$SECDIR/db.$D"
    evidencia "Transferencias en el registro" bash -c "journalctl -u named --no-pager 2>/dev/null | grep -iE 'transfer of|notify' | tail -n 10"
    if [[ "$FAMILIA" == "rhel" ]]; then
        evidencia "Cortafuegos" firewall-cmd --list-services
        evidencia "SELinux" getenforce
    fi
fi

# =============================================================================
if [[ "$MODO" == "cliente" ]]; then
    S1="$(serial "$NS1")"; S2="$(serial "$NS2")"

    seccion "Parte guiada: autoridad y replicación"
    comprobar "ns1 responde con autoridad para $D (flag aa)" contiene "$(flags "@$NS1" "$D" SOA)" " aa"
    comprobar "ns2 responde con autoridad para $D (flag aa)" contiene "$(flags "@$NS2" "$D" SOA)" " aa"
    comprobar "El serial tiene el formato AAAAMMDDnn ($S1)" bash -c '[[ "$1" =~ ^20[0-9]{8}$ ]]' _ "$S1"
    comprobar "ns1 y ns2 tienen el mismo serial ($S1 / $S2)" igual "$S1" "$S2"
    comprobar "Registros NS: ns1.$D y ns2.$D" igual "$(corto "@$NS1" "$D" NS)" "ns1.$D. ns2.$D."

    seccion "Parte guiada: registros (en ns1 y ns2)"
    for S in "$NS1" "$NS2"; do
        comprobar "[$S] ns1.$D -> $NS1" igual "$(corto "@$S" "ns1.$D")" "$NS1"
        comprobar "[$S] ns2.$D -> $NS2" igual "$(corto "@$S" "ns2.$D")" "$NS2"
        comprobar "[$S] www.$D -> $WWW" igual "$(corto "@$S" "www.$D")" "$WWW"
        comprobar "[$S] $D -> $WWW" igual "$(corto "@$S" "$D")" "$WWW"
        comprobar "[$S] mail.$D -> $MAIL" igual "$(corto "@$S" "mail.$D")" "$MAIL"
        comprobar "[$S] MX: 10 mail.$D" igual "$(corto "@$S" "$D" MX)" "10 mail.$D."
        comprobar "[$S] SPF (TXT v=spf1)" contiene "$(corto "@$S" "$D" TXT)" "v=spf1"
        comprobar "[$S] DMARC (_dmarc TXT v=DMARC1)" contiene "$(corto "@$S" "_dmarc.$D" TXT)" "v=DMARC1"
        comprobar "[$S] PTR $NS1 -> ns1.$D" igual "$(corto "@$S" -x "$NS1")" "ns1.$D."
        comprobar "[$S] PTR $NS2 -> ns2.$D" igual "$(corto "@$S" -x "$NS2")" "ns2.$D."
        comprobar "[$S] PTR $MAIL -> mail.$D (un único PTR)" igual "$(corto "@$S" -x "$MAIL")" "mail.$D."
    done

    seccion "Parte guiada: seguridad"
    for S in "$NS1" "$NS2"; do
        comprobar "[$S] no ofrece recursión (google.com: REFUSED)" igual "$(estado "@$S" google.com A)" "REFUSED"
        comprobar "[$S] no permite la transferencia de zona a este cliente" sin_axfr "$S" "$D"
        comprobar "[$S] no revela la versión de BIND" no_version "$S"
    done

    seccion "Reto"
    comprobar "R1: el router ($ROUTER) resuelve www.$D" igual "$(corto "@$ROUTER" "www.$D")" "$WWW"
    comprobar "R1: el router resuelve la inversa de $NS2" igual "$(corto "@$ROUTER" -x "$NS2")" "ns2.$D."
    comprobar "R1: el router sigue resolviendo Internet (www.upv.es)" test -n "$(corto "@$ROUTER" www.upv.es)"
    comprobar "R1: el sistema resuelve el nombre corto 'www' (dominio de búsqueda)" bash -c "getent hosts www | grep -qF '$WWW'"
    for S in "$NS1" "$NS2"; do
        comprobar "[$S] R2: intranet.$D es un alias (CNAME) de www.$D" igual "$(corto "@$S" "intranet.$D" CNAME)" "www.$D."
        comprobar "[$S] R2: ftp.$D -> $NS1" igual "$(corto "@$S" "ftp.$D" A)" "$NS1"
        comprobar "[$S] R2: $NS1 sigue teniendo un único PTR" igual "$(corto "@$S" -x "$NS1")" "ns1.$D."
        comprobar "[$S] R3: el TTL de www.$D es 300 s" igual "$(ttl "@$S" "www.$D" A)" "300"
    done

    seccion "Evidencias"
    evidencia "SOA en ns1" dig "@$NS1" "$D" SOA +noall +comments +answer
    evidencia "SOA en ns2" dig "@$NS2" "$D" SOA +noall +answer
    evidencia "Registros del correo" dig "@$NS2" "$D" MX +noall +answer
    evidencia "Consulta recursiva rechazada" dig "@$NS1" google.com A +noall +comments
    evidencia "Transferencia de zona desde el cliente" dig "@$NS1" "$D" AXFR
    evidencia "Resolución a través del router" dig "@$ROUTER" "intranet.$D" +noall +answer
fi

# =============================================================================
huella

seccion "Resumen"
echo "Comprobaciones correctas: $OK"
echo "Comprobaciones fallidas:  $FALLOS"
echo
echo "Informe guardado en: $(pwd)/$INFORME"

sellar
