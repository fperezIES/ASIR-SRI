#!/usr/bin/env bash
# =============================================================================
# comprobar-ftp.sh - Comprobación de la práctica T4.2 (servidor FTP con vsftpd)
# Servicios de Red e Internet - 2.º ASIR
#
# Uso:
#   En el servidor (srv):     sudo bash comprobar-ftp.sh srv
#   En un cliente de la LAN:  bash comprobar-ftp.sh cliente
#
# Genera un informe de texto (informe-T4.2-...txt) que se entrega en Aules.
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
if [[ "$MODO" == "srv" ]] && ! command -v file >/dev/null 2>&1; then
    echo "Falta la orden file. Instálala con: sudo apt install -y file"; exit 1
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
pedir SRV         "IP de srv (servidor FTP)" "10.0.0.25"
pedir FTP_USUARIO "Usuario FTP de la práctica" "editor"
if [[ "$MODO" == "cliente" ]]; then
    pedir ROUTER "IP del router (resolutor Unbound)" "10.0.0.1"
    # La contraseña solo se usa para las pruebas: no se escribe en el informe
    pedir_secreto FTP_CLAVE "Contraseña de $FTP_USUARIO (no se muestra ni se guarda)"
    OCULTAR="$FTP_CLAVE"
fi

D="${APELLIDO}.test"
FTP="ftp.$D"
CONF="/etc/vsftpd.conf"
LOG="/var/log/vsftpd.log"

INFORME="informe-T4.2-${MODO}-${APELLIDO}-$(date +%Y%m%d-%H%M).txt"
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

# --- Comprobaciones del servidor ---------------------------------------------
# Valor de una directiva de vsftpd.conf (gana la última línea)
cfg()       { grep -E "^[[:space:]]*$1=" "$CONF" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '[:space:]'; }
cfg_si()    { [[ "$(cfg "$1")" =~ ^(YES|yes|TRUE|true|1)$ ]]; }
cfg_no()    { ! cfg_si "$1"; }
cfg_num()   { [[ "$(cfg "$1")" =~ ^[1-9][0-9]*$ ]]; }
escucha()   { ss -tln 2>/dev/null | awk '{print $4}' | grep -qE ":$1\$"; }
# Directorio raíz (jaula) de un usuario local: local_root con $USER sustituido, o su $HOME
jaula_de()  {
    local r; r="$(cfg local_root)"
    if [[ -n "$r" ]]; then echo "${r//\$USER/$1}"; else getent passwd "$1" | cut -d: -f6; fi
}
# La raíz de la jaula es de root y nadie más puede escribir en ella
jaula_segura() { [[ "$(stat -c %U "$1" 2>/dev/null)" == root ]] && ! find "$1" -maxdepth 0 -perm /022 | grep -q .; }
# Hay una subcarpeta propiedad del usuario dentro de la jaula
sub_del_usuario() { find "$1" -mindepth 1 -maxdepth 1 -type d -user "$2" 2>/dev/null | grep -q .; }
ufw_permite() { ufw status 2>/dev/null | grep -E "^$1(/tcp)?[[:space:]]" | grep -q ALLOW; }
es_png()    { file -b "$1" 2>/dev/null | grep -q '^PNG image data'; }
no_es_png() { [[ -f "$1" ]] && ! es_png "$1"; }
mayor()     { [[ "$(stat -c %s "$1" 2>/dev/null || echo 0)" -gt "$(stat -c %s "$2" 2>/dev/null || echo 0)" ]]; }
anon_raiz() { local r; r="$(cfg anon_root)"; echo "${r:-/srv/ftp}"; }
# Ni el usuario ftp (anónimo) ni nadie salvo root puede escribir en el área anónima
anon_solo_lectura() { [[ "$(stat -c %U "$1" 2>/dev/null)" == root ]] && ! find "$1" -perm /022 | grep -q .; }
en_log()    { grep -qs "$1" "$LOG"; }
diag_config() { journalctl -u vsftpd --no-pager 2>/dev/null | grep -q 'INVALIDARGUMENT'; }
cert_san()  { openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null | tr -d ' ' | tail -n +2; }
firmado_por_ca() {   # el certificado no es autofirmado: emisor distinto del sujeto
    local s i
    s="$(openssl x509 -in "$1" -noout -subject 2>/dev/null | sed 's/^subject=//')"
    i="$(openssl x509 -in "$1" -noout -issuer 2>/dev/null | sed 's/^issuer=//')"
    [[ -n "$i" && "$s" != "$i" ]]
}
punto_montaje() { findmnt -n -o TARGET --target "$1" 2>/dev/null | grep -vqx /; }
cuota_activa()  { quotaon -pu "$1" 2>/dev/null | grep -q ' is on'; }
limite_cuota()  { repquota -u "$1" 2>/dev/null | awk -v u="$2" '$1 == u {print $5; exit}'; }
con_limite()    { [[ "$(limite_cuota "$1" "$2")" =~ ^[1-9][0-9]*$ ]]; }
sin_comentarios() { grep -vE '^[[:space:]]*(#|$)' "$@"; }

