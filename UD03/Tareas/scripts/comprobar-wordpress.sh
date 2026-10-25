#!/usr/bin/env bash
# =============================================================================
# comprobar-wordpress.sh - Comprobación de la práctica T3.3 (WordPress con proxy caché Nginx)
# Servicios de Red e Internet - 2.º ASIR
#
# Uso:
#   En el servidor de WordPress (wp):  sudo bash comprobar-wordpress.sh wp
#   En un cliente de la LAN:           bash comprobar-wordpress.sh cliente
#
# Genera un informe de texto (informe-T3.3-...txt) que se entrega en Aules.
# El script NO cambia nada en el sistema: solo consulta y comprueba.
# Se puede ejecutar tantas veces como se quiera; entrega el último informe.
# =============================================================================

set -u
export LC_ALL=C

MODO="${1:-}"
if [[ "$MODO" != "wp" && "$MODO" != "cliente" ]]; then
    echo "Uso: sudo bash $0 wp | bash $0 cliente"
    exit 1
fi
if [[ "$MODO" == "wp" && $EUID -ne 0 ]]; then
    echo "En el modo wp hay que ejecutar el script con sudo."; exit 1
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
pedir WP       "IP de wp (servidor de WordPress)" "10.0.0.30"
[[ "$MODO" == "cliente" ]] && pedir ROUTER "IP del router (resolutor Unbound)" "10.0.0.1"

D="${APELLIDO}.test"
BLOG="blog.$D"
RAIZ="/var/www/$BLOG"

