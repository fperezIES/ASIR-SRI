#!/usr/bin/env bash
# =============================================================================
# comprobar-sftp.sh - Comprobación de la práctica T4.1 (SFTP con OpenSSH)
# Servicios de Red e Internet - 2.º ASIR
#
# Uso:
#   En el servidor (srv):     sudo bash comprobar-sftp.sh srv
#   En un cliente de la LAN:  bash comprobar-sftp.sh cliente   (sin sudo: con tu usuario)
#
# Genera un informe de texto (informe-T4.1-...txt) que se entrega en Aules.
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
if [[ "$MODO" == "cliente" && $EUID -eq 0 ]]; then
    echo "En el modo cliente, ejecuta el script con tu usuario (sin sudo): se comprueban tus claves."; exit 1
fi
for orden in ssh ssh-keygen; do
    if ! command -v "$orden" >/dev/null 2>&1; then
        echo "Falta la orden $orden. Instálala con: sudo apt install -y openssh-client"; exit 1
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
pedir SRV           "IP de srv (servidor SFTP)" "10.0.0.25"
pedir ADMIN         "Tu usuario de administración en srv" "${SUDO_USER:-$(id -un)}"
pedir SFTP_USUARIO  "Usuario solo SFTP del reto R1" "proveedor"
pedir COPIAS        "Usuario de las copias de la ampliación A1" "copias"
if [[ "$MODO" == "cliente" ]]; then
    pedir ROUTER "IP del router (resolutor Unbound)" "10.0.0.1"
    # La contraseña solo se usa para las pruebas: no se escribe en el informe
    pedir_secreto SFTP_CLAVE "Contraseña de $SFTP_USUARIO (no se muestra ni se guarda)"
fi

D="${APELLIDO}.test"
FTP="ftp.$D"

INFORME="informe-T4.1-${MODO}-${APELLIDO}-$(date +%Y%m%d-%H%M).txt"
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
    local titulo="$1"; shift
    printf '\n--- %s ---\n$ %s\n' "$titulo" "$*"
    "$@" 2>&1 | head -n 80
}

igual()    { [[ "$1" == "$2" ]]; }
contiene() { [[ "$1" == *"$2"* ]]; }
resuelve() { getent hosts "$1" 2>/dev/null | awk '{print $1; exit}'; }

# --- Comprobaciones del servidor ---------------------------------------------
# Configuración efectiva de sshd (para un usuario concreto si se indica)
efectiva()  { if [[ -n "${2:-}" ]]; then sshd -T -C "user=$2,host=cliente,addr=10.0.0.100" 2>/dev/null; else sshd -T 2>/dev/null; fi | awk -v k="$1" 'tolower($1) == k {sub(/^[^ ]+ /, ""); print}'; }
escucha()   { ss -tln 2>/dev/null | awk '{print $4}' | grep -qE ":$1\$"; }
ssh_activo() { systemctl is-active --quiet ssh.socket || systemctl is-active --quiet ssh; }
ufw_22()    { ufw status 2>/dev/null | grep -E '^(22|22/tcp|OpenSSH)[[:space:]]' | grep -qE 'ALLOW|LIMIT'; }
home_de()   { getent passwd "$1" | cut -d: -f6; }
clave_ed25519() { grep -qs '^ssh-ed25519 \|[ ,]ssh-ed25519 ' "$(home_de "$1")/.ssh/authorized_keys"; }
en_journal() { journalctl -u ssh -u ssh.socket --no-pager 2>/dev/null | grep -q "$1"; }
# Mensajes del núcleo de todos los arranques (-k solo mira el actual)
en_kernel()  { journalctl _TRANSPORT=kernel --no-pager 2>/dev/null | grep -q "$1"; }
del_grupo() { id -nG "$1" 2>/dev/null | tr ' ' '\n' | grep -qxF "$2"; }
jaula_segura() { [[ -d "$1" && "$(stat -c %U "$1")" == root ]] && ! find "$1" -maxdepth 0 -perm /022 | grep -q .; }
sub_del_usuario() { find "$1" -mindepth 1 -maxdepth 1 -type d -user "$2" 2>/dev/null | grep -q .; }
# Alguno de los grupos del usuario está en AllowGroups
permitidos() { local u; for u in "$@"; do permitido "$u" || return 1; done; }
no_permitido() { ! getent passwd "$1" >/dev/null || ! permitido "$1"; }
permitido() { local g; for g in $(efectiva allowgroups); do del_grupo "$1" "$g" && return 0; done; return 1; }
# Hay AllowGroups y el usuario no está en ninguno de sus grupos
excluido() { [[ -n "$(efectiva allowgroups)" ]] && no_permitido "$1"; }
sin_comentarios() { grep -vE '^[[:space:]]*(#|$)' "$@"; }

