#!/usr/bin/env bash
# =============================================================================
# comprobar-apache.sh - Comprobación de la práctica T3.1 (instalación de Apache)
# Servicios de Red e Internet - 2.º ASIR
#
# Uso:
#   En el servidor web (srv):  sudo bash comprobar-apache.sh srv
#   En un cliente de la LAN:   bash comprobar-apache.sh cliente
#
# Genera un informe de texto (informe-T3.1-...txt) que se entrega en Aules.
# El script NO cambia nada en el sistema: solo consulta y comprueba.
# Se puede ejecutar tantas veces como se quiera; entrega el último informe.
# =============================================================================

set -u
export LC_ALL=C

MODO="${1:-}"
if [[ "$MODO" != "srv" && "$MODO" != "cliente" ]]; then
    echo "Uso: sudo bash $0 srv | bash $0 cliente"
    exit 1
fi
if [[ "$MODO" == "srv" && $EUID -ne 0 ]]; then
    echo "En el modo srv hay que ejecutar el script con sudo."; exit 1
fi
if ! command -v curl >/dev/null 2>&1; then
    echo "Falta la orden curl. Instálala con: sudo apt install -y curl"; exit 1
fi
if [[ "$MODO" == "cliente" ]] && ! command -v dig >/dev/null 2>&1; then
    echo "Falta la orden dig. Instálala con: sudo apt install -y bind9-dnsutils"; exit 1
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
pedir SRV      "IP de srv (servidor web)" "10.0.0.25"
[[ "$MODO" == "cliente" ]] && pedir ROUTER "IP del router (resolutor Unbound)" "10.0.0.1"

D="${APELLIDO}.test"
LAN="10.0.0.0/24"
LOGDIR="/var/log/apache2"

INFORME="informe-T3.1-${MODO}-${APELLIDO}-$(date +%Y%m%d-%H%M).txt"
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

igual()    { [[ "$1" == "$2" ]]; }
contiene() { [[ "$1" == *"$2"* ]]; }
corto()    { dig +tries=1 +time=3 +short "$@" 2>/dev/null | sort | tr '\n' ' ' | sed 's/ $//'; }
resuelve() { getent hosts "$1" 2>/dev/null | awk '{print $1; exit}'; }
# Código de estado HTTP y cabeceras/cuerpo de una URL
codigo()   { curl -s -o /dev/null -m 5 -w '%{http_code}' "$1" 2>/dev/null; }
cuerpo()   { curl -s -m 5 "$1" 2>/dev/null; }
# Página de error propia: el código esperado, el dominio del alumno y no el texto de la de Apache
error_propio()  {
    local url="$1" cod="$2" cuerpo
    [[ "$(codigo "$url")" == "$cod" ]] || return 1
    cuerpo="$(cuerpo "$url")"
    [[ "$cuerpo" == *"$D"* && "$cuerpo" != *"was not found on this server"* ]]
}
cabecera() { curl -sI -m 5 "$1" 2>/dev/null | tr -d '\r' | awk -F': ' -v h="$2" 'tolower($1) == tolower(h) {print $2; exit}'; }

