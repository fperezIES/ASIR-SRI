#!/usr/bin/env bash
# =============================================================================
# comprobar-vhosts.sh - Comprobación de la práctica T3.2 (virtual hosts, autenticación y HTTPS)
# Servicios de Red e Internet - 2.º ASIR
#
# Uso:
#   En el servidor web (srv):  sudo bash comprobar-vhosts.sh srv
#   En un cliente de la LAN:   bash comprobar-vhosts.sh cliente
#
# Genera un informe de texto (informe-T3.2-...txt) que se entrega en Aules.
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
for orden in curl openssl; do
    if ! command -v "$orden" >/dev/null 2>&1; then
        echo "Falta la orden $orden. Instálala con: sudo apt install -y $orden"; exit 1
    fi
done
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
pedir_secreto() {   # como pedir, pero sin mostrar lo que se escribe
    local var="$1" texto="$2" valor
    [[ -n "${!var:-}" ]] && return
    read -r -s -p "$texto: " valor; echo
    printf -v "$var" '%s' "$valor"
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
if [[ "$MODO" == "cliente" ]]; then
    pedir ROUTER "IP del router (resolutor Unbound)" "10.0.0.1"
    pedir INTRA_USUARIO "Usuario de la intranet (el que creaste con htpasswd)"
    # La contraseña solo se usa para las pruebas: no se escribe en el informe
    pedir_secreto INTRA_CLAVE "Contraseña de ese usuario (no se muestra ni se guarda)"
fi

D="${APELLIDO}.test"
INTRA="intranet.$D"
TIENDA="tienda.$D"
LOGDIR="/var/log/apache2"
HTPASSWD="/etc/apache2/.htpasswd"

INFORME="informe-T3.2-${MODO}-${APELLIDO}-$(date +%Y%m%d-%H%M).txt"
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
resuelve() { getent hosts "$1" 2>/dev/null | awk '{print $1; exit}'; }
# Peticiones HTTP (-k: se aceptan certificados autofirmados; lo que importa aquí es el servidor)
codigo()   { curl -sk -o /dev/null -m 5 -w '%{http_code}' "$@" 2>/dev/null; }
destino()  { curl -sk -o /dev/null -m 5 -w '%{redirect_url}' "$@" 2>/dev/null; }
cuerpo()   { curl -sk -m 5 "$@" 2>/dev/null; }
# Nombres del certificado que entrega srv para un nombre (SNI)
san()      { openssl s_client -connect "$SRV:443" -servername "$1" </dev/null 2>/dev/null | openssl x509 -noout -ext subjectAltName 2>/dev/null | tr -d ' ' | tail -n +2; }
san_de()   { openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null | tr -d ' ' | tail -n +2; }
# Una lista de SAN (DNS:a,DNS:b) contiene un nombre
en_san()   { [[ ",$1," == *",DNS:$2,"* ]]; }

# --- Comprobaciones del servidor ---------------------------------------------
sitio_activo() { [[ -L "/etc/apache2/sites-enabled/$1" && -e "/etc/apache2/sites-enabled/$1" ]]; }
escucha()      { ss -tln 2>/dev/null | awk '{print $4}' | grep -qE ":$1\$"; }
mod_ssl()      { apache2ctl -M 2>/dev/null | grep -q ssl_module; }
permisos()     { [[ "$(stat -c '%U:%G %a' "$1" 2>/dev/null)" =~ ^($2)$ ]]; }
htpasswd_bcrypt() { grep -qE '^[^:]+:\$2y\$' "$HTPASSWD" 2>/dev/null; }
vhosts()       { apache2ctl -S 2>/dev/null; }
vhost_en()     { vhosts | awk -v p=":$1" -v n="$2" '$0 ~ p" " || $0 ~ "port "substr(p,2)" " {if (index($0, " "n" ")) f=1} END {exit !f}'; }
log_propio()   { ls "$LOGDIR"/ 2>/dev/null | grep -i "$1" | grep -i access | while read -r f; do [[ -s "$LOGDIR/$f" ]] && echo "$f"; done | grep -q .; }
# Ficheros de certificado que usan los sitios activos
certificados() { grep -RhsiE '^[[:space:]]*SSLCertificateFile' /etc/apache2/sites-enabled/ | awk '{print $2}' | sort -u; }
sin_comentarios() { grep -vE '^[[:space:]]*(#|$)' "$@"; }
# Diagnóstico (apartado 7): huellas de los fallos provocados en los registros
diag_permisos() { grep -qs 'AH00035' "$LOGDIR"/*error*.log; }
diag_sintaxis() { journalctl -u apache2 --no-pager 2>/dev/null | grep -q 'AH00526'; }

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

echo "INFORME DE COMPROBACIÓN - T3.2 Apache: virtual hosts, autenticación y HTTPS"
echo "Alumno/a:  $NOMBRE"
echo "Dominio:   $D"
echo "Modo:      $MODO"
echo "Equipo:    $(hostname)"
echo "Fecha:     $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "Usuario:   $(id -un)"
echo "Sistema:   $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
echo "IPv4:      $(ip -4 -br addr 2>/dev/null | awk '$1 != "lo" {printf "%s %s  ", $1, $3}')"
[[ "$MODO" == "cliente" ]] && echo "Intranet:  usuario $INTRA_USUARIO (la contraseña no se guarda)"

# =============================================================================
if [[ "$MODO" == "srv" ]]; then
    seccion "Parte guiada: virtual hosts"
    comprobar "Apache está en marcha" systemctl is-active --quiet apache2
    comprobar "La configuración no tiene errores (apache2ctl configtest)" apache2ctl configtest
    comprobar "Sitio activado: $D.conf" sitio_activo "$D.conf"
    comprobar "Sitio activado: $INTRA.conf" sitio_activo "$INTRA.conf"
    comprobar "Página de $D en /var/www/$D/public_html (contiene $D)" grep -qF "$D" "/var/www/$D/public_html/index.html"
    comprobar "Página de la intranet en /var/www/$INTRA/public_html (contiene $INTRA)" grep -qF "$INTRA" "/var/www/$INTRA/public_html/index.html"

    seccion "Parte guiada: autenticación"
    comprobar "Existe el fichero de usuarios $HTPASSWD" test -s "$HTPASSWD"
    comprobar "El fichero de usuarios es de root:www-data con permisos 640" permisos "$HTPASSWD" 'root:www-data 640'
    comprobar "Las contraseñas se guardan con bcrypt (htpasswd -B)" htpasswd_bcrypt

    seccion "Parte guiada: HTTPS"
    comprobar "El módulo ssl está cargado" mod_ssl
    comprobar "Apache escucha en el puerto 443" escucha 443
    comprobar "Sitio activado: $D-ssl.conf" sitio_activo "$D-ssl.conf"
    comprobar "El certificado /etc/ssl/certs/$D.crt incluye $D en el SAN" en_san "$(san_de "/etc/ssl/certs/$D.crt")" "$D"
    comprobar "El certificado /etc/ssl/certs/$D.crt incluye www.$D en el SAN" en_san "$(san_de "/etc/ssl/certs/$D.crt")" "www.$D"
    comprobar "La clave privada es de root y solo la lee root (600) o el grupo ssl-cert (640)" permisos "/etc/ssl/private/$D.key" 'root:root 600|root:ssl-cert 640'

    seccion "Parte guiada: diagnóstico con los registros"
    comprobar "El registro de errores recoge el acceso denegado por permisos (AH00035)" diag_permisos
    comprobar "El registro del servicio recoge el error de sintaxis al reiniciar (AH00526)" diag_sintaxis

    seccion "Reto"
    comprobar "R1: Apache tiene un virtual host para $TIENDA en el puerto 80" vhost_en 80 "$TIENDA"
    comprobar "R1: $TIENDA tiene su propio registro de acceso, con peticiones" log_propio "$TIENDA"
    comprobar "R2: Apache tiene un virtual host para $INTRA en el puerto 443" vhost_en 443 "$INTRA"

    seccion "Evidencias"
    evidencia "Virtual hosts" apache2ctl -S
    evidencia "Sitios activados" ls -l /etc/apache2/sites-enabled/
    for f in /etc/apache2/sites-enabled/*.conf; do
        evidencia "Configuración de $(basename "$f") (sin comentarios)" sin_comentarios "$f"
    done
    evidencia "Contenido de /var/www" ls -l /var/www/
    for c in $(certificados); do
        evidencia "Certificado $c" openssl x509 -in "$c" -noout -subject -issuer -dates -ext subjectAltName
    done
    evidencia "Clave privada" ls -l "/etc/ssl/private/$D.key"
    evidencia "Fichero de usuarios (usuario y comienzo del hash)" awk -F: '{print $1 ": " substr($2, 1, 7) "..."}' "$HTPASSWD"
    evidencia "Permisos del fichero de usuarios" ls -l "$HTPASSWD"
    evidencia "Cortafuegos" ufw status
    evidencia "Registros de acceso" bash -c "ls -l $LOGDIR/ | grep -i access"
    evidencia "Últimas peticiones a la intranet" bash -c "tail -n 8 $LOGDIR/*intranet*access*.log"
    evidencia "Errores registrados por los sitios (códigos AH)" bash -c "grep -h ' AH0' $LOGDIR/*error*.log | tail -n 15"
    evidencia "Errores de arranque del servicio" bash -c "journalctl -u apache2 --no-pager | grep -E 'AH00526|Failed to start' | tail -n 6"
fi

# =============================================================================
if [[ "$MODO" == "cliente" ]]; then
    CRED=(-u "$INTRA_USUARIO:$INTRA_CLAVE")
    # --location-trusted: curl reenvía las credenciales si la intranet redirige a HTTPS (reto R2)

    seccion "Parte guiada: nombres"
    comprobar "El sistema resuelve $D -> $SRV" igual "$(resuelve "$D")" "$SRV"
    comprobar "El sistema resuelve www.$D -> $SRV" igual "$(resuelve "www.$D")" "$SRV"
    comprobar "El sistema resuelve $INTRA -> $SRV (alias de la práctica de BIND)" igual "$(resuelve "$INTRA")" "$SRV"

    seccion "Parte guiada: HTTPS en $D"
    comprobar "http://$D/ redirige (301) a https://$D/" igual "$(codigo "http://$D/") $(destino "http://$D/")" "301 https://$D/"
    comprobar "http://www.$D/ redirige (301) a HTTPS" bash -c '[[ "$1" == 301\ https://* ]]' _ "$(codigo "http://www.$D/") $(destino "http://www.$D/")"
    comprobar "https://$D/ responde 200 con su página (contiene $D)" bash -c '[[ "$1" == 200 && "$2" == *"$3"* && "$2" != *"$4"* ]]' _ "$(codigo "https://$D/")" "$(cuerpo "https://$D/")" "$D" "$INTRA"
    comprobar "https://www.$D/ responde 200" igual "$(codigo "https://www.$D/")" "200"
    comprobar "El certificado de $D incluye $D y www.$D (SAN)" bash -c 'en() { [[ ",$1," == *",DNS:$2,"* ]]; }; en "$1" "$2" && en "$1" "www.$2"' _ "$(san "$D")" "$D"

    seccion "Parte guiada: intranet con autenticación"
    comprobar "Sin credenciales, la intranet pide autenticación (401)" igual "$(codigo -L "http://$INTRA/")" "401"
    comprobar "La intranet usa autenticación básica (WWW-Authenticate: Basic)" bash -c 'curl -skIL -m 5 "$1" | grep -qi "^WWW-Authenticate: Basic"' _ "http://$INTRA/"
    comprobar "Con una contraseña incorrecta, 401" igual "$(codigo -L --location-trusted -u "$INTRA_USUARIO:clave-incorrecta-$RANDOM" "http://$INTRA/")" "401"
    comprobar "Con el usuario $INTRA_USUARIO, 200 y la página de la intranet" bash -c '[[ "$1" == 200 && "$2" == *"$3"* ]]' _ "$(codigo -L --location-trusted "${CRED[@]}" "http://$INTRA/")" "$(cuerpo -L --location-trusted "${CRED[@]}" "http://$INTRA/")" "$INTRA"

    seccion "Reto"
    comprobar "R1: el router ($ROUTER) resuelve $TIENDA -> $SRV" bash -c 'dig +tries=1 +time=3 +short "@$1" "$2" | grep -qxF "$3"' _ "$ROUTER" "$TIENDA" "$SRV"
    comprobar "R1: $TIENDA muestra su propia página (contiene $TIENDA)" bash -c '[[ "$1" == 200 && "$2" == *"$3"* ]]' _ "$(codigo -L "http://$TIENDA/")" "$(cuerpo -L "http://$TIENDA/")" "$TIENDA"
    comprobar "R2: http://$INTRA/ redirige (301) a https://$INTRA/" igual "$(codigo "http://$INTRA/") $(destino "http://$INTRA/")" "301 https://$INTRA/"
    comprobar "R2: el certificado que entrega srv para $INTRA incluye ese nombre (SNI)" en_san "$(san "$INTRA")" "$INTRA"
    comprobar "R2: https://$INTRA/ pide autenticación (401) y la acepta (200)" igual "$(codigo "https://$INTRA/") $(codigo "${CRED[@]}" "https://$INTRA/")" "401 200"
    comprobar "R3: por IP (http://$SRV/) responde el sitio por defecto («Sitio no configurado»)" contiene "$(cuerpo "http://$SRV/")" "Sitio no configurado"
    comprobar "R3: un nombre desconocido (Host: otro.$D) también va al sitio por defecto" contiene "$(cuerpo -H "Host: otro.$D" "http://$SRV/")" "Sitio no configurado"

    seccion "Evidencias"
    evidencia "Resolución a través del router" bash -c "for n in $D www.$D $INTRA $TIENDA; do dig @$ROUTER \$n +noall +answer; done"
    evidencia "http://$D/" curl -sI "http://$D/"
    evidencia "https://$D/ (cabeceras)" curl -skI "https://$D/"
    evidencia "Certificado para $D" bash -c "openssl s_client -connect $SRV:443 -servername $D </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer -dates -ext subjectAltName"
    evidencia "Certificado para $INTRA" bash -c "openssl s_client -connect $SRV:443 -servername $INTRA </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer -dates -ext subjectAltName"
    evidencia "http://$INTRA/" curl -sI "http://$INTRA/"
    evidencia "https://$INTRA/ sin credenciales" curl -skI "https://$INTRA/"
    evidencia "http://$TIENDA/" bash -c 'curl -skL "$1" | head -n 15' _ "http://$TIENDA/"
    evidencia "Por IP (sitio por defecto)" bash -c 'curl -si "$1" | head -n 15' _ "http://$SRV/"
fi

# =============================================================================
huella

seccion "Resumen"
echo "Comprobaciones correctas: $OK"
echo "Comprobaciones fallidas:  $FALLOS"
echo
echo "Informe guardado en: $(pwd)/$INFORME"

sellar
