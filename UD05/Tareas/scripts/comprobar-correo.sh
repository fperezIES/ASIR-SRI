#!/usr/bin/env bash
# =============================================================================
# comprobar-correo.sh - Comprobación de la práctica T5.1 (Postfix, Dovecot y webmail)
# Servicios de Red e Internet - 2.º ASIR
#
# Uso:
#   En el servidor (srv):     sudo bash comprobar-correo.sh srv
#   En un cliente de la LAN:  bash comprobar-correo.sh cliente
#
# Genera un informe de texto (informe-T5.1-...txt) que se entrega en Aules.
# El script NO cambia la configuración de los equipos: solo consulta y comprueba.
# En el modo cliente envía unos mensajes de prueba a la segunda cuenta (uno de
# ellos de 4 MB, que el servidor debe rechazar).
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
if [[ "$MODO" == "cliente" ]]; then
    for orden in curl dig swaks; do
        if ! command -v "$orden" >/dev/null 2>&1; then
            paquete="$orden"; [[ "$orden" == dig ]] && paquete=bind9-dnsutils
            echo "Falta la orden $orden. Instálala con: sudo apt install -y $paquete"; exit 1
        fi
    done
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
pedir SRV      "IP de srv (servidor de correo)" "10.0.0.25"
pedir USUARIO1 "Primera cuenta de correo" "ucorreo1"
pedir USUARIO2 "Segunda cuenta de correo" "ucorreo2"
if [[ "$MODO" == "cliente" ]]; then
    pedir ROUTER "IP del router (resolutor Unbound)" "10.0.0.1"
    # La contraseña solo se usa para las pruebas: no se escribe en el informe
    pedir_secreto CLAVE2 "Contraseña de $USUARIO2 (no se muestra ni se guarda)"
    OCULTAR="$CLAVE2"
fi

D="${APELLIDO}.test"
MAIL="mail.$D"
LOG="/var/log/mail.log"
RC="/var/www/roundcube"
RCCONF="$RC/config/config.inc.php"
SITIO="/etc/apache2/sites-available/$MAIL.conf"

INFORME="informe-T5.1-${MODO}-${APELLIDO}-$(date +%Y%m%d-%H%M).txt"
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
evidencia_texto() {   # evidencia_texto "título" "texto ya obtenido"
    printf '\n--- %s ---\n' "$1"
    printf '%s\n' "$2" | head -n 80
}

igual()    { [[ "$1" == "$2" ]]; }
contiene() { [[ "$1" == *"$2"* ]]; }
resuelve() { getent hosts "$1" 2>/dev/null | awk '{print $1; exit}'; }

# --- Comprobaciones del servidor ---------------------------------------------
sin_comentarios() { grep -vE '^[[:space:]]*(#|$)' "$@"; }
pc()        { postconf -h "$1" 2>/dev/null; }
escucha()   { ss -tlnH "sport = :$1" 2>/dev/null | grep -q .; }
en_log()    { grep -qE "$1" "$LOG" 2>/dev/null; }
ufw_abre()  { ufw status 2>/dev/null | grep -qE "^($1)[[:space:]]+(ALLOW|LIMIT)"; }
en_lista()  { tr ', ' '\n\n' <<< "$1" | grep -qxF "$2"; }
permisos()  { [[ "$(stat -c '%U:%G %a' "$1" 2>/dev/null)" =~ ^($2)$ ]]; }
alias_de()  { sin_comentarios /etc/aliases 2>/dev/null | awk -F: -v a="$1" '$1 == a {sub(/^[^:]*:[[:space:]]*/, ""); print; exit}'; }
rc_opcion() { grep -E "^[[:space:]]*\\\$config\[['\"]$1['\"]\]" "$RCCONF" 2>/dev/null | tail -n 1 | sed -E "s/^[^=]*=[[:space:]]*//; s/;[[:space:]]*(\/\/.*)?$//"; }
rc_version() { grep -oE "RCMAIL_VERSION'?, *'[0-9.]+" "$RC/program/include/iniset.php" 2>/dev/null | grep -oE "[0-9.]+$"; }
tamano_ok() { local v; v="$(pc message_size_limit)"; [[ "$v" =~ ^[0-9]+$ && "$v" -gt 0 && "$v" -le 5242880 ]]; }
mensajes_en() { find "$1/new" "$1/cur" -type f 2>/dev/null | grep -q .; }