# --- Comprobaciones del servidor ---------------------------------------------
tiene_ip()      { ip -4 -br addr 2>/dev/null | grep -qE "[[:space:]]$SRV/"; }
escucha_80()    { ss -tln 2>/dev/null | awk '{print $4}' | grep -qE ':80$'; }
sin_ah00558()   { ! apache2ctl configtest 2>&1 | grep -q AH00558; }
ufw_activo()    { ufw status 2>/dev/null | grep -q '^Status: active'; }
# HTTP y HTTPS abiertos: con el perfil "Apache Full" o con los puertos 80 y 443
ufw_web()       {
    local s; s="$(ufw status 2>/dev/null)"
    grep -qE '^Apache Full[[:space:]]+ALLOW' <<<"$s" ||
        { grep -qE '^(80|80/tcp)[[:space:]]+ALLOW' <<<"$s" && grep -qE '^(443|443/tcp)[[:space:]]+ALLOW' <<<"$s"; }
}
ufw_deny_in()   { ufw status verbose 2>/dev/null | grep -qE '^Default: deny \(incoming\)'; }
# Reglas que abren SSH (puerto 22 o perfil OpenSSH): debe haber alguna y todas solo desde la LAN
reglas_ssh()    { ufw status 2>/dev/null | grep -E '^(22|22/tcp|OpenSSH)([[:space:]]|\(v6\))' | grep -E 'ALLOW|LIMIT'; }
ssh_solo_lan()  { local r; r="$(reglas_ssh)"; [[ -n "$r" ]] && ! grep -qvE "[[:space:]]${LAN//./\\.}([[:space:]]|$)" <<<"$r"; }
ssh_limit()     { local r; r="$(reglas_ssh)"; [[ -n "$r" ]] && ! grep -qv 'LIMIT' <<<"$r"; }
visitas_lan()   { cat "$LOGDIR"/access.log* 2>/dev/null | awk -v s="$SRV" '$1 ~ /^10\.0\.0\./ && $1 != s' | grep -q .; }
# Directivas activas: apache2.conf y lo que está en *-enabled (se siguen los enlaces)
conf_activa()   { grep -RhsiE "^[[:space:]]*$1[[:space:]]" /etc/apache2/apache2.conf /etc/apache2/conf-enabled/ /etc/apache2/sites-enabled/; }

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

echo "INFORME DE COMPROBACIÓN - T3.1 Instalación y configuración básica de Apache"
echo "Alumno/a:  $NOMBRE"
echo "Dominio:   $D"
echo "Modo:      $MODO"
echo "Equipo:    $(hostname)"
echo "Fecha:     $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "Usuario:   $(id -un)"
echo "Sistema:   $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
echo "IPv4:      $(ip -4 -br addr 2>/dev/null | awk '$1 != "lo" {printf "%s %s  ", $1, $3}')"

# =============================================================================
if [[ "$MODO" == "srv" ]]; then
    seccion "Parte guiada: la máquina en el laboratorio"
    comprobar "La máquina tiene la IP fija $SRV" tiene_ip
    comprobar "El nombre de la máquina es srv-$APELLIDO" igual "$(hostname)" "srv-$APELLIDO"
    comprobar "El sistema resuelve www.$D -> $SRV (DNS del laboratorio)" igual "$(resuelve "www.$D")" "$SRV"

    seccion "Parte guiada: Apache"
    comprobar "Apache está en marcha" systemctl is-active --quiet apache2
    comprobar "Apache arranca al iniciar la máquina (enabled)" systemctl is-enabled --quiet apache2
    comprobar "Apache escucha en el puerto 80" escucha_80
    comprobar "La configuración no tiene errores (apache2ctl configtest)" apache2ctl configtest
    comprobar "ServerName global definido (sin el aviso AH00558)" sin_ah00558
    comprobar "El fragmento servername.conf está activado (a2enconf)" test -L /etc/apache2/conf-enabled/servername.conf
    comprobar "La página de inicio es la tuya (contiene $D)" grep -qF "$D" /var/www/html/index.html
    comprobar "El registro de acceso tiene visitas desde otra máquina de la LAN" visitas_lan

    seccion "Parte guiada: cortafuegos"
    comprobar "ufw está activo" ufw_activo
    comprobar "ufw rechaza por defecto las conexiones entrantes" ufw_deny_in
    comprobar "ufw permite HTTP (80/tcp) y HTTPS (443/tcp)" ufw_web

    seccion "Reto"
    comprobar "R1: SSH solo se permite desde la LAN $LAN (ni desde cualquier origen ni por IPv6)" ssh_solo_lan
    comprobar "R1: SSH tiene limitación de intentos (LIMIT)" ssh_limit

    seccion "Evidencias"
    evidencia "Configuración de red (netplan)" bash -c 'grep -vE "^\s*#" /etc/netplan/*.yaml'
    evidencia "Direcciones" ip -br addr show up
    evidencia "Resolución de www.$D" getent hosts "www.$D"
    evidencia "Puertos en escucha" bash -c 'ss -tlnp | grep -E "apache2|sshd|State"'
    evidencia "Comprobación de la configuración" apache2ctl configtest
    evidencia "Sitios y servidor por defecto" apache2ctl -S
    evidencia "servername.conf" cat /etc/apache2/conf-available/servername.conf
    evidencia "Fragmentos de configuración activos" ls -l /etc/apache2/conf-enabled/
    evidencia "Cortafuegos" ufw status verbose
    evidencia "Página de inicio" head -n 30 /var/www/html/index.html
    evidencia "Contenido de /var/www/html" ls -lR /var/www/html
    evidencia "ErrorDocument activos (R2)" conf_activa ErrorDocument
    evidencia "ServerTokens y ServerSignature activos (R3)" conf_activa 'Server(Tokens|Signature)'
    evidencia "Últimas peticiones (access.log)" tail -n 15 "$LOGDIR/access.log"
    evidencia "Últimos errores (error.log)" tail -n 10 "$LOGDIR/error.log"