# --- Comprobaciones del cliente ----------------------------------------------
# Respuestas del canal de control de una sesión con curl (líneas «< código ...»)
control()   { curl -sv -m 20 -o /dev/null "$@" 2>&1 | grep -E '^< [0-9]{3}' | sed 's/^< //'; }
codigo()    { curl -s -m 20 -o /dev/null -w '%{response_code}' "$@" 2>/dev/null; }
cuerpo()    { curl -s -m 20 "$@" 2>/dev/null; }
# Sesión del usuario local: primero con TLS (reto R1) y, si no, sin cifrar
local_cod() { local c; c="$(codigo --ssl-reqd "$@")"; [[ "$c" == 2* ]] && { echo "$c"; return; }; codigo "$@"; }
local_cuerpo() { cuerpo --ssl-reqd "$@" || cuerpo "$@"; }
# Velocidad media de descarga de 2 MB anónimos, en bytes/s
velocidad() { curl -s -m 30 -r 0-2097151 -o /dev/null -w '%{speed_download}' "ftp://$FTP/pub/grande.bin" 2>/dev/null | cut -d. -f1; }
lenta()     { local v; v="$(velocidad)"; [[ "${v:-0}" -gt 0 && "${v:-0}" -lt 800000 ]]; }
# Cinco descargas anónimas a la vez: alguna debe recibir 421 (max_per_ip)
rechaza_exceso() {
    local i f; f="$(mktemp)"
    for i in 1 2 3 4 5; do
        curl -s -m 30 -r 0-1048575 -o /dev/null -w '%{response_code}\n' "ftp://$FTP/pub/grande.bin" >> "$f" 2>/dev/null &
    done
    wait
    grep -q '^421' "$f"; local r=$?; rm -f "$f"; return $r
}
cert_remoto() { openssl s_client -starttls ftp -connect "$SRV:21" -servername "$FTP" </dev/null 2>/dev/null | openssl x509 -noout "$@" 2>/dev/null; }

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

echo "INFORME DE COMPROBACIÓN - T4.2 Servidor FTP con vsftpd"
echo "Alumno/a:  $NOMBRE"
echo "Dominio:   $D"
echo "Modo:      $MODO"
echo "Equipo:    $(hostname)"
echo "Fecha:     $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "Usuario:   $(id -un)"
echo "Sistema:   $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
echo "IPv4:      $(ip -4 -br addr 2>/dev/null | awk '$1 != "lo" {printf "%s %s  ", $1, $3}')"
echo "FTP:       usuario $FTP_USUARIO (la contraseña no se guarda)"

