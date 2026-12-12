#!/usr/bin/env bash
# =============================================================================
# comprobar-mensajeria.sh - Comprobación de la práctica T5.3 (XMPP y listas de distribución)
# Servicios de Red e Internet - 2.º ASIR
#
# Uso:
#   En el servidor (srv):     sudo bash comprobar-mensajeria.sh srv
#   En un cliente de la LAN:  bash comprobar-mensajeria.sh cliente
#
# Genera un informe de texto (informe-T5.3-...txt) que se entrega en Aules.
# El script NO cambia la configuración de los equipos: solo consulta y comprueba.
# En el modo cliente envía un mensaje autenticado a la lista de anuncios desde la
# segunda cuenta (la lista debe rechazarlo) y busca el aviso en su buzón.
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
pedir XMPP1    "Primera cuenta XMPP (sin dominio)" "ana"
pedir XMPP2    "Segunda cuenta XMPP (sin dominio)" "luis"
if [[ "$MODO" == "cliente" ]]; then
    pedir ROUTER "IP del router (resolutor Unbound)" "10.0.0.1"
    # La contraseña solo se usa para las pruebas: no se escribe en el informe
    pedir_secreto CLAVE2 "Contraseña de $USUARIO2 (no se muestra ni se guarda)"
    OCULTAR="$CLAVE2"
fi

D="${APELLIDO}.test"
MAIL="mail.$D"
# Prosody guarda los datos de cada dominio en un directorio con los puntos codificados (%2e)
DATOS="/var/lib/prosody/${D//./%2e}"
PCERT="/etc/prosody/certs/$D.crt"
PKEY="/etc/prosody/certs/$D.key"
PLOG="/var/log/prosody/prosody.log"
LISTAS="/var/spool/mlmmj"

INFORME="informe-T5.3-${MODO}-${APELLIDO}-$(date +%Y%m%d-%H%M).txt"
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
sin_comentarios() { grep -vE '^[[:space:]]*(#|--|$)' "$@"; }
escucha()   { ss -tlnH "sport = :$1" 2>/dev/null | grep -q .; }
en_log()    { grep -qE "$1" "$2" 2>/dev/null; }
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
pconf()     { sin_comentarios /etc/prosody/prosody.cfg.lua /etc/prosody/conf.d/*.cfg.lua 2>/dev/null; }
cuenta()    { test -f "$DATOS/accounts/$1.dat"; }
suscripcion_mutua() { grep -A1 "\"$2@$D\"" "$DATOS/roster/$1.dat" 2>/dev/null | grep -q '"both"'; }
lista()     { echo "$LISTAS/$1"; }
suscrito()  { /usr/bin/mlmmj-list -L "$(lista "$1")" 2>/dev/null | grep -qxF "$2"; }
control()   { test -e "$(lista "$1")/control/$2"; }
archivados() { find "$(lista "$1")/archive" -type f 2>/dev/null | wc -l; }
# Todos los mensajes del archivo de la lista son de esa dirección (From:)
solo_de()   { local f n=0; for f in "$(lista "$1")"/archive/*; do [[ -f "$f" ]] || continue; n=$((n + 1)); grep -m1 -i '^From:' "$f" | grep -qi "$2" || return 1; done; [[ $n -gt 0 ]]; }
alias_lista() { grep -qE "^$1:[[:space:]]*\"\|/usr/bin/mlmmj-receive -L $LISTAS/$1/?\"" /etc/aliases 2>/dev/null; }
# Algún buzón del servidor (mbox o Maildir) contiene el aviso «Post to <lista>@dominio denied»
aviso_rechazo() { grep -rqsE "Post.to.$1(@|=40)${D//./\\.}.denied" /var/mail/ /home/*/Maildir/ 2>/dev/null; }

# --- Comprobaciones del cliente ----------------------------------------------
srv_de()    { dig +short +tries=1 +time=3 "$@" 2>/dev/null; }
tls_xmpp()  { openssl s_client -connect "$1:5222" -starttls xmpp -xmpphost "$D" -verify_hostname "$D" </dev/null 2>/dev/null; }
# Asunto codificado según MIME (RFC 2047, encoded-word): una cabecera no puede llevar
# tildes tal cual; sin codificar, algunos clientes (Roundcube) las muestran mal.
asunto() { printf '=?UTF-8?B?%s?=' "$(printf '%s' "$1" | base64 -w0)"; }

