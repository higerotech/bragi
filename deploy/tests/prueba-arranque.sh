#!/usr/bin/env bash
# Prueba de bragi-arranque.sh sin Docker: docker, curl, jq y findmnt son dobles en un PATH temporal.
# Cubre la comprobacion de acceso por la LAN (incidente del 2026-11-27: contenedor `healthy` sin red).
#   - Jellyfin responde: no se recrea nada.
#   - No responde y vuelve al recrearlo: se recrea una vez y sale bien.
#   - No responde ni recreado: sale con error para que systemd reintente.
#   - Sin HOST_LAN_IP: no comprueba y sale bien.
# Uso: bash deploy/tests/prueba-arranque.sh
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")/../cd" && pwd)/bragi-arranque.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fallos=0

mkdir -p "$T/bin" "$T/app/deploy" "$T/media"
echo '{"current_tag": "sha-prueba"}' > "$T/estado.json"

cat > "$T/bin/docker" <<'EOF'
#!/bin/sh
echo "docker $*" >> "$T/llamadas"
case "$*" in
  "compose -p bragi config --services") printf 'sync\nconfig\njellyfin\ntunel\n' ;;
  *--force-recreate*) touch "$T/recreado" ;;
  inspect*) echo 0 ;;
esac
exit 0
EOF
cat > "$T/bin/curl" <<'EOF'
#!/bin/sh
echo "curl $*" >> "$T/llamadas"
case "$ACCESO" in
  siempre) exit 0 ;;
  tras-recrear) [ -e "$T/recreado" ] ;;
  *) exit 7 ;;
esac
EOF
printf '#!/bin/sh\necho sha-prueba\n' > "$T/bin/jq"
printf '#!/bin/sh\necho ext4\n' > "$T/bin/findmnt"
chmod +x "$T/bin/"*

# caso NOMBRE ACCESO IP RC_ESPERADO RECREADO_ESPERADO(si|no)
caso() {
    rm -f "$T/recreado" "$T/llamadas"
    if [ -n "$3" ]; then echo "HOST_LAN_IP=$3" > "$T/app/deploy/.env"; else : > "$T/app/deploy/.env"; fi
    salida=$(env PATH="$T/bin:$PATH" T="$T" ACCESO="$2" BRAGI_DIR="$T/app" BRAGI_ESTADO="$T/estado.json" \
        MEDIA_MONTAJES="$T/media" ESPERA_ACCESO=3 PAUSA_ACCESO=0 bash "$SCRIPT" 2>&1)
    rc=$?
    recreado=no; [ -e "$T/recreado" ] && recreado=si
    if [ "$rc" -eq "$4" ] && [ "$recreado" = "$5" ]; then
        echo "OK    $1 (rc=$rc, recreado=$recreado)"
    else
        echo "FALLO $1: rc=$rc (esperado $4), recreado=$recreado (esperado $5)"
        printf '%s\n' "$salida" | sed 's/^/      /'
        fallos=$((fallos + 1))
    fi
}

caso "responde a la primera"          siempre      192.0.2.2 0 no
caso "sin red, vuelve al recrearlo"   tras-recrear 192.0.2.2 0 si
caso "no vuelve ni recreado"          nunca        192.0.2.2 1 si
caso "sin HOST_LAN_IP no comprueba"   nunca        ""        0 no

# La comprobacion debe ir contra la IP LAN, no contra 127.0.0.1 (eso ya lo hace el healthcheck).
caso "responde a la primera (URL)" siempre 192.0.2.2 0 no >/dev/null
if grep -q "http://192.0.2.2:8096/health" "$T/llamadas"; then
    echo "OK    pregunta por la IP LAN"
else
    echo "FALLO no pregunta por http://192.0.2.2:8096/health"; fallos=$((fallos + 1))
fi

[ "$fallos" -eq 0 ] && echo "prueba-arranque: todo bien" || { echo "prueba-arranque: $fallos fallos"; exit 1; }
