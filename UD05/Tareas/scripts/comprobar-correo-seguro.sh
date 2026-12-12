#!/usr/bin/env bash
# =============================================================================
# comprobar-correo-seguro.sh - Comprobación de la práctica T5.2 (correo seguro)
# Servicios de Red e Internet - 2.º ASIR
#
# Uso:
#   En el servidor (srv):     sudo bash comprobar-correo-seguro.sh srv
#   En un cliente de la LAN:  bash comprobar-correo-seguro.sh cliente
#
# Genera un informe de texto (informe-T5.2-...txt) que se entrega en Aules.
# El script NO cambia la configuración de los equipos: solo consulta y comprueba.
# En el modo cliente envía unos mensajes de prueba (autenticado con la primera
# cuenta) y comprueba que el servidor rechaza los que debe rechazar.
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
    for orden in curl dig swaks openssl; do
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
    pedir_secreto CLAVE1 "Contraseña de $USUARIO1 (no se muestra ni se guarda)"
    OCULTAR="$CLAVE1"
fi

D="${APELLIDO}.test"
MAIL="mail.$D"
LOG="/var/log/mail.log"
RC="/var/www/roundcube"
RCCONF="$RC/config/config.inc.php"
SITIO="/etc/apache2/sites-available/$MAIL.conf"
CERT="/etc/ssl/certs/$MAIL.crt"
CLAVE_PRIV="/etc/ssl/private/$MAIL.key"

INFORME="informe-T5.2-${MODO}-${APELLIDO}-$(date +%Y%m%d-%H%M).txt"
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
pcm()       { postconf -P -h "$1" 2>/dev/null; }   # opción -o de un servicio de master.cf
dc()        { doveconf -h "$1" 2>/dev/null; }
escucha()   { ss -tlnH "sport = :$1" 2>/dev/null | grep -q .; }
en_log()    { grep -qE "$1" "$LOG" 2>/dev/null; }
ufw_abre()  { ufw status 2>/dev/null | grep -qE "^($1)[[:space:]]+(ALLOW|LIMIT)"; }
permisos()  { [[ "$(stat -c '%U:%G %a' "$1" 2>/dev/null)" =~ ^($2)$ ]]; }
san_de()    { openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null | tr -d ' ' | tail -n +2; }
en_san()    { [[ ",$1," == *",DNS:$2,"* ]]; }
firmado_por_ca() {
    local s i
    s="$(openssl x509 -in "$1" -noout -subject 2>/dev/null | sed 's/^subject=//')"
    i="$(openssl x509 -in "$1" -noout -issuer 2>/dev/null | sed 's/^issuer=//')"
    [[ -n "$i" && "$s" != "$i" ]]
}
rc_opcion() { grep -E "^[[:space:]]*\\\$config\[['\"]$1['\"]\]" "$RCCONF" 2>/dev/null | tail -n 1 | sed -E "s/^[^=]*=[[:space:]]*//; s/;[[:space:]]*(\/\/.*)?$//; s/^['\"]//; s/['\"]$//"; }
# ¿Hay en el buzón de la cuenta (mbox o Maildir) un mensaje cifrado con OpenPGP?
cifrado_en_buzon() { grep -lsq -- "-----BEGIN PGP MESSAGE-----" "/var/mail/$1" "/home/$1/Maildir/cur/"* "/home/$1/Maildir/new/"* 2>/dev/null; }
orden_restricciones() {   # check_policy_service de SPF después de permit_sasl_authenticated
    local r; r="$(pc smtpd_recipient_restrictions | tr ',' ' ')"
    [[ "$r" =~ permit_sasl_authenticated.*check_policy_service[[:space:]]+[^[:space:]]*policyd-spf ]]
}

# --- Comprobaciones del cliente ----------------------------------------------
# Código de la respuesta final de una sesión SMTP con swaks: el primer error, o
# el 250 que da el servidor al aceptar el mensaje (con TLS, swaks marca las
# respuestas con <~ en lugar de <-)
smtp_salida() { swaks --server "$MAIL" --suppress-data --timeout 30 "$@" 2>&1; }
# Asunto codificado según MIME (RFC 2047, encoded-word): una cabecera no puede llevar
# tildes tal cual; sin codificar, algunos clientes (Roundcube) las muestran mal.
asunto() { printf '=?UTF-8?B?%s?=' "$(printf '%s' "$1" | base64 -w0)"; }