smtp_codigo() {
    local salida
    salida="$(swaks --server "$MAIL" --suppress-data --timeout 30 "$@" 2>&1)"
    if grep -qE '^<(~\*|\*\*) +[0-9]{3}' <<< "$salida"; then
        grep -E '^<(~\*|\*\*) +[0-9]{3}' <<< "$salida" | head -n 1 | awk '{print $2}'
    elif grep -qE '^<[-~] +250 2\.0\.0' <<< "$salida"; then
        echo 250
    else
        echo 000
    fi
}
# Número de mensajes del buzón cuyo asunto contiene un texto (IMAPS)
imap_buscar() { curl -s -m 20 "imaps://$MAIL/INBOX" -u "$USUARIO2:$CLAVE2" -X "SEARCH SUBJECT \"$1\"" 2>/dev/null | grep -oE '[0-9]+' | wc -l; }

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

echo "INFORME DE COMPROBACIÓN - T5.3 Mensajería instantánea con XMPP y listas de distribución"
echo "Alumno/a:  $NOMBRE"
echo "Dominio:   $D"
echo "Modo:      $MODO"
echo "Equipo:    $(hostname)"
echo "Fecha:     $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "Usuario:   $(id -un)"
echo "Sistema:   $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
echo "IPv4:      $(ip -4 -br addr 2>/dev/null | awk '$1 != "lo" {printf "%s %s  ", $1, $3}')"
echo "Cuentas:   correo $USUARIO1, $USUARIO2; XMPP $XMPP1@$D, $XMPP2@$D"

