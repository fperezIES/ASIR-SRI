#!/usr/bin/env bash
# =============================================================================
# comprobar-webdav.sh - Comprobación de la práctica T4.3 (WebDAV con Apache)
# Servicios de Red e Internet - 2.º ASIR
#
# Uso:
#   En el servidor (srv):     sudo bash comprobar-webdav.sh srv
#   En un cliente de la LAN:  bash comprobar-webdav.sh cliente
#
# Genera un informe de texto (informe-T4.3-...txt) que se entrega en Aules.
# El script NO cambia nada en los equipos: solo consulta y comprueba. En el modo
# cliente, para probar la escritura, sube un fichero de prueba al WebDAV y lo borra.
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
APELLIDO="${APELLIDO,,}"
until [[ "$APELLIDO" =~ ^[a-z0-9-]+$ ]]; do
    echo "«$APELLIDO» no vale: escribe solo el apellido del dominio, sin espacios ni tildes (p. ej. garcia)."
    read -r -p "Tu apellido en el dominio: " APELLIDO || exit 1
    APELLIDO="${APELLIDO,,}"
done
pedir SRV         "IP de srv (servidor web)" "10.0.0.25"
pedir DAV_USUARIO "Usuario del WebDAV (el que creaste con htpasswd)" "profesor"
if [[ "$MODO" == "cliente" ]]; then
    pedir ROUTER "IP del router (resolutor Unbound)" "10.0.0.1"
    # La contraseña solo se usa para las pruebas: no se escribe en el informe
    pedir_secreto DAV_CLAVE "Contraseña de $DAV_USUARIO (no se muestra ni se guarda)"
    OCULTAR="$DAV_CLAVE"
fi

D="${APELLIDO}.test"
DAV="dav.$D"
URL="https://$DAV"
RAIZ="/var/www/$DAV"
SITIO="/etc/apache2/sites-available/$DAV.conf"
LOGDIR="/var/log/apache2"
ACCESO="$LOGDIR/${DAV}_access.log"
ERRORES="$LOGDIR/${DAV}_error.log"

INFORME="informe-T4.3-${MODO}-${APELLIDO}-$(date +%Y%m%d-%H%M).txt"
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
# Comprobación de la ampliación (optativa): si no se cumple, no cuenta como fallo
AMPL_OK=0
AMPL_TOTAL=0
ampliacion() {
    local desc="$1"; shift
    AMPL_TOTAL=$((AMPL_TOTAL + 1))
    if "$@" >/dev/null 2>&1; then
        printf '[ OK  ] %s\n' "$desc"; AMPL_OK=$((AMPL_OK + 1))
    else
        printf '[  -  ] %s\n' "$desc"
    fi
}
evidencia() {
    local titulo="$1" orden; shift
    orden="$*"
    # La contraseña (si la hay) no se escribe en el informe
    [[ -n "${OCULTAR:-}" ]] && orden="${orden//"$OCULTAR"/********}"
    printf '\n--- %s ---\n$ %s\n' "$titulo" "$orden"
    "$@" 2>&1 | head -n 80
}

igual()    { [[ "$1" == "$2" ]]; }
contiene() { [[ "$1" == *"$2"* ]]; }
resuelve() { getent hosts "$1" 2>/dev/null | awk '{print $1; exit}'; }
san_de()   { openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null | tr -d ' ' | tail -n +2; }
en_san()   { [[ ",$1," == *",DNS:$2,"* ]]; }