# --- Comprobaciones del cliente ----------------------------------------------
# Lo que muestra el servidor a un usuario antes de autenticarse: el aviso (Banner)
# y los métodos de autenticación que le ofrece («Permission denied (publickey)»)
antes_de_entrar() { ssh -o BatchMode=yes -o PreferredAuthentications=none -o ConnectTimeout=8 "$1@$FTP" true 2>&1; }
metodos()   { grep -o 'Permission denied ([^)]*)' <<< "$1" | tail -n 1; }
# Ejecuta ssh/sftp con contraseña sin pedirla en pantalla (SSH_ASKPASS)
con_clave() {
    local ap; ap="$(mktemp)"; printf '#!/bin/sh\nprintf "%%s\\n" "$SFTP_CLAVE"\n' > "$ap"; chmod 700 "$ap"
    SFTP_CLAVE="$SFTP_CLAVE" SSH_ASKPASS="$ap" SSH_ASKPASS_REQUIRE=force DISPLAY="${DISPLAY:-:0}" \
        setsid -w "$1" -o PubkeyAuthentication=no -o ConnectTimeout=8 "${@:2}" < "${ENTRADA:-/dev/null}" 2>&1
    rm -f "$ap"
}
sesion_sftp()  { local f; f="$(mktemp)"; printf 'pwd\nls\nls /etc\n' > "$f"; ENTRADA="$f" con_clave sftp "$SFTP_USUARIO@$FTP"; rm -f "$f"; }
sesion_ssh()   { con_clave ssh "$SFTP_USUARIO@$FTP" id; }
con_frase()    { [[ -f "$1" ]] && ! ssh-keygen -y -P '' -f "$1" >/dev/null 2>&1; }
sin_frase()    { [[ -f "$1" ]] && ssh-keygen -y -P '' -f "$1" >/dev/null 2>&1; }
huella_conocida() {   # la clave del servidor guardada en known_hosts es la que entrega ahora ($1)
    local guardada
    guardada="$(ssh-keygen -F "$FTP" -f ~/.ssh/known_hosts 2>/dev/null | grep -v '^#' | awk '$2 == "ssh-ed25519" {print $3}')"
    [[ -n "$guardada" && "$guardada" == "$(awk '{print $3}' <<< "$1")" ]]
}
temporizador() { systemctl list-timers --all --no-pager 2>/dev/null | grep -qE 'copia.*\.timer'; }
ultima_copia_ok() {
    local s; s="$(systemctl list-units --all --no-legend --no-pager 'copia*.service' 2>/dev/null | awk '{print $1}' | sed 's/^●//' | head -n 1)"
    [[ -n "$s" && "$(systemctl show -p Result --value "$s")" == success && "$(systemctl show -p ExecMainStartTimestampMonotonic --value "$s")" != 0 ]]
}
pausa() { sleep 7; }   # ufw limit (reto de la T3.1): más de 6 conexiones en 30 s se bloquean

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