fi

# =============================================================================
if [[ "$MODO" == "cliente" ]]; then
    NOEXISTE="/no-existe-$RANDOM.html"

    seccion "Parte guiada: resolución de nombres"
    comprobar "El router ($ROUTER) resuelve www.$D -> $SRV" igual "$(corto "@$ROUTER" "www.$D")" "$SRV"
    comprobar "El sistema resuelve www.$D -> $SRV" igual "$(resuelve "www.$D")" "$SRV"
    comprobar "El sistema resuelve $D -> $SRV" igual "$(resuelve "$D")" "$SRV"

    seccion "Parte guiada: acceso al servidor web desde la LAN"
    comprobar "http://$SRV/ responde 200" igual "$(codigo "http://$SRV/")" "200"
    comprobar "http://www.$D/ responde 200" igual "$(codigo "http://www.$D/")" "200"
    comprobar "http://$D/ responde 200" igual "$(codigo "http://$D/")" "200"
    comprobar "La página de inicio es la tuya (contiene $D)" contiene "$(cuerpo "http://www.$D/")" "$D"
    comprobar "La página de inicio es HTML (Content-Type: text/html)" contiene "$(cabecera "http://www.$D/" Content-Type)" "text/html"

    seccion "Reto"
    comprobar "R2: una página inexistente devuelve TU página de error con el código 404" error_propio "http://www.$D$NOEXISTE" 404
    comprobar "R2: la página 404 enlaza con la página de inicio (href=\"/\")" contiene "$(cuerpo "http://www.$D$NOEXISTE")" 'href="/"'
    comprobar "R3: la cabecera Server es solo «Apache» (sin versión ni sistema)" igual "$(cabecera "http://www.$D/" Server)" "Apache"
    comprobar "R3: /descargas/ no muestra el listado del directorio (403)" igual "$(codigo "http://www.$D/descargas/")" "403"
    comprobar "R3: las páginas de error no muestran la firma del servidor" bash -c '! curl -s -m 5 "$1" | grep -qiE "Apache/[0-9]|Server at"' _ "http://www.$D/descargas/"

    seccion "Evidencias"
    evidencia "Resolución a través del router" dig "@$ROUTER" "www.$D" +noall +answer
    evidencia "Cabeceras de la página de inicio" curl -sI "http://www.$D/"
    evidencia "Página de inicio" bash -c 'curl -s "$1" | head -n 30' _ "http://www.$D/"
    evidencia "Página inexistente (R2)" bash -c 'curl -si "$1" | head -n 30' _ "http://www.$D$NOEXISTE"
    evidencia "Directorio sin índice (R3)" bash -c 'curl -si "$1" | head -n 20' _ "http://www.$D/descargas/"
fi

# =============================================================================
huella

seccion "Resumen"
echo "Comprobaciones correctas: $OK"
echo "Comprobaciones fallidas:  $FALLOS"
echo
echo "Informe guardado en: $(pwd)/$INFORME"

sellar