# --- Comprobaciones del servidor ---------------------------------------------
sin_comentarios() { grep -vE '^[[:space:]]*(#|$)' "$@"; }
directiva() { sin_comentarios "$SITIO" 2>/dev/null | awk -v d="$1" 'tolower($1) == tolower(d) {sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+/, ""); print; exit}'; }
modulo()    { apache2ctl -M 2>/dev/null | grep -q "^ $1_module"; }
vhost_en()  { apache2ctl -S 2>/dev/null | grep -E "port $1 namevhost $2 |^\*:$1 +$2 " | grep -q .; }
permisos()  { [[ "$(stat -c '%U:%G %a' "$1" 2>/dev/null)" =~ ^($2)$ ]]; }
sin_otros() { ! find "$1" -maxdepth 0 -perm /007 | grep -q .; }
firmado_por_ca() {
    local s i
    s="$(openssl x509 -in "$1" -noout -subject 2>/dev/null | sed 's/^subject=//')"
    i="$(openssl x509 -in "$1" -noout -issuer 2>/dev/null | sed 's/^issuer=//')"
    [[ -n "$i" && "$s" != "$i" ]]
}
# Una petición con ese método y algún código de ese tipo en el registro de acceso
en_acceso() { awk -v m="\"$1" -v c="$2" '$6 == m && $9 ~ "^"c' "$ACCESO" 2>/dev/null | grep -q .; }
limite_subida() { sin_comentarios "$1" | awk 'tolower($1) == "limitrequestbody" && $2 > 0 && $2 <= 10485760 {ok = 1} END {exit !ok}'; }
agente()    { grep -qi "$1" "$ACCESO" 2>/dev/null; }

# --- Comprobaciones del cliente ----------------------------------------------
codigo()   { curl -s -o /dev/null -m 15 -w '%{http_code}' "$@" 2>/dev/null; }
destino()  { curl -s -o /dev/null -m 15 -w '%{redirect_url}' "$@" 2>/dev/null; }
cuerpo()   { curl -s -m 15 "$@" 2>/dev/null; }
cabeceras() { curl -s -m 15 -o /dev/null -D - "$@" 2>/dev/null; }
san()      { openssl s_client -connect "$SRV:443" -servername "$1" </dev/null 2>/dev/null | openssl x509 -noout -ext subjectAltName 2>/dev/null | tr -d ' ' | tail -n +2; }
remoto_rclone() { rclone listremotes --long 2>/dev/null | awk '$2 == "webdav" {sub(/:$/, "", $1); print $1}' | while read -r r; do rclone config show "$r" 2>/dev/null | grep -q "url = .*$DAV" && echo "$r"; done | head -n 1; }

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

echo "INFORME DE COMPROBACIÓN - T4.3 WebDAV con Apache"
echo "Alumno/a:  $NOMBRE"
echo "Dominio:   $D"
echo "Modo:      $MODO"
echo "Equipo:    $(hostname)"
echo "Fecha:     $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "Usuario:   $(id -un)"
echo "Sistema:   $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
echo "IPv4:      $(ip -4 -br addr 2>/dev/null | awk '$1 != "lo" {printf "%s %s  ", $1, $3}')"
echo "WebDAV:    usuario $DAV_USUARIO (la contraseña no se guarda)"