INFORME="informe-T3.3-${MODO}-${APELLIDO}-$(date +%Y%m%d-%H%M).txt"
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
corto()    { dig +tries=1 +time=3 +short "$@" 2>/dev/null | tail -n 1; }
# Peticiones HTTP. -k: no se verifica el certificado (salvo en las comprobaciones de la CA)
codigo()   { curl -sk -o /dev/null -m 10 -w '%{http_code}' "$@" 2>/dev/null; }
destino()  { curl -sk -o /dev/null -m 10 -w '%{redirect_url}' "$@" 2>/dev/null; }
cuerpo()   { curl -sk -m 10 "$@" 2>/dev/null; }
cabecera() { local h="$1"; shift; curl -skI -m 10 "$@" 2>/dev/null | tr -d '\r' | awk -F': ' -v h="$h" 'tolower($1) == tolower(h) {v = $2} END {print v}'; }
# Estado de la caché de Nginx (X-Proxy-Cache) en la segunda de dos peticiones seguidas
segunda()  { curl -sk -o /dev/null -m 10 "$@" 2>/dev/null; cabecera X-Proxy-Cache "$@"; }
# URL del blog: HTTPS si ya responde (reto R1), si no HTTP
url_blog() { if [[ "$(codigo "https://$BLOG/")" =~ ^(200|301|302)$ ]]; then echo "https://$BLOG"; else echo "http://$BLOG"; fi; }
# Datos del certificado que entrega un servidor para un nombre (SNI)
cert()     { openssl s_client -connect "$1:443" -servername "$1" </dev/null 2>/dev/null | openssl x509 -noout "${@:2}" 2>/dev/null; }
cert_ca()  { local s i; s="$(cert "$1" -subject | sed 's/^subject=//')"; i="$(cert "$1" -issuer | sed 's/^issuer=//')"; [[ -n "$i" && "$s" != "$i" ]]; }
mismo_emisor() { local a b; a="$(cert "$1" -issuer)"; b="$(cert "$2" -issuer)"; [[ -n "$a" && "$a" == "$b" ]]; }
en_san()   { [[ ",$(cert "$1" -ext subjectAltName | tail -n +2 | tr -d ' ')," == *",DNS:$2,"* ]]; }

# --- Comprobaciones del servidor ---------------------------------------------
servicio() {   # servicio NOMBRE PROCESO
    systemctl is-active --quiet "$1" 2>/dev/null || pgrep -x "$2" >/dev/null
}
tiene_ip()        { ip -4 -br addr 2>/dev/null | grep -qE "[[:space:]]$WP/"; }
escuchas()        { ss -tlnp 2>/dev/null; }
apache_solo_local() {
    local a; a="$(escuchas | grep '"apache2"' | awk '{print $4}')"
    [[ -n "$a" ]] && grep -qx '127.0.0.1:8080' <<<"$a" && ! grep -qvx '127.0.0.1:8080' <<<"$a"
}
nginx_en()        { escuchas | grep '"nginx"' | awk '{print $4}' | grep -qE ":$1\$"; }
wp_config()       { [[ -f "$RAIZ/wp-config.php" ]]; }
# Los permisos de "otros" (última cifra) deben ser 0
wp_config_privado() { [[ -f "$RAIZ/wp-config.php" && "$(stat -c '%a' "$RAIZ/wp-config.php")" == *0 ]]; }
prefijo()         { sed -nE "s/^[[:space:]]*\\\$table_prefix[[:space:]]*=[[:space:]]*'([^']*)'.*/\1/p" "$RAIZ/wp-config.php" 2>/dev/null | head -n 1; }
bd()              { sed -nE "s/.*define\([[:space:]]*'DB_NAME',[[:space:]]*'([^']*)'.*/\1/p" "$RAIZ/wp-config.php" 2>/dev/null | head -n 1; }
wp_instalado()    { [[ -n "$(mysql -N -e "SELECT option_value FROM \`$(bd)\`.\`$(prefijo)options\` WHERE option_name='siteurl'" 2>/dev/null)" ]]; }
opcion()          { mysql -N -e "SELECT option_value FROM \`$(bd)\`.\`$(prefijo)options\` WHERE option_name='$1'" 2>/dev/null; }
ruta_cache()      { nginx -T 2>/dev/null | awk '$1 == "proxy_cache_path" {print $2; exit}'; }
cache_llena()     { local r; r="$(ruta_cache)"; [[ -n "$r" && -n "$(find "$r" -type f 2>/dev/null | head -n 1)" ]]; }
ufw_web()         { local s; s="$(ufw status 2>/dev/null)"; grep -q '^Status: active' <<<"$s" && grep -qE '^(80|80/tcp|80,443/tcp|Nginx Full|Apache Full)[[:space:]].*ALLOW' <<<"$s"; }
cert_nginx()      { nginx -T 2>/dev/null | awk '$1 == "ssl_certificate" {gsub(";", "", $2); print $2; exit}'; }
cert_nginx_ca()   { local c s i; c="$(cert_nginx)"; [[ -f "$c" ]] || return 1; s="$(openssl x509 -in "$c" -noout -subject)"; i="$(openssl x509 -in "$c" -noout -issuer)"; [[ "${s#subject=}" != "${i#issuer=}" ]]; }
estado_local()    { curl -s -m 5 -H "Host: $BLOG" "http://127.0.0.1:8080/server-status?auto" 2>/dev/null | grep -q '^ServerMPM'; }
sin_comentarios() { grep -vE '^[[:space:]]*(#|$)' "$@"; }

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

echo "INFORME DE COMPROBACIÓN - T3.3 WordPress con proxy caché (Nginx + Apache)"
echo "Alumno/a:  $NOMBRE"
echo "Dominio:   $D"
echo "Modo:      $MODO"
echo "Equipo:    $(hostname)"
echo "Fecha:     $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "Usuario:   $(id -un)"
echo "Sistema:   $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
echo "IPv4:      $(ip -4 -br addr 2>/dev/null | awk '$1 != "lo" {printf "%s %s  ", $1, $3}')"

# =============================================================================
if [[ "$MODO" == "wp" ]]; then
    seccion "Parte guiada: la máquina en el laboratorio"
    comprobar "La máquina tiene la IP fija $WP" tiene_ip
    comprobar "El nombre de la máquina es wp-$APELLIDO" igual "$(hostname)" "wp-$APELLIDO"
    comprobar "El sistema resuelve $BLOG -> $WP (DNS del laboratorio)" igual "$(resuelve "$BLOG")" "$WP"
    comprobar "ufw está activo y permite la web" ufw_web

    seccion "Parte guiada: aplicación (Apache + PHP-FPM + MariaDB)"
    comprobar "MariaDB está en marcha" servicio mariadb mariadbd
    comprobar "PHP-FPM está en marcha" pgrep -f "php-fpm: master"
    comprobar "Apache está en marcha" servicio apache2 apache2
    comprobar "La configuración de Apache no tiene errores" apache2ctl configtest
    comprobar "WordPress está en $RAIZ (wp-config.php)" wp_config
    comprobar "wp-config.php (con la contraseña de la base de datos) no lo pueden leer otros usuarios" wp_config_privado
    comprobar "WordPress está instalado en la base de datos" wp_instalado
    comprobar "El título del sitio contiene $D" contiene "$(opcion blogname)" "$D"

    seccion "Parte guiada: proxy caché (Nginx)"
    comprobar "Nginx está en marcha" servicio nginx nginx
    comprobar "La configuración de Nginx no tiene errores (nginx -t)" nginx -t
    comprobar "Nginx escucha en el puerto 80" nginx_en 80
    comprobar "Apache escucha solo en 127.0.0.1:8080" apache_solo_local
    comprobar "Nginx tiene una caché (proxy_cache_path) con contenido" cache_llena

    seccion "Reto"
    comprobar "R1: Nginx escucha en el puerto 443" nginx_en 443
    comprobar "R1: el certificado de Nginx lo firma una CA (no es autofirmado)" cert_nginx_ca
    comprobar "R1: WordPress tiene su dirección en HTTPS (siteurl y home)" bash -c '[[ "$1" == https://* && "$2" == https://* ]]' _ "$(opcion siteurl)" "$(opcion home)"
    comprobar "R3: el estado de Apache (server-status) sigue disponible en la propia máquina" estado_local

    seccion "Evidencias"
    evidencia "Puertos en escucha" bash -c 'ss -tlnp | grep -E "nginx|apache2|mariadbd|State"'
    evidencia "Puertos de Apache" grep -E "^[[:space:]]*Listen" /etc/apache2/ports.conf
    evidencia "Virtual hosts de Apache" apache2ctl -S
    for f in /etc/apache2/sites-enabled/*.conf; do
        evidencia "Apache: $(basename "$f") (sin comentarios)" sin_comentarios "$f"
    done
    for f in /etc/nginx/sites-enabled/*; do
        evidencia "Nginx: $(basename "$f") (sin comentarios)" sin_comentarios "$f"
    done
    evidencia "Base de datos de WordPress" bash -c "grep -E \"DB_(NAME|USER|HOST)|table_prefix\" $RAIZ/wp-config.php; ls -l $RAIZ/wp-config.php"
    evidencia "Dirección de WordPress" bash -c "echo \"siteurl: \$1\"; echo \"home:    \$2\"" _ "$(opcion siteurl)" "$(opcion home)"
    evidencia "Contenido de la caché de Nginx" bash -c "find \"\$1\" -type f | wc -l; du -sh \"\$1\"" _ "$(ruta_cache)"
    c="$(cert_nginx)"
    [[ -n "$c" ]] && evidencia "Certificado de Nginx ($c)" openssl x509 -in "$c" -noout -subject -issuer -dates -ext subjectAltName
    evidencia "Estado de Apache (local)" bash -c "curl -s -H 'Host: $BLOG' 'http://127.0.0.1:8080/server-status?auto' | grep -E '^(ServerMPM|Total Accesses|BusyWorkers|IdleWorkers)'"
    evidencia "Cortafuegos" ufw status
    evidencia "Últimas peticiones a Apache" bash -c "tail -n 6 /var/log/apache2/${BLOG}_access.log"
    evidencia "Últimas peticiones a Nginx" bash -c "tail -n 6 /var/log/nginx/${BLOG}_access.log"
fi

# =============================================================================
if [[ "$MODO" == "cliente" ]]; then
    U="$(url_blog)"

    seccion "Parte guiada: nombres"
    comprobar "El router ($ROUTER) resuelve $BLOG -> $WP" igual "$(corto "@$ROUTER" "$BLOG")" "$WP"
    comprobar "La IP $WP tiene su nombre inverso: $BLOG" igual "$(corto "@$ROUTER" -x "$WP")" "$BLOG."

    seccion "Parte guiada: WordPress detrás del proxy caché"
    comprobar "El blog responde 200 ($U/)" igual "$(codigo -L "$U/")" "200"
    comprobar "Es WordPress y su título contiene $D" bash -c '[[ "$1" == *"WordPress"* && "$1" == *"$2"* ]]' _ "$(cuerpo -L "$U/")" "$D"
    comprobar "Responde Nginx (cabecera Server)" contiene "$(cabecera Server -L "$U/")" "nginx"
    comprobar "La segunda petición a la portada sale de la caché (X-Proxy-Cache: HIT)" igual "$(segunda -L "$U/")" "HIT"
    comprobar "Apache no es accesible desde la red (puerto 8080)" bash -c '! curl -s -m 5 -o /dev/null "http://$1:8080/"' _ "$WP"

    seccion "Reto"
    comprobar "R1: http://$BLOG/ redirige (301) a https://$BLOG/" igual "$(codigo "http://$BLOG/") $(destino "http://$BLOG/")" "301 https://$BLOG/"
    comprobar "R1: https://$BLOG/ es de confianza para este equipo (curl sin -k)" bash -c 'curl -s -o /dev/null -m 10 "$1"' _ "https://$BLOG/"
    comprobar "R1: https://www.$D/ también es de confianza (curl sin -k)" bash -c 'curl -s -o /dev/null -m 10 "$1"' _ "https://www.$D/"
    comprobar "R1: los dos certificados los firma la misma CA, no son autofirmados" bash -c "$(declare -f cert cert_ca mismo_emisor); cert_ca \"\$1\" && cert_ca \"\$2\" && mismo_emisor \"\$1\" \"\$2\"" _ "$BLOG" "www.$D"
    comprobar "R1: el certificado del blog incluye $BLOG (SAN)" en_san "$BLOG" "$BLOG"
    comprobar "R1: la página de acceso (/wp-login.php) carga sin bucle de redirecciones" igual "$(curl -s -o /dev/null -m 10 -L --max-redirs 5 -w '%{http_code}' "https://$BLOG/wp-login.php" 2>/dev/null)" "200"
    comprobar "R1: los enlaces de WordPress usan https://$BLOG" bash -c '[[ "$1" == *"https://$2"* && "$1" != *"http://$2/"* ]]' _ "$(cuerpo "https://$BLOG/")" "$BLOG"
    comprobar "R2: con la sesión iniciada (cookie wordpress_logged_in) no se usa la caché" bash -c '[[ "$1" != HIT && "$1" != "" ]]' _ "$(segunda -b "wordpress_logged_in_comprobar=1" "$U/")"
    comprobar "R2: quien ha comentado (cookie comment_author) tampoco recibe páginas de la caché" bash -c '[[ "$1" != HIT && "$1" != "" ]]' _ "$(segunda -b "comment_author_comprobar=Ana" "$U/")"
    comprobar "R2: los visitantes anónimos siguen recibiendo la portada de la caché (HIT)" igual "$(segunda "$U/")" "HIT"
    comprobar "R3: /estado-nginx muestra el estado de Nginx a la LAN" bash -c '[[ "$1" == *"Active connections"* ]]' _ "$(cuerpo "$U/estado-nginx")"
    comprobar "R3: /server-status de Apache no se ve a través del proxy" bash -c '[[ "$1" != 200 && "$2" != *"Apache Server Status"* ]]' _ "$(codigo "$U/server-status")" "$(cuerpo "$U/server-status")"

    seccion "Evidencias"
    evidencia "Resolución a través del router" bash -c "dig @$ROUTER $BLOG +noall +answer; dig @$ROUTER -x $WP +noall +answer"
    evidencia "Cabeceras de la portada (dos peticiones)" bash -c 'curl -skI "$1" | tr -d "\r" | grep -iE "^(HTTP|server|x-proxy-cache|location|cache-control)"; curl -skI "$1" | tr -d "\r" | grep -iE "^(HTTP|x-proxy-cache)"' _ "$U/"
    evidencia "http://$BLOG/" bash -c 'curl -sI "$1" | tr -d "\r" | grep -iE "^(HTTP|location)"' _ "http://$BLOG/"
    evidencia "Certificado del blog" bash -c "openssl s_client -connect $BLOG:443 -servername $BLOG </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer -dates -ext subjectAltName"
    evidencia "Certificado de www.$D" bash -c "openssl s_client -connect www.$D:443 -servername www.$D </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer"
    evidencia "Verificación con el almacén del sistema" bash -c "curl -sS -o /dev/null -w '%{http_code} (verificación SSL: %{ssl_verify_result})\n' https://$BLOG/"
    evidencia "Con la cookie de sesión (dos peticiones)" bash -c 'for i in 1 2; do curl -skI -b wordpress_logged_in_comprobar=1 "$1" | tr -d "\r" | grep -i "^x-proxy-cache"; done' _ "$U/"
    evidencia "Estado de Nginx" bash -c 'curl -sk "$1"' _ "$U/estado-nginx"
    evidencia "/server-status a través del proxy" bash -c 'curl -skI "$1" | head -n 1' _ "$U/server-status"
fi

# =============================================================================
huella

seccion "Resumen"
echo "Comprobaciones correctas: $OK"
echo "Comprobaciones fallidas:  $FALLOS"
echo
echo "Informe guardado en: $(pwd)/$INFORME"

sellar