# =============================================================================
if [[ "$MODO" == "srv" ]]; then
    seccion "Parte guiada: Prosody"
    comprobar "Prosody está en marcha" systemctl is-active --quiet prosody
    comprobar "La configuración no tiene errores (prosodyctl check config)" bash -c 'prosodyctl check config 2>&1 | grep -q "All checks passed"'
    comprobar "Dominio activo: VirtualHost \"$D\" en conf.d" bash -c 'grep -qE "^[[:space:]]*VirtualHost[[:space:]]+\"$1\"" /etc/prosody/conf.d/*.cfg.lua' _ "$D"
    comprobar "Salas de chat: Component \"conference.$D\" \"muc\"" bash -c 'grep -qE "^[[:space:]]*Component[[:space:]]+\"conference\.$1\"[[:space:]]+\"muc\"" /etc/prosody/conf.d/*.cfg.lua' _ "$D"
    comprobar "Historial de las salas (muc_mam)" bash -c 'grep -qE "muc_mam" /etc/prosody/conf.d/*.cfg.lua'
    comprobar "El registro desde los clientes sigue desactivado" bash -c '! grep -qE "^[[:space:]]*allow_registration[[:space:]]*=[[:space:]]*true" /etc/prosody/prosody.cfg.lua /etc/prosody/conf.d/*.cfg.lua'
    comprobar "Prosody escucha en 5222 (clientes) y 5269 (servidores)" bash -c "$(declare -f escucha); escucha 5222 && escucha 5269"
    comprobar "El cortafuegos permite el 5222" ufw_abre "5222(/tcp)?"

    seccion "Parte guiada: certificado"
    comprobar "Existe el certificado $PCERT" test -s "$PCERT"
    comprobar "El SAN incluye $D, conference.$D y xmpp.$D" bash -c "$(declare -f en_san); s=\"\$1\"; en_san \"\$s\" \"$D\" && en_san \"\$s\" \"conference.$D\" && en_san \"\$s\" \"xmpp.$D\"" _ "$(san_de "$PCERT")"
    comprobar "El certificado está firmado por tu CA" firmado_por_ca "$PCERT"
    comprobar "La clave privada es de root:prosody con permisos 640" permisos "$PKEY" 'root:prosody 640'
    comprobar "prosodyctl check certs no encuentra problemas" bash -c 'prosodyctl check certs 2>&1 | grep -q "All checks passed"'

    seccion "Parte guiada: cuentas y clientes"
    comprobar "Existen las cuentas $XMPP1@$D y $XMPP2@$D" bash -c "$(declare -f cuenta); DATOS='$DATOS'; cuenta '$XMPP1' && cuenta '$XMPP2'"
    comprobar "$XMPP1 y $XMPP2 han iniciado sesión (Authenticated as)" bash -c 'grep -q "Authenticated as $1@" "$3" && grep -q "Authenticated as $2@" "$3"' _ "$XMPP1" "$XMPP2" "$PLOG"
    comprobar "Las sesiones de los clientes van cifradas (Stream encrypted ... TLS)" en_log "c2s.*Stream encrypted \(TLSv1\.[23]" "$PLOG"
    comprobar "Suscripción mutua a la presencia entre $XMPP2 y $XMPP1 (both)" bash -c "$(declare -f suscripcion_mutua); DATOS='$DATOS'; D='$D'; suscripcion_mutua '$XMPP2' '$XMPP1'"
    comprobar "Alguien ha entrado en la sala sistemas@conference.$D (marcadores de Gajim)" bash -c 'grep -rqs "sistemas@conference\.$1" "$2"/pep_urn%3axmpp%3abookmarks%3a1/' _ "$D" "$DATOS"

    seccion "Parte guiada: lista alumnos (mlmmj)"
    comprobar "Existe la lista alumnos (propietario $USUARIO1@$D)" bash -c 'grep -qxF "$1@$2" "$3/alumnos/control/owner"' _ "$USUARIO1" "$D" "$LISTAS"
    comprobar "El alias alumnos entrega a mlmmj-receive" alias_lista alumnos
    comprobar "La base de datos de alias está al día (newaliases)" bash -c '[[ ! /etc/aliases -nt /etc/aliases.db ]]'
    comprobar "La lista es de nobody (el usuario de los alias de Postfix)" bash -c '[[ "$(stat -c %U "$1/alumnos")" == nobody ]]' _ "$LISTAS"
    comprobar "$USUARIO2@$D está suscrito a alumnos" suscrito alumnos "$USUARIO2@$D"
    comprobar "Alta por correo con doble confirmación (confirmed subscription)" en_log "confirmed subscription" "$(lista alumnos)/mlmmj.operation.log"
    comprobar "La lista ha repartido algún mensaje (archivo)" bash -c '[[ "$(find "$1/alumnos/archive" -type f | wc -l)" -ge 1 ]]' _ "$LISTAS"
    comprobar "Prefijo en el asunto (control/prefix)" control alumnos prefix
    comprobar "Cabeceras de lista (List-Id en control/customheaders)" bash -c 'grep -qi "^List-Id:" "$1/alumnos/control/customheaders"' _ "$LISTAS"
    comprobar "Solo escriben los suscriptores (control/subonlypost)" control alumnos subonlypost
    comprobar "La lista ha rechazado un mensaje de alguien no suscrito" aviso_rechazo alumnos

    seccion "Reto R1: lista de anuncios avisos"
    comprobar "R1: existe la lista avisos y su alias" bash -c "$(declare -f alias_lista); LISTAS='$LISTAS'; test -d '$LISTAS/avisos' && alias_lista avisos"
    comprobar "R1: $USUARIO1 y $USUARIO2 están suscritos" bash -c "$(declare -f lista suscrito); LISTAS='$LISTAS'; suscrito avisos '$USUARIO1@$D' && suscrito avisos '$USUARIO2@$D'"
    comprobar "R1: solo escriben los moderadores (modonlypost) y $USUARIO1 lo es" bash -c 'test -e "$1/avisos/control/modonlypost" && grep -qxF "$2" "$1/avisos/control/moderators"' _ "$LISTAS" "$USUARIO1@$D"
    comprobar "R1: sin altas por correo (closedlist)" control avisos closedlist
    comprobar "R1: la lista ha repartido mensajes y todos son de $USUARIO1" solo_de avisos "$USUARIO1@$D"
    comprobar "R1: la lista ha rechazado un mensaje (aviso de denegación)" aviso_rechazo avisos

    seccion "Ampliación (optativa)"
    ampliacion "A1: federación con sede2.$D completada (s2s)" en_log "s2s connection $D->sede2\.$D complete" "$PLOG"
    ampliacion "A1: el servidor de sede2.$D se ha conectado a este (s2s entrante)" en_log "s2s connection sede2\.$D->$D complete" "$PLOG"
    ampliacion "A2: alumnos modera las altas (submod) y las admite por correo (sin closedlist)" bash -c 'test -e "$1/alumnos/control/submod" && test ! -e "$1/alumnos/control/closedlist"' _ "$LISTAS"
    ampliacion "A2: el propietario ha aprobado un alta (permitted)" en_log "permitted" "$(lista alumnos)/mlmmj.operation.log"

    seccion "Evidencias"
    evidencia "Versión de Prosody" bash -c "prosodyctl about 2>/dev/null | head -n 1"
    evidencia "Configuración global (opciones relevantes)" bash -c "grep -nE '^[[:space:]]*(admins|allow_registration|c2s_require_encryption|s2s_secure_auth|authentication|unbound|external_addresses|--VirtualHost|VirtualHost)' /etc/prosody/prosody.cfg.lua"
    evidencia "Dominios activos (conf.d)" bash -c "for f in /etc/prosody/conf.d/*.cfg.lua; do echo \"## \$f\"; grep -vE '^[[:space:]]*(--|$)' \"\$f\"; done"
    evidencia "Certificado XMPP" openssl x509 -in "$PCERT" -noout -subject -issuer -dates -ext subjectAltName
    evidencia "Cuentas del dominio" bash -c "ls '$DATOS/accounts/' 2>/dev/null | sed 's/\.dat$//'"
    evidencia "Contactos de $XMPP2 (roster)" cat "$DATOS/roster/$XMPP2.dat"
    evidencia "Sesiones de clientes ahora mismo" prosodyctl shell "c2s:show()"
    evidencia "Conexiones entre servidores ahora mismo (ampliación A1)" prosodyctl shell "s2s:show()"
    evidencia "Registro de Prosody (autenticaciones, TLS y s2s)" bash -c "grep -E 'Authenticated as|Stream encrypted|s2s connection' '$PLOG' | tail -n 12"
    evidencia "Puertos y cortafuegos" bash -c "ss -tlnp | grep -E ':(5222|5269) '; ufw status | grep -E '52(22|69)'"
    for l in alumnos avisos; do
        if [[ -d "$(lista "$l")" ]]; then
            evidencia "Lista $l: suscriptores" /usr/bin/mlmmj-list -L "$(lista "$l")"
            evidencia "Lista $l: ficheros de control" bash -c "cd '$(lista "$l")/control' && for f in *; do printf '%s: %s\n' \"\$f\" \"\$(tr '\n' ' ' < \"\$f\")\"; done"
            evidencia "Lista $l: remitentes del archivo" bash -c "for f in '$(lista "$l")'/archive/*; do grep -m1 -i '^From:' \"\$f\"; done 2>/dev/null | sort | uniq -c"
            evidencia "Lista $l: registro de operaciones" tail -n 6 "$(lista "$l")/mlmmj.operation.log"
        fi
    done
    evidencia "Alias de las listas" bash -c "grep -E 'mlmmj' /etc/aliases"