# =============================================================================
if [[ "$MODO" == "srv" ]]; then
    CERT="$(directiva SSLCertificateFile)"
    USUARIOS="$(directiva AuthUserFile)"

    seccion "Parte guiada: Apache y el sitio WebDAV"
    comprobar "Apache está en marcha" systemctl is-active --quiet apache2
    comprobar "La configuración no tiene errores (apache2ctl configtest)" apache2ctl configtest
    comprobar "Módulo dav cargado" modulo dav
    comprobar "Módulo dav_fs cargado" modulo dav_fs
    comprobar "Sitio activado: $DAV.conf" test -e "/etc/apache2/sites-enabled/$DAV.conf"
    comprobar "Apache tiene un virtual host para $DAV en el puerto 443" vhost_en 443 "$DAV"
    comprobar "WebDAV activado en el sitio (Dav On)" bash -c 'grep -qiE "^[[:space:]]*Dav[[:space:]]+On" "$1"' _ "$SITIO"
    comprobar "El certificado ($CERT) incluye $DAV en el SAN" en_san "$(san_de "$CERT")" "$DAV"
    comprobar "El certificado está firmado por tu CA (no es autofirmado)" firmado_por_ca "$CERT"
    comprobar "$RAIZ es de www-data (Apache puede escribir)" permisos "$RAIZ" 'www-data:[a-z-]+ [0-7]+'
    comprobar "$RAIZ no es accesible para otros usuarios del sistema" sin_otros "$RAIZ"
    comprobar "$RAIZ/LEEME.txt lleva tu apellido" grep -qiF "$APELLIDO" "$RAIZ/LEEME.txt"

    seccion "Parte guiada: autenticación"
    comprobar "Autenticación básica (AuthType Basic)" igual "$(directiva AuthType)" "Basic"
    comprobar "Fichero de usuarios ($USUARIOS) fuera de la carpeta publicada" bash -c '[[ -n "$1" && "$1" != "$2"/* ]]' _ "$USUARIOS" "$RAIZ"
    comprobar "El fichero de usuarios es de root:www-data con permisos 640" permisos "$USUARIOS" 'root:www-data 640'
    comprobar "Las contraseñas se guardan con bcrypt (htpasswd -B)" grep -qE '^[^:]+:\$2y\$' "$USUARIOS"
    comprobar "$DAV_USUARIO existe en el fichero de usuarios" grep -q "^$DAV_USUARIO:" "$USUARIOS"

    seccion "Parte guiada: clientes y métodos WebDAV (registro de acceso)"
    comprobar "PROPFIND (listar) con respuesta 207" en_acceso PROPFIND 207
    comprobar "PUT (subir) con respuesta 201" en_acceso PUT 201
    comprobar "MKCOL (crear carpeta) con respuesta 201" en_acceso MKCOL 201
    comprobar "MOVE o COPY con respuesta 201" bash -c 'awk '"'"'($6 == "\"MOVE" || $6 == "\"COPY") && $9 == 201'"'"' "$1" | grep -q .' _ "$ACCESO"
    comprobar "LOCK (bloquear) con respuesta 200" en_acceso LOCK 200
    comprobar "Se ha usado cadaver" agente cadaver
    comprobar "Se ha usado el navegador o el explorador de ficheros" bash -c 'grep -qiE "Mozilla|gvfs|Microsoft-WebDAV|WebDAVFS|davfs" "$1"' _ "$ACCESO"

    seccion "Parte guiada: diagnóstico"
    comprobar "El registro de errores recoge una escritura sin permiso ((13)Permission denied)" bash -c 'grep -q "dav:error.*(13)Permission denied" "$1"' _ "$ERRORES"
    comprobar "El registro de acceso recoge un 405 (WebDAV desactivado)" bash -c 'awk '"'"'$9 == 405'"'"' "$1" | grep -q .' _ "$ACCESO"
    comprobar "El registro de acceso recoge un 423 (fichero bloqueado)" bash -c 'awk '"'"'$9 == 423'"'"' "$1" | grep -q .' _ "$ACCESO"

    seccion "Ampliación (optativa)"
    ampliacion "A1: existe la carpeta pública $RAIZ/publico con algún fichero" bash -c 'find "$1/publico" -type f | grep -q .' _ "$RAIZ"
    ampliacion "A2: límite de tamaño de las subidas (LimitRequestBody, como mucho 10 MB)" limite_subida "$SITIO"
    ampliacion "A2: el registro de acceso recoge una subida rechazada (413)" bash -c 'awk '"'"'$9 == 413'"'"' "$1" | grep -q .' _ "$ACCESO"
    ampliacion "A3: rclone ha accedido al WebDAV" agente rclone

    seccion "Evidencias"
    evidencia "Módulos" bash -c "apache2ctl -M 2>/dev/null | grep -E 'dav|ssl|auth_basic'"
    evidencia "Virtual hosts" bash -c "apache2ctl -S 2>/dev/null | grep -iE 'dav|port 443|default server'"
    evidencia "Configuración de $DAV.conf (sin comentarios)" sin_comentarios "$SITIO"
    evidencia "Contenido publicado" ls -laR "$RAIZ"
    evidencia "Certificado" openssl x509 -in "$CERT" -noout -subject -issuer -dates -ext subjectAltName
    evidencia "Fichero de usuarios (usuario y comienzo del hash)" awk -F: '{print $1 ": " substr($2, 1, 7) "..."}' "$USUARIOS"
    evidencia "Permisos del fichero de usuarios" ls -l "$USUARIOS"
    evidencia "Métodos, rutas y códigos más frecuentes (registro de acceso)" bash -c "awk '{print \$6, \$9}' '$ACCESO' | tr -d '\"' | sort | uniq -c | sort -rn | head -n 20"
    evidencia "Clientes usados (User-Agent)" bash -c "awk -F'\"' '{print \$6}' '$ACCESO' | sed 's/ .*//' | sort | uniq -c | sort -rn"
    evidencia "Últimos errores" tail -n 8 "$ERRORES"