# --- Comprobaciones del cliente ----------------------------------------------
# Código de la respuesta final de una sesión SMTP con swaks: el primer error, o
# el 250 que da el servidor al aceptar el mensaje
# Asunto codificado según MIME (RFC 2047, encoded-word): una cabecera no puede llevar
# tildes tal cual; sin codificar, algunos clientes (Roundcube) las muestran mal.
asunto() { printf '=?UTF-8?B?%s?=' "$(printf '%s' "$1" | base64 -w0)"; }

smtp_codigo() {
    local salida
    salida="$(swaks --server "$MAIL" --suppress-data --timeout 30 "$@" 2>&1)"
    if grep -qE '^<\*\* +[0-9]{3}' <<< "$salida"; then
        grep -E '^<\*\* +[0-9]{3}' <<< "$salida" | head -n 1 | awk '{print $2}'
    elif grep -qE '^<- +250 2\.0\.0' <<< "$salida"; then
        echo 250
    else
        echo 000
    fi
}
smtp_texto() { swaks --server "$MAIL" --suppress-data --timeout 30 "$@" 2>&1 | grep -E '^<\*\* +[0-9]{3}' | head -n 1; }
# Saludo y respuesta a EHLO (swaks espera el 220 antes de hablar)
ehlo()      { swaks --server "$MAIL" --quit-after EHLO --timeout 15 2>/dev/null | sed -nE 's/^<- +//p'; }
imap_lista() { curl -s -m 15 "imap://$MAIL/" -u "$1" 2>/dev/null; }
pop3_lista() { curl -s -m 15 "pop3://$MAIL/" -u "$1" 2>/dev/null; }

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

echo "INFORME DE COMPROBACIÓN - T5.1 Servidor de correo: Postfix, Dovecot y webmail"
echo "Alumno/a:  $NOMBRE"
echo "Dominio:   $D"
echo "Modo:      $MODO"
echo "Equipo:    $(hostname)"
echo "Fecha:     $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "Usuario:   $(id -un)"
echo "Sistema:   $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
echo "IPv4:      $(ip -4 -br addr 2>/dev/null | awk '$1 != "lo" {printf "%s %s  ", $1, $3}')"
echo "Cuentas:   $USUARIO1, $USUARIO2"