fi

# =============================================================================
if [[ "$MODO" == "cliente" ]]; then
    seccion "Parte guiada: DNS"
    comprobar "SRV _xmpp-client._tcp.$D -> puerto 5222 de xmpp.$D" bash -c '[[ "$1" == *"5222 xmpp.$2."* ]]' _ "$(srv_de "_xmpp-client._tcp.$D" SRV)" "$D"
    comprobar "SRV _xmpp-server._tcp.$D -> puerto 5269 de xmpp.$D" bash -c '[[ "$1" == *"5269 xmpp.$2."* ]]' _ "$(srv_de "_xmpp-server._tcp.$D" SRV)" "$D"
    comprobar "xmpp.$D -> $SRV" bash -c '[[ "$(dig +short "xmpp.$1" | tail -n 1)" == "$2" ]]' _ "$D" "$SRV"
    comprobar "conference.$D resuelve" bash -c '[[ -n "$(dig +short "conference.$1")" ]]' _ "$D"

    seccion "Parte guiada: servidor XMPP"
    TLS="$(tls_xmpp "xmpp.$D")"
    comprobar "El 5222 negocia STARTTLS y el certificado es de confianza (Verify return code: 0)" bash -c 'grep -q "Verify return code: 0 (ok)" <<< "$1"' _ "$TLS"
    comprobar "El certificado del 5222 está emitido por tu CA (no es autofirmado)" bash -c 's="$(grep -m1 "^subject=" <<< "$1")"; i="$(grep -m1 "^issuer=" <<< "$1")"; [[ -n "$i" && "${s#subject=}" != "${i#issuer=}" ]]' _ "$TLS"

    seccion "Reto R1: lista de anuncios"
    ANTES="$(imap_buscar "Post to avisos")"
    R1="$(smtp_codigo --port 587 --tls --auth LOGIN --auth-user "$USUARIO2" --auth-password "$CLAVE2" --from "$USUARIO2@$D" --to "avisos@$D" --header "Subject: $(asunto "Comprobación R1 de $NOMBRE")" --body "Prueba del script: no debería repartirse.")"
    comprobar "R1: el servidor acepta el mensaje de $USUARIO2 para avisos@ (250)" igual "$R1" "250"
    DESPUES="$ANTES"
    for _ in 1 2 3 4 5 6; do
        sleep 5
        DESPUES="$(imap_buscar "Post to avisos")"
        [[ "$DESPUES" -gt "$ANTES" ]] && break
    done
    comprobar "R1: $USUARIO2 recibe el aviso de que su mensaje ha sido rechazado (denied)" bash -c '[[ "$1" -gt "$2" ]]' _ "$DESPUES" "$ANTES"

    seccion "Evidencias"
    evidencia "Registros SRV y A" bash -c "dig _xmpp-client._tcp.$D SRV +noall +answer; dig _xmpp-server._tcp.$D SRV +noall +answer; dig xmpp.$D +noall +answer; dig conference.$D +noall +answer"
    evidencia_texto "Certificado del 5222 (STARTTLS)" "$(grep -E 'subject=|issuer=|Verify return code' <<< "$TLS")"
    evidencia_texto "Avisos de rechazo de avisos@ en el buzón de $USUARIO2 (antes / después)" "$ANTES / $DESPUES"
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