smtp_codigo() {
    local salida
    salida="$(smtp_salida "$@")"
    if grep -qE '^<(~\*|\*\*) +[0-9]{3}' <<< "$salida"; then
        grep -E '^<(~\*|\*\*) +[0-9]{3}' <<< "$salida" | head -n 1 | awk '{print $2}'
    elif grep -qE '^<[-~] +250 2\.0\.0' <<< "$salida"; then
        echo 250
    elif grep -q 'did not advertise authentication' <<< "$salida"; then
        echo SINAUTH
    else
        echo 000
    fi
}
smtp_texto() { smtp_salida "$@" | grep -E '^<(~\*|\*\*) +[0-9]{3}' | head -n 1; }
verifica()  { openssl s_client -connect "$SRV:$1" -servername "$MAIL" -verify_hostname "$MAIL" "${@:2}" </dev/null 2>/dev/null | grep -q 'Verify return code: 0 (ok)'; }
cerrado()   { ! timeout 5 bash -c "exec 3<>/dev/tcp/$SRV/$1" 2>/dev/null; }
ehlo_25()   { swaks --server "$MAIL" --quit-after EHLO --timeout 15 2>/dev/null | sed -nE 's/^<- +//p'; }
AUTH1=(--auth LOGIN --auth-user "$USUARIO1" --auth-password "${CLAVE1:-}")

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