# =============================================================================
if [[ "$MODO" == "srv" ]]; then
    seccion "Parte guiada: Postfix"
    comprobar "Postfix está en marcha" systemctl is-active --quiet postfix
    comprobar "La configuración de Postfix no tiene errores (postfix check)" postfix check
    comprobar "Postfix se presenta como $MAIL (myhostname)" igual "$(pc myhostname)" "$MAIL"
    comprobar "Postfix entrega en este servidor el correo de $D (mydestination)" en_lista "$(pc mydestination)" "$D"
    comprobar "mynetworks solo incluye la propia máquina (no es un relé abierto)" bash -c '! grep -qE "(^|[ ,])10\.|0\.0\.0\.0" <<< "$1"' _ "$(pc mynetworks)"
    comprobar "Postfix escucha en el puerto 25" escucha 25
    comprobar "Existen las cuentas $USUARIO1 y $USUARIO2" bash -c 'id "$1" && id "$2"' _ "$USUARIO1" "$USUARIO2"

    seccion "Parte guiada: Dovecot y cortafuegos"
    comprobar "Dovecot está en marcha" systemctl is-active --quiet dovecot
    comprobar "Dovecot escucha en los puertos 143 (IMAP) y 110 (POP3)" bash -c "$(declare -f escucha); escucha 143 && escucha 110"
    comprobar "Dovecot acepta contraseñas sin cifrar (solo para esta práctica)" igual "$(doveconf -h auth_allow_cleartext 2>/dev/null)" "yes"
    comprobar "El cortafuegos está activo" bash -c 'ufw status | grep -q "Status: active"'
    comprobar "El cortafuegos permite SMTP (25)" ufw_abre "Postfix|25(/tcp)?"
    comprobar "El cortafuegos permite IMAP (143) y POP3 (110)" bash -c "$(declare -f ufw_abre); ufw_abre 'Dovecot IMAP|143(/tcp)?' && ufw_abre 'Dovecot POP3|110(/tcp)?'"

    seccion "Parte guiada: SMTP, IMAP y POP3 (registro)"
    comprobar "Se ha entregado correo a $USUARIO2 (status=sent)" en_log "to=<$USUARIO2@$D>.*status=sent"
    comprobar "Se ha probado la suplantación (MAIL FROM director@google.com)" en_log "from=<director@google.com>"
    comprobar "$USUARIO2 ha entrado por IMAP" en_log "imap-login: Logged in: user=<$USUARIO2>"
    comprobar "$USUARIO2 ha borrado un mensaje por POP3 (DELE)" en_log "pop3\($USUARIO2\).*del=[1-9]"
    comprobar "Alguna cuenta ha entrado por IMAP desde otro equipo (Thunderbird)" en_log "imap-login: Logged in: user=<[^>]+>.*rip=[0-9.]+, lip="
    comprobar "...y no desde la propia máquina (rip distinta de 127.0.0.1)" bash -c 'grep -E "imap-login: Logged in" "$1" | grep -vE "rip=(127\.0\.0\.1|::1)," | grep -q .' _ "$LOG"

    seccion "Parte guiada: webmail (Roundcube)"
    comprobar "Roundcube instalado en $RC (versión oficial, $(rc_version))" bash -c '[[ -n "$1" ]]' _ "$(rc_version)"
    comprobar "Sitio activado: $MAIL.conf" test -e "/etc/apache2/sites-enabled/$MAIL.conf"
    comprobar "El DocumentRoot del sitio es $RC/public_html" bash -c 'grep -qE "^[[:space:]]*DocumentRoot[[:space:]]+\"?$2/public_html/?\"?[[:space:]]*$" "$1"' _ "$SITIO" "$RC"
    comprobar "La configuración de Roundcube es de root:www-data con permisos 640" permisos "$RCCONF" 'root:www-data 640'
    comprobar "Base de datos SQLite fuera de la carpeta publicada" bash -c '[[ "$1" == *sqlite:* && "$1" != *"/var/www/"* ]]' _ "$(rc_opcion db_dsnw)"
    comprobar "des_key cambiada (no es la de ejemplo)" bash -c '[[ -n "$1" && "$1" != *rcmail-* && "$1" != *PEGA* ]]' _ "$(rc_opcion des_key)"
    comprobar "Alguien ha iniciado sesión en el webmail" bash -c 'grep -qE "\"POST /\?_task=login HTTP[^\"]*\" 302" /var/log/apache2/$1_access.log' _ "$MAIL"
    comprobar "Se ha enviado un mensaje desde el webmail" bash -c 'grep -qE "_action=send[^\"]*HTTP[^\"]*\" 200" /var/log/apache2/$1_access.log' _ "$MAIL"

    seccion "Parte guiada: alias"
    comprobar "Alias admin -> $USUARIO1" bash -c '[[ "$1" == *"$2"* ]]' _ "$(alias_de admin)" "$USUARIO1"
    comprobar "Alias ventas -> $USUARIO1 y $USUARIO2" bash -c '[[ "$1" == *"$2"* && "$1" == *"$3"* ]]' _ "$(alias_de ventas)" "$USUARIO1" "$USUARIO2"
    comprobar "La base de datos de alias está al día (newaliases)" bash -c '[[ /etc/aliases.db -nt /etc/aliases || ! /etc/aliases -nt /etc/aliases.db ]] && test -e /etc/aliases.db'
    comprobar "Un mensaje a ventas@ se ha entregado a las dos cuentas" bash -c 'grep -q "to=<$1@$3>, orig_to=<ventas@$3>.*status=sent" "$4" && grep -q "to=<$2@$3>, orig_to=<ventas@$3>.*status=sent" "$4"' _ "$USUARIO1" "$USUARIO2" "$D" "$LOG"

    seccion "Parte guiada: diagnóstico (registro)"
    comprobar "Destinatario inexistente (User unknown in local recipient table)" en_log "User unknown in local recipient table"
    comprobar "Intento de relé desde otro equipo (Relay access denied)" en_log "Relay access denied"
    comprobar "Mensaje aplazado en la cola (status=deferred)" en_log "status=deferred"
    comprobar "Mensaje devuelto por MX nulo (nullMX)" en_log "status=bounced \(Domain [^ ]+ does not accept mail \(nullMX\)\)"

    seccion "Reto R1: límite de tamaño de los mensajes"
    comprobar "R1: message_size_limit de 5 MB como mucho (ahora: $(pc message_size_limit))" tamano_ok
    comprobar "R1: el registro recoge un mensaje rechazado por tamaño" en_log "queue file size limit exceeded"

    seccion "Ampliación (optativa)"
    ampliacion "A1: Postfix entrega en Maildir (home_mailbox = Maildir/)" igual "$(pc home_mailbox)" "Maildir/"
    ampliacion "A1: Dovecot lee Maildir (mail_driver = maildir)" igual "$(doveconf -h mail_driver 2>/dev/null)" "maildir"
    ampliacion "A1: el registro recoge una entrega en Maildir" en_log "to=<$USUARIO2@$D>.*delivered to maildir"
    ampliacion "A1: Dovecot ve mensajes en el INBOX de $USUARIO2" bash -c '[[ "$(doveadm mailbox status -u "$1" messages INBOX 2>/dev/null)" =~ messages=[1-9] ]] && test -d "/home/$1/Maildir/new"' _ "$USUARIO2"
    ampliacion "A2: ~$USUARIO2/.forward reenvía a $USUARIO1 y conserva la copia" bash -c 'grep -q "$2" "/home/$1/.forward" && grep -qF "\\$1" "/home/$1/.forward"' _ "$USUARIO2" "$USUARIO1"
    ampliacion "A2: el registro recoge un reenvío de $USUARIO2 a $USUARIO1" en_log "to=<$USUARIO1@$D>, orig_to=<$USUARIO2@$D>.*status=sent"

    seccion "Evidencias"
    evidencia "Versiones" bash -c "postconf -h mail_version | sed 's/^/Postfix /'; dovecot --version | sed 's/^/Dovecot /'; echo \"Roundcube $(rc_version)\""
    evidencia "Configuración de Postfix distinta de la de por defecto" postconf -n
    evidencia "Configuración de Dovecot distinta de la de por defecto" doveconf -n
    evidencia "Fichero 99-sri.conf de Dovecot" sin_comentarios /etc/dovecot/conf.d/99-sri.conf
    evidencia "Puertos a la escucha" bash -c "ss -tlnp | grep -E ':(25|110|143|80) '"
    evidencia "Cortafuegos" ufw status
    evidencia "Alias (sin comentarios)" sin_comentarios /etc/aliases
    evidencia "Cola de correo" postqueue -p
    evidencia "Sitio del webmail" sin_comentarios "$SITIO"
    evidencia "Configuración de Roundcube (sin des_key)" bash -c "grep -E '^[[:space:]]*\\\$config' '$RCCONF' | grep -v des_key"
    evidencia "Entregas, rechazos y devoluciones (registro)" bash -c "grep -E 'status=(sent|deferred|bounced)|NOQUEUE: reject|size limit' '$LOG' | sed -E 's/^([^ ]+) [^ ]+ /\\1 /' | tail -n 25"
    evidencia "Accesos a Dovecot (registro)" bash -c "grep -E '(imap|pop3)-login: Logged in|del=[1-9]' '$LOG' | sed -E 's/, session=.*//' | tail -n 12"
    evidencia "Reenvío (.forward de $USUARIO2, ampliación A2)" cat "/home/$USUARIO2/.forward"