# =============================================================================
if [[ "$MODO" == "srv" ]]; then
    JAULA="$(jaula_de "$FTP_USUARIO")"
    WEB="$JAULA/web"
    ANON="$(anon_raiz)"
    LISTA="$(cfg userlist_file)"; LISTA="${LISTA:-/etc/vsftpd.user_list}"
    CERT="$(cfg rsa_cert_file)"

    seccion "Parte guiada: servicio y usuarios locales"
    comprobar "vsftpd está en marcha" systemctl is-active --quiet vsftpd
    comprobar "vsftpd escucha en el puerto 21" escucha 21
    comprobar "Existe el usuario $FTP_USUARIO" getent passwd "$FTP_USUARIO"
    comprobar "Escritura permitida (write_enable=YES)" cfg_si write_enable
    comprobar "Usuarios locales enjaulados (chroot_local_user=YES)" cfg_si chroot_local_user
    comprobar "Jaula de $FTP_USUARIO ($JAULA): de root y sin escritura para otros" jaula_segura "$JAULA"
    comprobar "Jaula sin allow_writeable_chroot (la forma segura)" cfg_no allow_writeable_chroot
    comprobar "Dentro de la jaula hay una carpeta propiedad de $FTP_USUARIO" sub_del_usuario "$JAULA" "$FTP_USUARIO"
    comprobar "Rango pasivo definido (pasv_min_port y pasv_max_port)" bash -c '[[ -n "$1" && -n "$2" ]]' _ "$(cfg pasv_min_port)" "$(cfg pasv_max_port)"

    seccion "Parte guiada: cortafuegos"
    comprobar "ufw está activo" bash -c 'ufw status | grep -q "Status: active"'
    comprobar "ufw permite el puerto 21" ufw_permite 21
    comprobar "ufw permite el rango pasivo $(cfg pasv_min_port):$(cfg pasv_max_port)" ufw_permite "$(cfg pasv_min_port):$(cfg pasv_max_port)"

    seccion "Parte guiada: ASCII y binario"
    comprobar "logo-bin.png (subido en binario) sigue siendo un PNG" es_png "$WEB/logo-bin.png"
    comprobar "logo-ascii.png (subido en ASCII) ya no es un PNG válido" no_es_png "$WEB/logo-ascii.png"
    comprobar "logo-ascii.png ocupa más que logo-bin.png (se añadieron bytes CR)" mayor "$WEB/logo-ascii.png" "$WEB/logo-bin.png"

    seccion "Parte guiada: acceso anónimo y límites"
    comprobar "Acceso anónimo activado (anonymous_enable=YES)" cfg_si anonymous_enable
    comprobar "Los anónimos no pueden subir (anon_upload_enable)" cfg_no anon_upload_enable
    comprobar "Los anónimos no pueden crear directorios (anon_mkdir_write_enable)" cfg_no anon_mkdir_write_enable
    comprobar "Área anónima ($ANON): de root y sin escritura para nadie más" anon_solo_lectura "$ANON"
    comprobar "$ANON/pub/LEEME.txt lleva tu apellido" grep -qiF "$APELLIDO" "$ANON/pub/LEEME.txt"
    comprobar "Límite de clientes (max_clients)" cfg_num max_clients
    comprobar "Límite de conexiones por IP (max_per_ip)" cfg_num max_per_ip
    comprobar "Límite de velocidad de los anónimos (anon_max_rate)" cfg_num anon_max_rate
    comprobar "Límite de velocidad de los usuarios locales (local_max_rate)" cfg_num local_max_rate

    seccion "Parte guiada: diagnóstico con los registros"
    comprobar "El registro recoge un inicio de sesión fallido (FAIL LOGIN)" en_log 'FAIL LOGIN'
    comprobar "El registro recoge una subida rechazada (FAIL UPLOAD)" en_log 'FAIL UPLOAD'
    comprobar "El registro recoge una conexión rechazada por max_per_ip" en_log 'too many sessions for this address'
    comprobar "El journal recoge el arranque fallido por un error de configuración" diag_config

    seccion "Reto (obligatorio)"
    comprobar "R1: lista de usuarios activada como lista de permitidos (userlist_deny=NO)" bash -c '[[ "$1" =~ ^(YES|yes)$ && "$2" =~ ^(NO|no)$ ]]' _ "$(cfg userlist_enable)" "$(cfg userlist_deny)"
    comprobar "R1: $FTP_USUARIO está en la lista ($LISTA)" grep -qxF "$FTP_USUARIO" "$LISTA"
    comprobar "R1: el anónimo está en la lista (anonymous o ftp)" grep -qxE 'anonymous|ftp' "$LISTA"
    comprobar "R1: el administrador ($SUDO_USER) no está en la lista" bash -c '! grep -qxF "$1" "$2"' _ "${SUDO_USER:-root}" "$LISTA"

    seccion "Ampliación (optativa)"
    ampliacion "A1: TLS activado (ssl_enable=YES)" cfg_si ssl_enable
    ampliacion "A1: TLS obligatorio para iniciar sesión (force_local_logins_ssl)" cfg_si force_local_logins_ssl
    ampliacion "A1: TLS obligatorio en el canal de datos (force_local_data_ssl)" cfg_si force_local_data_ssl
    ampliacion "A1: el certificado incluye $FTP en el SAN" bash -c '[[ ",$1," == *",DNS:$2,"* ]]' _ "$(cert_san "$CERT")" "$FTP"
    ampliacion "A1: el certificado está firmado por tu CA (no es autofirmado)" firmado_por_ca "$CERT"
    ampliacion "A2: $(dirname "$JAULA") está en un volumen propio" punto_montaje "$(dirname "$JAULA")"
    ampliacion "A2: las cuotas de usuario están activas en ese volumen" cuota_activa "$(dirname "$JAULA")"
    ampliacion "A2: $FTP_USUARIO tiene un límite de espacio" con_limite "$(dirname "$JAULA")" "$FTP_USUARIO"

    seccion "Evidencias"
    evidencia "Versión" bash -c 'dpkg-query -W vsftpd'
    evidencia "Configuración de vsftpd (sin comentarios)" sin_comentarios "$CONF"
    evidencia "Lista de usuarios" cat "$LISTA"
    evidencia "Jaula de $FTP_USUARIO" ls -laR "$JAULA"
    evidencia "Área anónima" ls -laR "$ANON"
    evidencia "ASCII y binario" bash -c 'cd "$1" && ls -l logo-*.png && file logo-*.png && sha256sum logo-*.png' _ "$WEB"
    evidencia "Volumen de los usuarios FTP" findmnt --target "$(dirname "$JAULA")"
    evidencia "fstab" bash -c "grep -vE '^[[:space:]]*(#|$)' /etc/fstab"
    evidencia "Cuotas" bash -c 'repquota -s "$1" 2>/dev/null' _ "$(dirname "$JAULA")"
    if [[ -n "$CERT" ]]; then
        evidencia "Certificado" openssl x509 -in "$CERT" -noout -subject -issuer -dates -ext subjectAltName
        evidencia "Clave privada" ls -l "$(cfg rsa_private_key_file)"
    fi
    evidencia "Cortafuegos" ufw status
    evidencia "Puertos a la escucha" bash -c "ss -tlnp | grep -E 'vsftpd|:21 '"
    evidencia "Últimas líneas del registro de vsftpd" tail -n 20 "$LOG"
    evidencia "Arranques fallidos del servicio" bash -c "journalctl -u vsftpd --no-pager | grep -E 'INVALIDARGUMENT|Failed' | tail -n 6"