echo "INFORME DE COMPROBACIÓN - T4.1 Gestión segura de ficheros con SFTP"
echo "Alumno/a:  $NOMBRE"
echo "Dominio:   $D"
echo "Modo:      $MODO"
echo "Equipo:    $(hostname)"
echo "Fecha:     $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "Usuario:   $(id -un)"
echo "Sistema:   $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
echo "IPv4:      $(ip -4 -br addr 2>/dev/null | awk '$1 != "lo" {printf "%s %s  ", $1, $3}')"
echo "Usuarios:  administración $ADMIN, solo SFTP $SFTP_USUARIO, copias $COPIAS"

# =============================================================================
if [[ "$MODO" == "srv" ]]; then
    JAULA="$(efectiva chrootdirectory "$SFTP_USUARIO")"; JAULA="${JAULA//%u/$SFTP_USUARIO}"

    seccion "Parte guiada: servicio"
    comprobar "SSH está en marcha (ssh.socket o ssh.service)" ssh_activo
    comprobar "Hay un proceso escuchando en el puerto 22" escucha 22
    comprobar "ufw permite SSH" ufw_22
    comprobar "SFTP disponible (Subsystem sftp)" bash -c '[[ -n "$1" ]]' _ "$(efectiva subsystem)"

    seccion "Parte guiada: autenticación con clave y endurecimiento"
    comprobar "$ADMIN tiene una clave Ed25519 en ~/.ssh/authorized_keys" clave_ed25519 "$ADMIN"
    comprobar "$ADMIN ha entrado con clave pública (journal)" en_journal "Accepted publickey for $ADMIN "
    comprobar "Contraseñas desactivadas (passwordauthentication no)" igual "$(efectiva passwordauthentication)" "no"
    comprobar "Teclado interactivo desactivado (kbdinteractiveauthentication no)" igual "$(efectiva kbdinteractiveauthentication)" "no"
    comprobar "root no puede entrar (permitrootlogin no)" igual "$(efectiva permitrootlogin)" "no"
    comprobar "El cambio está en sshd_config.d/ y se lee antes que 50-cloud-init.conf" bash -c 'f=$(grep -lisE "^[[:space:]]*PasswordAuthentication[[:space:]]+no" /etc/ssh/sshd_config.d/*.conf | head -n 1); [[ -n "$f" && "$(basename "$f")" < "50-cloud-init.conf" ]]'
    comprobar "$ADMIN tiene una copia de ~/proyecto (rsync)" test -s "$(home_de "$ADMIN")/proyecto/notas.txt"

    seccion "Parte guiada: diagnóstico"
    comprobar "El journal recoge una clave rechazada por permisos (bad ownership or modes)" en_journal 'bad ownership or modes'
    comprobar "El kernel recoge conexiones bloqueadas por ufw limit (UFW LIMIT BLOCK)" en_kernel 'UFW LIMIT BLOCK'

    seccion "Reto (obligatorio)"
    comprobar "R1: existe el grupo sftponly y $SFTP_USUARIO es miembro" del_grupo "$SFTP_USUARIO" sftponly
    comprobar "R1: $SFTP_USUARIO solo puede usar SFTP (ForceCommand internal-sftp)" igual "$(efectiva forcecommand "$SFTP_USUARIO")" "internal-sftp"
    comprobar "R1: $SFTP_USUARIO está enjaulado (ChrootDirectory)" bash -c '[[ -n "$1" && "$1" != none ]]' _ "$JAULA"
    comprobar "R1: la jaula ($JAULA) es de root y nadie más puede escribir en ella" jaula_segura "$JAULA"
    comprobar "R1: dentro de la jaula hay una carpeta propiedad de $SFTP_USUARIO" sub_del_usuario "$JAULA" "$SFTP_USUARIO"
    comprobar "R1: $SFTP_USUARIO puede entrar con contraseña (solo él)" igual "$(efectiva passwordauthentication "$SFTP_USUARIO")" "yes"
    comprobar "R1: $SFTP_USUARIO ha subido algún fichero" bash -c 'find "$1" -mindepth 2 -type f -user "$2" | grep -q .' _ "$JAULA" "$SFTP_USUARIO"

    seccion "Ampliación (optativa)"
    ampliacion "A1: la clave de $COPIAS está restringida (restrict y from=)" bash -c 'grep -qsE "from=\"[^\"]+\"" "$1" && grep -qsE "(^|,)restrict(,| )" "$1"' _ "$(home_de "$COPIAS")/.ssh/authorized_keys"
    ampliacion "A1: $COPIAS ha recibido la copia de proyecto/" test -s "$(home_de "$COPIAS")/proyecto/notas.txt"
    ampliacion "A1: $COPIAS ha entrado con clave pública (journal)" en_journal "Accepted publickey for $COPIAS "
    ampliacion "A2: AllowGroups limita quién entra por SSH" bash -c '[[ -n "$1" ]]' _ "$(efectiva allowgroups)"
    ampliacion "A2: $ADMIN puede seguir entrando (está en un grupo permitido)" permitido "$ADMIN"
    ampliacion "A2: $COPIAS y $SFTP_USUARIO también pueden entrar" permitidos "$COPIAS" "$SFTP_USUARIO"
    ampliacion "A2: con AllowGroups, un usuario normal (invitado) no puede entrar por SSH" excluido invitado
    ampliacion "A2: hay un aviso legal (Banner) con el nombre de tu servidor" bash -c 'b=$(sshd -T | awk "tolower(\$1)==\"banner\"{print \$2}"); [[ -n "$b" && "$b" != none ]] && grep -qiF "srv-$1" "$b"' _ "$APELLIDO"

    seccion "Evidencias"
    evidencia "Versión" ssh -V
    evidencia "Unidades de SSH" systemctl is-active ssh.socket ssh.service
    evidencia "Configuración efectiva (global)" bash -c "sshd -T | grep -Ei '^(port|passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication|permitrootlogin|allowgroups|banner|subsystem|x11forwarding) '"
    evidencia "Configuración efectiva para $SFTP_USUARIO" bash -c 'sshd -T -C "user=$1,host=cliente,addr=10.0.0.100" | grep -Ei "^(passwordauthentication|chrootdirectory|forcecommand|allowtcpforwarding|x11forwarding) "' _ "$SFTP_USUARIO"
    evidencia "Ficheros de sshd_config.d" ls -l /etc/ssh/sshd_config.d/
    for f in /etc/ssh/sshd_config.d/*.conf; do
        evidencia "$(basename "$f") (sin comentarios)" sin_comentarios "$f"
    done
    evidencia "Huellas de las claves del servidor" bash -c 'for k in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf "$k"; done'
    evidencia "Claves autorizadas de $ADMIN" ssh-keygen -lf "$(home_de "$ADMIN")/.ssh/authorized_keys"
    getent passwd "$COPIAS" >/dev/null && evidencia "Clave autorizada de $COPIAS (ampliación A1)" bash -c 'cut -c1-60 "$1"' _ "$(home_de "$COPIAS")/.ssh/authorized_keys"
    evidencia "Grupos" bash -c 'for u in "$@"; do id "$u"; done' _ "$ADMIN" "$SFTP_USUARIO" "$COPIAS"
    evidencia "Jaula de $SFTP_USUARIO" ls -laR "$JAULA"
    getent passwd "$COPIAS" >/dev/null && evidencia "Copia de $COPIAS (ampliación A1)" ls -la "$(home_de "$COPIAS")/proyecto"
    evidencia "Cortafuegos" ufw status
    evidencia "Últimos accesos (journal)" bash -c "journalctl -u ssh --no-pager -o short | grep -E 'Accepted|not allowed|bad ownership|Invalid user' | tail -n 12"
fi

# =============================================================================
if [[ "$MODO" == "cliente" ]]; then
    # Pocas conexiones y espaciadas: con el ufw limit de la T3.1, más de 6 en 30 s se bloquean
    echo; echo "Las pruebas de SSH se hacen con pausas (ufw limit): tardan alrededor de un minuto."
    pausa
    CLAVE_SRV="$(ssh-keyscan -t ed25519 "$FTP" 2>/dev/null | grep -v '^#')"
    pausa
    ANTES_ADMIN="$(antes_de_entrar "$ADMIN")"

    seccion "Parte guiada: nombre, clave y huella del servidor"
    comprobar "El router ($ROUTER) resuelve $FTP -> $SRV" bash -c 'dig +tries=1 +time=3 +short "@$1" "$2" | grep -qxF "$3"' _ "$ROUTER" "$FTP" "$SRV"
    comprobar "El sistema resuelve $FTP -> $SRV" igual "$(resuelve "$FTP")" "$SRV"
    comprobar "Tienes una clave Ed25519 (~/.ssh/id_ed25519)" test -s "$HOME/.ssh/id_ed25519.pub"
    comprobar "La clave privada está protegida con frase de paso" con_frase "$HOME/.ssh/id_ed25519"
    comprobar "La huella de $FTP en known_hosts coincide con la que entrega el servidor" huella_conocida "$CLAVE_SRV"
    comprobar "El servidor solo acepta clave pública para $ADMIN (sin contraseña)" igual "$(metodos "$ANTES_ADMIN")" "Permission denied (publickey)"

    seccion "Reto (obligatorio)"
    pausa
    ANTES_SFTP="$(antes_de_entrar "$SFTP_USUARIO")"
    comprobar "R1: a $SFTP_USUARIO se le ofrece también la contraseña" contiene "$(metodos "$ANTES_SFTP")" "password"
    pausa
    SESION="$(sesion_sftp)"
    comprobar "R1: $SFTP_USUARIO entra por SFTP" contiene "$SESION" "Remote working directory: /"
    comprobar "R1: $SFTP_USUARIO está en su jaula (para él, /etc no existe)" contiene "$SESION" '"/etc" not found'
    pausa
    comprobar "R1: $SFTP_USUARIO no puede abrir una consola (solo SFTP)" contiene "$(sesion_ssh)" "sftp connections only"

    seccion "Ampliación (optativa)"
    ampliacion "A1: hay una clave propia para las copias, sin frase de paso" bash -c 'for f in ~/.ssh/id_*; do [[ "$f" == *.pub || "$f" == */id_ed25519 ]] && continue; ssh-keygen -y -P "" -f "$f" >/dev/null 2>&1 && exit 0; done; exit 1'
    ampliacion "A1: hay un temporizador de systemd para la copia (copia*.timer)" temporizador
    ampliacion "A1: la última ejecución de la copia terminó bien" ultima_copia_ok
    ampliacion "A2: el servidor muestra un aviso legal antes de iniciar sesión (con srv-$APELLIDO)" bash -c '[[ "${1,,}" == *"srv-$2"* ]]' _ "$ANTES_ADMIN" "$APELLIDO"

    seccion "Evidencias"
    evidencia "Resolución a través del router" dig "@$ROUTER" "$FTP" +noall +answer
    evidencia "Tus claves" bash -c 'for f in ~/.ssh/*.pub; do ssh-keygen -lf "$f"; done'
    evidencia "Huella del servidor (ssh-keyscan)" bash -c 'ssh-keygen -lf - <<< "$1"' _ "$CLAVE_SRV"
    evidencia "Entrada de $FTP en known_hosts" bash -c 'ssh-keygen -F "$1" | cut -c1-90' _ "$FTP"
    evidencia "Antes de iniciar sesión como $ADMIN (aviso y métodos)" echo "$ANTES_ADMIN"
    evidencia "Antes de iniciar sesión como $SFTP_USUARIO (métodos)" metodos "$ANTES_SFTP"
    evidencia "Sesión SFTP de $SFTP_USUARIO" bash -c 'echo "$1" | grep -v "^Warning"' _ "$SESION"
    evidencia "Temporizadores" bash -c "systemctl list-timers --all --no-pager | grep -E 'NEXT|copia'"
    evidencia "Servicio de copia" bash -c 'for u in $(systemctl list-unit-files --no-legend "copia*.service" | cut -d" " -f1); do systemctl cat "$u" | grep -vE "^#|^$"; systemctl show -p Result -p ExecMainExitTimestamp "$u"; done'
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