fi

# =============================================================================
if [[ "$MODO" == "cliente" ]]; then
    CRED=(-u "$DAV_USUARIO:$DAV_CLAVE")
    PRUEBA="comprobacion-$RANDOM.txt"

    seccion "Parte guiada: nombre, HTTPS y autenticación"
    comprobar "El router ($ROUTER) resuelve $DAV (alias de www) -> $SRV" bash -c 'dig +tries=1 +time=3 +short "@$1" "$2" | grep -qxF "$3"' _ "$ROUTER" "$DAV" "$SRV"
    comprobar "El sistema resuelve $DAV -> $SRV" igual "$(resuelve "$DAV")" "$SRV"
    comprobar "http://$DAV/ redirige (301) a $URL/" igual "$(codigo "http://$DAV/") $(destino "http://$DAV/")" "301 $URL/"
    comprobar "El certificado de $DAV es de confianza para este equipo (curl sin -k)" bash -c '[[ "$1" != 000 ]]' _ "$(codigo "$URL/")"
    comprobar "El certificado incluye $DAV en el SAN" en_san "$(san "$DAV")" "$DAV"
    comprobar "Sin credenciales, el WebDAV pide autenticación (401, Basic)" bash -c '[[ "$1" == 401 ]] && grep -qi "^WWW-Authenticate: Basic" <<< "$2"' _ "$(codigo "$URL/")" "$(cabeceras "$URL/")"
    comprobar "Con una contraseña incorrecta, 401" igual "$(codigo -u "$DAV_USUARIO:clave-incorrecta-$RANDOM" "$URL/")" "401"

    seccion "Parte guiada: operaciones WebDAV con $DAV_USUARIO"
    comprobar "El servidor anuncia WebDAV (cabecera DAV: 1,2)" bash -c 'grep -qi "^DAV: 1,2" <<< "$1"' _ "$(cabeceras "${CRED[@]}" -X OPTIONS "$URL/")"
    comprobar "PROPFIND (listado WebDAV) responde 207 Multi-Status" igual "$(codigo "${CRED[@]}" -X PROPFIND -H 'Depth: 1' "$URL/")" "207"
    comprobar "LEEME.txt se descarga y lleva tu apellido" bash -c '[[ "${1,,}" == *"$2"* ]]' _ "$(cuerpo "${CRED[@]}" "$URL/LEEME.txt")" "$APELLIDO"
    comprobar "PUT: subir un fichero de prueba (201)" igual "$(echo "prueba de $NOMBRE" | codigo "${CRED[@]}" -T - "$URL/$PRUEBA")" "201"
    comprobar "DELETE: borrar el fichero de prueba (204)" igual "$(codigo "${CRED[@]}" -X DELETE "$URL/$PRUEBA")" "204"
    comprobar "El navegador ve un listado HTML (Options +Indexes)" contiene "$(cuerpo "${CRED[@]}" "$URL/")" "Index of /"

    seccion "Ampliación (optativa)"
    # Las comprobaciones negativas solo cuentan si la carpeta pública existe (sin ella, todo da 401)
    PUBLICO="$(codigo "$URL/publico/")"
    ampliacion "A1: sin credenciales, se puede descargar de /publico/ (200)" igual "$PUBLICO" "200"
    ampliacion "A1: sin credenciales, se puede listar /publico/ por WebDAV (207)" igual "$(codigo -X PROPFIND -H 'Depth: 1' "$URL/publico/")" "207"
    ampliacion "A1: sin credenciales, NO se puede subir a /publico/ (401)" igual "$PUBLICO $(echo x | codigo -T - "$URL/publico/$PRUEBA")" "200 401"
    ampliacion "A1: el resto del WebDAV sigue pidiendo autenticación (401)" igual "$PUBLICO $(codigo "$URL/LEEME.txt")" "200 401"
    GRANDE="$(mktemp)"; head -c 11M /dev/zero > "$GRANDE"
    R2="$(codigo "${CRED[@]}" -T "$GRANDE" "$URL/$PRUEBA.bin")"
    [[ "$R2" == 2* ]] && codigo "${CRED[@]}" -X DELETE "$URL/$PRUEBA.bin" >/dev/null
    rm -f "$GRANDE"
    ampliacion "A2: una subida de 11 MB se rechaza (413)" igual "$R2" "413"
    ampliacion "A2: con el límite, una subida pequeña sigue funcionando (201)" igual "$R2 $(echo x | codigo "${CRED[@]}" -T - "$URL/$PRUEBA")" "413 201"
    codigo "${CRED[@]}" -X DELETE "$URL/$PRUEBA" >/dev/null
    REMOTO="$(command -v rclone >/dev/null && remoto_rclone)"
    ampliacion "A3: rclone tiene un remoto WebDAV para $DAV" bash -c '[[ -n "$1" ]]' _ "$REMOTO"
    ampliacion "A3: rclone lista el WebDAV (rclone lsd)" bash -c '[[ -n "$1" ]] && rclone lsd "$1:"' _ "$REMOTO"

    seccion "Evidencias"
    evidencia "Resolución a través del router" dig "@$ROUTER" "$DAV" +noall +answer
    evidencia "http://$DAV/" curl -sI "http://$DAV/"
    evidencia "$URL/ sin credenciales" curl -sI "$URL/"
    evidencia "Certificado" bash -c "openssl s_client -connect $SRV:443 -servername $DAV </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer -dates -ext subjectAltName"
    evidencia "OPTIONS (métodos anunciados)" bash -c 'curl -s -m 15 -o /dev/null -D - -X OPTIONS -u "$1" "$2" | grep -iE "^(HTTP|DAV|Allow)"' _ "$DAV_USUARIO:$DAV_CLAVE" "$URL/"
    evidencia "PROPFIND (elementos)" bash -c 'curl -s -m 15 -X PROPFIND -H "Depth: 1" -u "$1" "$2" | grep -oE "<D:href>[^<]*</D:href>"' _ "$DAV_USUARIO:$DAV_CLAVE" "$URL/"
    evidencia "Carpeta pública sin credenciales (PROPFIND, ampliación A1)" bash -c 'curl -s -m 15 -X PROPFIND -H "Depth: 1" "$1" | grep -oE "<D:href>[^<]*</D:href>"' _ "$URL/publico/"
    evidencia "Remotos de rclone (sin contraseñas)" bash -c 'rclone config show 2>/dev/null | grep -v "^pass"'
    [[ -n "$REMOTO" ]] && evidencia "rclone lsd $REMOTO:" rclone lsd "$REMOTO:"
fi

# =============================================================================
huella

seccion "Resumen"
echo "Comprobaciones correctas: $OK"
echo "Comprobaciones fallidas:  $FALLOS"
echo "Ampliación (optativa):    $AMPL_OK de $AMPL_TOTAL ([  -  ] = sin hacer; no son fallos)"
echo
echo "Informe guardado en: $(pwd)/$INFORME"

sellar