fi

# =============================================================================
if [[ "$MODO" == "cliente" ]]; then
    CRED=(-u "$FTP_USUARIO:$FTP_CLAVE")

    seccion "Parte guiada: nombre y conexión"
    comprobar "El router ($ROUTER) resuelve $FTP -> $SRV" bash -c 'dig +tries=1 +time=3 +short "@$1" "$2" | grep -qxF "$3"' _ "$ROUTER" "$FTP" "$SRV"
    comprobar "El sistema resuelve $FTP -> $SRV" igual "$(resuelve "$FTP")" "$SRV"
    comprobar "El servidor saluda por el puerto 21 (220 ... vsFTPd)" contiene "$(control "ftp://$FTP/pub/")" "220 (vsFTPd"

    seccion "Parte guiada: usuario local"
    comprobar "$FTP_USUARIO inicia sesión y lista su directorio (226)" igual "$(local_cod "${CRED[@]}" "ftp://$FTP/")" "226"
    comprobar "$FTP_USUARIO ve la carpeta web en la raíz de su jaula" contiene "$(local_cuerpo "${CRED[@]}" "ftp://$FTP/")" " web"
    comprobar "$FTP_USUARIO no puede salir de la jaula (/etc no existe para él)" bash -c '[[ "$1" != 226 ]]' _ "$(local_cod "${CRED[@]}" "ftp://$FTP//etc/")"
    comprobar "Modo pasivo: listado de web/ correcto" igual "$(local_cod "${CRED[@]}" "ftp://$FTP/web/")" "226"
    comprobar "Modo activo: listado de web/ correcto" igual "$(local_cod -P - "${CRED[@]}" "ftp://$FTP/web/")" "226"

    seccion "Parte guiada: acceso anónimo y límites"
    comprobar "El anónimo lista /pub (226)" igual "$(codigo "ftp://$FTP/pub/")" "226"
    comprobar "El anónimo descarga pub/LEEME.txt y lleva tu apellido" bash -c '[[ "${1,,}" == *"$2"* ]]' _ "$(cuerpo "ftp://$FTP/pub/LEEME.txt")" "$APELLIDO"
    comprobar "El anónimo NO puede subir ficheros (550)" bash -c '[[ "$1" == 55* ]]' _ "$(echo prueba | codigo -T - "ftp://$FTP/pub/prueba-$RANDOM.txt")"
    comprobar "La velocidad anónima está limitada (menos de 800 KB/s)" lenta
    comprobar "max_per_ip: con 5 descargas a la vez, alguna recibe 421" rechaza_exceso

    seccion "Reto (obligatorio)"
    comprobar "R1: un usuario fuera de la lista (root) es rechazado (530 Permission denied)" bash -c '[[ "$1" == *"530 Permission denied"* || "$2" == *"530 Permission denied"* ]]' _ "$(control --ssl-reqd -u root:x "ftp://$FTP/")" "$(control -u root:x "ftp://$FTP/")"

    seccion "Ampliación (optativa)"
    SIN_TLS="$(control "${CRED[@]}" "ftp://$FTP/")"
    ampliacion "A1: sin TLS, $FTP_USUARIO es rechazado (530 ... must use encryption)" contiene "$SIN_TLS" "must use encryption"
    ampliacion "A1: con TLS (FTPS explícito), $FTP_USUARIO entra y el certificado se valida" igual "$(codigo --ssl-reqd "${CRED[@]}" "ftp://$FTP/")" "226"
    ampliacion "A1: el certificado incluye $FTP en el SAN" bash -c '[[ ",$1," == *",DNS:$2,"* ]]' _ "$(cert_remoto -ext subjectAltName | tr -d ' ' | tail -n +2)" "$FTP"
    ampliacion "A1: con TLS obligatorio, el anónimo sigue entrando sin TLS" bash -c '[[ "$1" == *"must use encryption"* && "$2" == 226 ]]' _ "$SIN_TLS" "$(codigo "ftp://$FTP/pub/")"

    seccion "Evidencias"
    evidencia "Resolución a través del router" dig "@$ROUTER" "$FTP" +noall +answer
    evidencia "Sesión anónima (canal de control)" control "ftp://$FTP/pub/"
    evidencia "Listado anónimo de /pub" cuerpo "ftp://$FTP/pub/"
    evidencia "Sesión de $FTP_USUARIO sin TLS (canal de control)" bash -c 'curl -sv -m 20 -o /dev/null -u "$1" "$2" 2>&1 | grep -E "^< [0-9]{3}" | grep -v "^< 331" | sed "s/^< //"' _ "$FTP_USUARIO:$FTP_CLAVE" "ftp://$FTP/"
    evidencia "Sesión de $FTP_USUARIO con TLS (canal de control)" bash -c 'curl -sv -m 20 --ssl-reqd -o /dev/null -u "$1" "$2" 2>&1 | grep -E "^< [0-9]{3}|^\* (SSL|TLS) connection|Server certificate|subject:|issuer:" | sed "s/^< //"' _ "$FTP_USUARIO:$FTP_CLAVE" "ftp://$FTP/web/"
    evidencia "Listado de web/" local_cuerpo "${CRED[@]}" "ftp://$FTP/web/"
    evidencia "Certificado que entrega el servidor (STARTTLS)" cert_remoto -subject -issuer -dates -ext subjectAltName
    evidencia "Velocidad anónima (2 MB)" bash -c 'echo "$1 bytes/s"' _ "$(velocidad)"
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