fi

# =============================================================================
if [[ "$MODO" == "cliente" ]]; then
    seccion "Parte guiada: DNS del correo"
    comprobar "El router ($ROUTER) da el MX de $D: $MAIL" bash -c 'dig +tries=1 +time=3 +short "@$1" "$2" MX | grep -qE "^[0-9]+ $3\.$"' _ "$ROUTER" "$D" "$MAIL"
    comprobar "El sistema resuelve $MAIL -> $SRV" igual "$(resuelve "$MAIL")" "$SRV"
    comprobar "El PTR de $SRV es $MAIL (FCrDNS)" bash -c 'dig +short -x "$1" | grep -qxF "$2."' _ "$SRV" "$MAIL"

    seccion "Parte guiada: SMTP"
    SALUDO="$(ehlo)"
    comprobar "El puerto 25 responde con el saludo 220 $MAIL" bash -c 'grep -qE "^220 $2 ESMTP" <<< "$1"' _ "$SALUDO" "$MAIL"
    comprobar "Un mensaje a $USUARIO2@$D se acepta (250)" igual "$(smtp_codigo --from "$USUARIO1@$D" --to "$USUARIO2@$D" --header "Subject: $(asunto "Comprobación T5.1 de $NOMBRE")")" "250"
    comprobar "Un mensaje a ventas@$D se acepta (250)" igual "$(smtp_codigo --from "$USUARIO1@$D" --to "ventas@$D" --header "Subject: $(asunto "Comprobación T5.1 (alias)")")" "250"
    comprobar "Un destinatario inexistente se rechaza (550 User unknown)" bash -c '[[ "$1" == *550*"User unknown"* ]]' _ "$(smtp_texto --from "$USUARIO1@$D" --to "noexiste-$RANDOM@$D")"
    comprobar "El servidor no hace de relé para este equipo (Relay access denied)" bash -c '[[ "$1" =~ (454|554).*Relay\ access\ denied ]]' _ "$(smtp_texto --from "$USUARIO1@$D" --to "luis@destino-$RANDOM.test")"

    seccion "Parte guiada: IMAP, POP3 y webmail"
    comprobar "$USUARIO2 entra por IMAP y ve su INBOX" contiene "$(imap_lista "$USUARIO2:$CLAVE2")" "INBOX"
    comprobar "Con una contraseña incorrecta, IMAP no deja entrar" igual "$(imap_lista "$USUARIO2:incorrecta-$RANDOM")" ""
    comprobar "$USUARIO2 entra por POP3 y lista sus mensajes" bash -c 'curl -s -m 15 "pop3://$1/" -u "$2" >/dev/null' _ "$MAIL" "$USUARIO2:$CLAVE2"
    comprobar "El webmail responde en http://$MAIL/ (Roundcube)" bash -c 'curl -sL -m 15 "http://$1/" | grep -q "rcmloginuser"' _ "$MAIL"

    seccion "Reto R1: límite de tamaño de los mensajes"
    comprobar "R1: el servidor anuncia SIZE 5242880 o menos en EHLO" bash -c 'n="$(grep -oE "^250[- ]SIZE [0-9]+" <<< "$1" | grep -oE "[0-9]+$")"; [[ -n "$n" && "$n" -gt 0 && "$n" -le 5242880 ]]' _ "$SALUDO"
    TMPD="$(mktemp -d)"
    head -c 3M /dev/urandom > "$TMPD/foto3.jpg"
    head -c 4M /dev/urandom > "$TMPD/foto4.jpg"
    R3="$(smtp_codigo --from "$USUARIO1@$D" --to "$USUARIO2@$D" --header "Subject: $(asunto "Comprobación R1 (3 MB)")" --attach-type image/jpeg --attach "@$TMPD/foto3.jpg")"
    R4="$(smtp_codigo --from "$USUARIO1@$D" --to "$USUARIO2@$D" --header "Subject: $(asunto "Comprobación R1 (4 MB)")" --attach-type image/jpeg --attach "@$TMPD/foto4.jpg")"
    rm -rf "$TMPD"
    comprobar "R1: un adjunto de 3 MB se acepta (250)" igual "$R3" "250"
    comprobar "R1: un adjunto de 4 MB se rechaza (552)" igual "$R4" "552"

    seccion "Evidencias"
    evidencia "Registros del correo en el DNS" bash -c "dig @$ROUTER $D MX +noall +answer; dig @$ROUTER $MAIL +noall +answer; dig -x $SRV +noall +answer; dig @$ROUTER $D TXT +short; dig @$ROUTER _dmarc.$D TXT +short"
    evidencia_texto "Saludo y extensiones del servidor (EHLO)" "$SALUDO"
    evidencia "Rechazo de un destinatario inexistente" smtp_texto --from "$USUARIO1@$D" --to "noexiste@$D"
    evidencia "Rechazo del relé" smtp_texto --from "$USUARIO1@$D" --to "luis@destino.test"
    evidencia_texto "Códigos con adjuntos de 3 y 4 MB (reto R1)" "3 MB: $R3   4 MB: $R4"
    evidencia "Carpetas IMAP de $USUARIO2" bash -c 'curl -s -m 15 "imap://$1/" -u "$2"' _ "$MAIL" "$USUARIO2:$CLAVE2"
    evidencia "Mensajes de $USUARIO2 por POP3 (número y tamaño)" bash -c 'curl -s -m 15 "pop3://$1/" -u "$2" | tail -n 5' _ "$MAIL" "$USUARIO2:$CLAVE2"
    evidencia "Página de entrada del webmail" bash -c 'curl -sL -m 15 "http://$1/" | grep -oE "<title>[^<]*</title>"' _ "$MAIL"
fi

# =============================================================================
huella

seccion "Resumen"
echo "Comprobaciones correctas: $OK"
echo "Comprobaciones fallidas:  $FALLOS"
if [[ "$AMPL_TOTAL" -gt 0 ]]; then
    echo "Ampliación (optativa):    $AMPL_OK de $AMPL_TOTAL ([  -  ] = sin hacer; no son fallos)"
fi
echo
echo "Informe guardado en: $(pwd)/$INFORME"

sellar