echo "INFORME DE COMPROBACIÓN - T5.2 Correo seguro: TLS, autenticación, SPF y OpenPGP"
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
    seccion "Parte guiada: certificado"
    comprobar "Existe el certificado $CERT" test -s "$CERT"
    comprobar "El certificado incluye $MAIL en el SAN" en_san "$(san_de "$CERT")" "$MAIL"
    comprobar "El certificado está firmado por tu CA (no es autofirmado)" firmado_por_ca "$CERT"
    comprobar "La clave privada solo la lee root (600)" permisos "$CLAVE_PRIV" 'root:root 600'
    comprobar "srv confía en tu CA (el certificado se verifica con los del sistema)" bash -c 'openssl verify -CApath /etc/ssl/certs "$1" | grep -q ": OK$"' _ "$CERT"

    seccion "Parte guiada: Dovecot"
    comprobar "Dovecot está en marcha" systemctl is-active --quiet dovecot
    comprobar "TLS obligatorio (ssl = required)" igual "$(dc ssl)" "required"
    comprobar "Sin contraseñas en claro (auth_allow_cleartext = no)" igual "$(dc auth_allow_cleartext)" "no"
    comprobar "Dovecot usa el certificado de la CA" bash -c 'doveconf -n 2>/dev/null | grep -qE "cert_file = $1$"' _ "$CERT"
    comprobar "Dovecot escucha en 993 (IMAPS) y 995 (POP3S)" bash -c "$(declare -f escucha); escucha 993 && escucha 995"
    comprobar "Existe el socket de autenticación para Postfix" test -S /var/spool/postfix/private/auth

    seccion "Parte guiada: Postfix"
    comprobar "Postfix está en marcha" systemctl is-active --quiet postfix
    comprobar "Postfix usa el certificado de la CA (smtpd_tls_cert_file)" igual "$(pc smtpd_tls_cert_file)" "$CERT"
    comprobar "AUTH solo con TLS (smtpd_tls_auth_only = yes)" igual "$(pc smtpd_tls_auth_only)" "yes"
    comprobar "SASL delegado en Dovecot (smtpd_sasl_type = dovecot, private/auth)" igual "$(pc smtpd_sasl_type) $(pc smtpd_sasl_path)" "dovecot private/auth"
    comprobar "El relé no autorizado se rechaza (reject_unauth_destination)" bash -c '[[ "$1" == *reject_unauth_destination* && "$1" != *defer_unauth_destination* ]]' _ "$(pc smtpd_relay_restrictions)"
    comprobar "Puerto 587: TLS obligatorio (submission, encrypt)" igual "$(pcm submission/inet/smtpd_tls_security_level)" "encrypt"
    comprobar "Puerto 465: TLS implícito (submissions, wrappermode)" igual "$(pcm submissions/inet/smtpd_tls_wrappermode)" "yes"
    comprobar "Postfix escucha en 25, 465 y 587" bash -c "$(declare -f escucha); escucha 25 && escucha 465 && escucha 587"

    seccion "Parte guiada: cortafuegos"
    comprobar "El cortafuegos permite 587, 465, 993 y 995" bash -c "$(declare -f ufw_abre); ufw_abre 'Postfix Submission|587(/tcp)?' && ufw_abre 'Postfix SMTPS|465(/tcp)?' && ufw_abre 'Dovecot Secure IMAP|993(/tcp)?' && ufw_abre 'Dovecot Secure POP3|995(/tcp)?'"
    comprobar "El cortafuegos ya no permite IMAP (143) ni POP3 (110) sin cifrar" bash -c "$(declare -f ufw_abre); ! ufw_abre 'Dovecot IMAP|143(/tcp)?' && ! ufw_abre 'Dovecot POP3|110(/tcp)?'"

    seccion "Parte guiada: pruebas y clientes (registro)"
    comprobar "Un intento de relé se ha rechazado con 554" en_log "NOQUEUE: reject: RCPT from .*: 554 5\.7\.1 .*Relay access denied"
    comprobar "Envío autenticado por el 587 (postfix/submission, sasl_username)" en_log "postfix/submission/smtpd.*sasl_username="
    comprobar "Envío autenticado por el 465 (postfix/submissions, sasl_username)" en_log "postfix/submissions/smtpd.*sasl_username="
    comprobar "Alguna cuenta ha entrado por IMAP con TLS desde otro equipo" bash -c 'grep -E "imap-login: Logged in: .*, TLS," "$1" | grep -vE "rip=(127\.0\.0\.1|::1|$2)," | grep -q .' _ "$LOG" "$SRV"
    comprobar "Roundcube usa IMAPS con el nombre del certificado" igual "$(rc_opcion imap_host)" "ssl://$MAIL:993"
    comprobar "Roundcube envía por el 587 con STARTTLS y autenticación" igual "$(rc_opcion smtp_host) $(rc_opcion smtp_user)" "tls://$MAIL:587 %u"
    comprobar "El webmail ha enviado un mensaje autenticado por el 587" en_log "postfix/submission/smtpd.*client=[^ ]*\[($SRV|127\.0\.0\.1)\].*sasl_username="
    comprobar "El webmail se sirve por HTTPS con el certificado de $MAIL" bash -c 'grep -qE "^[[:space:]]*SSLCertificateFile[[:space:]]+$2" "$1" && apache2ctl -S 2>/dev/null | grep -q "port 443 namevhost $3 "' _ "$SITIO" "$CERT" "$MAIL"

    seccion "Parte guiada: diagnóstico (registro)"
    comprobar "Postfix ha registrado una autenticación fallida (SASL ... failed)" en_log "SASL (LOGIN|PLAIN) authentication failed"
    comprobar "Dovecot ha registrado una autenticación fallida (auth_failed)" en_log "imap-login: .*auth_failed"
    comprobar "Conexión TLS cerrada sin autenticar (nombre del certificado, apartado 9.2)" en_log "no auth attempts in [0-9]+ secs\).*TLS"

    seccion "Parte guiada: OpenPGP"
    comprobar "El buzón de $USUARIO2 contiene un mensaje cifrado con OpenPGP" cifrado_en_buzon "$USUARIO2"

    seccion "Reto R1: comprobación SPF"
    comprobar "R1: hay un servicio de políticas SPF en master.cf" bash -c 'postconf -M 2>/dev/null | grep -qE "policyd-spf"'
    comprobar "R1: la comprobación SPF va después de permit_sasl_authenticated" orden_restricciones
    comprobar "R1: el registro recoge un rechazo por SPF (SPF fail)" en_log "policyd-spf.*(SPF fail|Message rejected due to: SPF fail)"
    comprobar "R1: los mensajes aceptados llevan Received-SPF" en_log "policyd-spf.*prepend Received-SPF"

    seccion "Ampliación (optativa)"
    ampliacion "A1: OpenDKIM está en marcha y conectado a Postfix (smtpd_milters)" bash -c 'systemctl is-active --quiet opendkim && [[ "$1" == *opendkim* || "$1" == *8891* ]]' _ "$(pc smtpd_milters)"
    ampliacion "A1: OpenDKIM ha firmado un mensaje (s=mail, d=$D)" en_log "DKIM-Signature field added \(s=mail, d=$D\)"
    ampliacion "A1: la clave pública está publicada en mail._domainkey.$D" bash -c 'dig +short TXT "mail._domainkey.$1" | grep -q "v=DKIM1"' _ "$D"
    ampliacion "A2: Postfix consulta la lista negra bl.$D" bash -c '[[ "$1" == *"reject_rbl_client bl.$2"* ]]' _ "$(pc smtpd_recipient_restrictions)" "$D"
    ampliacion "A2: el registro recoge un rechazo de la lista negra" en_log "blocked using bl\.$D"

    seccion "Evidencias"
    evidencia "Certificado" openssl x509 -in "$CERT" -noout -subject -issuer -dates -ext subjectAltName
    evidencia "Permisos de la clave privada" ls -l "$CLAVE_PRIV"
    evidencia "Configuración de Dovecot (fragmento)" bash -c "doveconf -n | grep -E '^ssl|cert_file|key_file|auth_|cleartext|unix_listener /var/spool'"
    evidencia "Fichero 99-sri.conf de Dovecot" sin_comentarios /etc/dovecot/conf.d/99-sri.conf
    evidencia "Configuración de Postfix (TLS, SASL y restricciones)" bash -c "postconf -n | grep -E 'tls|sasl|restrictions|milter|policyd'"
    evidencia "Servicios de master.cf (smtp, submission, submissions, policyd-spf)" bash -c "postconf -M -f | grep -A6 -E '^(smtp|submission|submissions|policyd-spf) '"
    evidencia "Puertos a la escucha" bash -c "ss -tlnp | grep -E ':(25|110|143|465|587|993|995|443) '"
    evidencia "Cortafuegos" ufw status
    evidencia "Configuración de Roundcube (sin des_key)" bash -c "grep -E '^[[:space:]]*\\\$config' '$RCCONF' | grep -v des_key"
    evidencia "Sitio del webmail" sin_comentarios "$SITIO"
    evidencia "Autenticaciones y rechazos (registro)" bash -c "grep -E 'sasl_username=|authentication failed|NOQUEUE: reject|auth_failed|no auth attempts|blocked using' '$LOG' | sed -E 's/^([^ ]+) [^ ]+ /\\1 /; s/, session=.*//' | tail -n 20"
    evidencia "Decisiones SPF (registro)" bash -c "grep -E 'policyd-spf' '$LOG' | sed -E 's/^([^ ]+) [^ ]+ /\\1 /' | tail -n 6"
    evidencia "Firmas DKIM (registro, ampliación A1)" bash -c "grep -E 'opendkim.*DKIM-Signature field added' '$LOG' | sed -E 's/^([^ ]+) [^ ]+ /\\1 /' | tail -n 3"
    evidencia "Clave DKIM publicada (ampliación A1)" dig +short TXT "mail._domainkey.$D"
fi

# =============================================================================
if [[ "$MODO" == "cliente" ]]; then
    seccion "Parte guiada: certificados y puertos"
    comprobar "IMAPS (993): certificado de $MAIL de confianza para este equipo" verifica 993
    comprobar "SMTPS (465): certificado de $MAIL de confianza" verifica 465
    comprobar "Submission (587) con STARTTLS: certificado de $MAIL de confianza" verifica 587 -starttls smtp
    comprobar "IMAP (143) sin cifrar cerrado desde la red" cerrado 143
    comprobar "POP3 (110) sin cifrar cerrado desde la red" cerrado 110
    EHLO25="$(ehlo_25)"
    comprobar "El puerto 25 ofrece STARTTLS" bash -c 'grep -q "^250[- ]STARTTLS" <<< "$1"' _ "$EHLO25"
    comprobar "El puerto 25 no ofrece AUTH sin cifrar" bash -c '! grep -q "^250[- ]AUTH" <<< "$1"' _ "$EHLO25"

    seccion "Parte guiada: control del envío"
    comprobar "Relé por el 25 sin autenticar: rechazado (554 Relay access denied)" bash -c '[[ "$1" == *554*"Relay access denied"* ]]' _ "$(smtp_texto --from "falso@ejemplo.org" --to "victima-$RANDOM@ejemplo.com")"
    comprobar "587 sin autenticar: rechazado (554)" igual "$(smtp_codigo --port 587 --tls --from "$USUARIO1@$D" --to "$USUARIO2@$D")" "554"
    comprobar "587 sin TLS: el servidor no ofrece AUTH" igual "$(smtp_codigo --port 587 "${AUTH1[@]}" --from "$USUARIO1@$D" --to "$USUARIO2@$D")" "SINAUTH"
    comprobar "587 con TLS y autenticación: aceptado (250)" igual "$(smtp_codigo --port 587 --tls "${AUTH1[@]}" --from "$USUARIO1@$D" --to "$USUARIO2@$D" --header "Subject: $(asunto "Comprobación T5.2 (587) de $NOMBRE")")" "250"
    comprobar "465 con TLS implícito y autenticación: aceptado (250)" igual "$(smtp_codigo --port 465 --tls-on-connect "${AUTH1[@]}" --from "$USUARIO1@$D" --to "$USUARIO2@$D" --header "Subject: $(asunto "Comprobación T5.2 (465) de $NOMBRE")")" "250"
    comprobar "Contraseña incorrecta: rechazada (535)" igual "$(smtp_codigo --port 587 --tls --auth LOGIN --auth-user "$USUARIO1" --auth-password "incorrecta-$RANDOM" --from "$USUARIO1@$D" --to "$USUARIO2@$D")" "535"

    seccion "Parte guiada: IMAPS y webmail"
    comprobar "$USUARIO1 entra por IMAPS (993) sin -k" bash -c 'curl -s -m 15 "imaps://$1/" -u "$2" | grep -q INBOX' _ "$MAIL" "$USUARIO1:$CLAVE1"
    comprobar "http://$MAIL/ redirige a https://$MAIL/" bash -c '[[ "$(curl -s -o /dev/null -m 15 -w "%{http_code} %{redirect_url}" "http://$1/")" == "301 https://$1/" ]]' _ "$MAIL"
    comprobar "El webmail responde por HTTPS con un certificado de confianza" bash -c 'curl -s -m 15 "https://$1/" | grep -q rcmloginuser' _ "$MAIL"

    seccion "Reto R1: comprobación SPF"
    R1="$(smtp_texto --from "$USUARIO1@$D" --to "$USUARIO2@$D" --header "Subject: $(asunto "Falso (R1)")")"
    comprobar "R1: un mensaje de $USUARIO1@$D enviado por el 25 desde aquí se rechaza (SPF fail, o lista negra de la A2)" bash -c '[[ "$1" == *550*"SPF fail"* || "$1" == *554*"blocked using"* ]]' _ "$R1"

    seccion "Ampliación (optativa)"
    A2="$(smtp_texto --from "alguien@ejemplo.org" --to "$USUARIO2@$D")"
    ampliacion "A2: este equipo está en la lista negra: el 25 lo rechaza (554 blocked using bl.$D)" bash -c '[[ "$1" == *554*"blocked using bl.$2"* ]]' _ "$A2" "$D"
    ampliacion "A2: la lista negra responde 127.0.0.2 para la IP de este equipo" bash -c 'ip="$(ip -4 -o route get "$1" | grep -oE "src [0-9.]+" | cut -d" " -f2)"; r="$(awk -F. "{print \$4\".\"\$3\".\"\$2\".\"\$1}" <<< "$ip")"; dig +short "$r.bl.$2" | grep -qx 127.0.0.2' _ "$SRV" "$D"

    seccion "Evidencias"
    evidencia "Certificado de IMAPS (993)" bash -c "openssl s_client -connect $SRV:993 -servername $MAIL </dev/null 2>/dev/null | grep -E 'subject=|issuer=|Verify return code'"
    evidencia_texto "Extensiones del puerto 25" "$EHLO25"
    evidencia "Extensiones del 587 tras STARTTLS" bash -c "swaks --server $MAIL --port 587 --tls --quit-after AUTH --timeout 15 2>/dev/null | grep -E '^<~ +250'"
    evidencia "Rechazo del relé" smtp_texto --from falso@ejemplo.org --to victima@ejemplo.com
    evidencia "Rechazo del 587 sin autenticar" smtp_texto --port 587 --tls --from "$USUARIO1@$D" --to "$USUARIO2@$D"
    evidencia_texto "Rechazo del reto R1 (o de la lista negra)" "$R1"
    evidencia_texto "Respuesta por el 25 de un dominio ajeno (ampliación A2)" "${A2:-(aceptado)}"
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
