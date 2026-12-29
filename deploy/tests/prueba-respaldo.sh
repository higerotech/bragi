#!/usr/bin/env bash
# Prueba de respaldar.sh con una base SQLite de juguete: cifrado, retencion y cifrado de las copias
# antiguas (ADR-0011). El script pide root y toca /var/tmp, asi que solo corre en un contenedor desechable:
#   docker run --rm -v "$PWD/deploy:/d:ro" ubuntu:24.04 bash /d/tests/prueba-respaldo.sh
# Las variables que fija ejecuta() se leen dentro de las cadenas de comprueba (eval).
# shellcheck disable=SC2034
set -uo pipefail

if [ ! -f /.dockerenv ] || [ "$(id -u)" != 0 ]; then
    echo "prueba-respaldo.sh: solo dentro de un contenedor desechable y como root (ver la cabecera)"
    exit 2
fi

RESPALDAR="$(cd "$(dirname "$0")/../respaldo" && pwd)/respaldar.sh"
T=""
trap '[ -n "$T" ] && rm -rf "$T"' EXIT
T=$(mktemp -d)
{ apt-get update -qq && apt-get install -y -qq age sqlite3 rsync; } >/dev/null 2>&1
for p in age sqlite3 rsync; do command -v "$p" >/dev/null || { echo "prueba-respaldo.sh: no pude instalar $p"; exit 2; }; done
age-keygen -o "$T/clave.key" 2>/dev/null
age-keygen -y "$T/clave.key" > "$T/clave.pub"

useradd -r bragi
mkdir -p "$T/nas" "$T/bragi/config/data" "$T/bragi/config/config" "$T/bragi/config/metadata"
sqlite3 "$T/bragi/config/data/jellyfin.db" "CREATE TABLE Users(n TEXT); INSERT INTO Users VALUES('usuario-de-prueba');"
echo "<xml/>" > "$T/bragi/config/config/system.xml"
echo "caratula" > "$T/bragi/config/metadata/poster"
chmod 755 "$T"; chown -R bragi: "$T/bragi"

export BRAGI_DATA="$T/bragi" BRAGI_ESTADO_DIR="$T/estado" RESPALDO_DESTINO="$T/nas/bragi" RESPALDO_CLAVE="$T/clave.pub"
fallos=0
comprueba() { if eval "$2"; then echo "ok   $1"; else echo "FALLO $1"; fallos=$((fallos + 1)); fi; }
ejecuta() { bash "$RESPALDAR" > "$T/salida.log" 2>&1; rc=$?; }

# --- Respaldo correcto -----------------------------------------------------------------------------
mkdir -p "$RESPALDO_DESTINO"; chmod 755 "$RESPALDO_DESTINO"
ejecuta
comprueba "correcto: sale con 0 y no deja temporales" '[ "$rc" = 0 ] && [ -z "$(find /var/tmp -maxdepth 1 -name "bragi-respaldo.*")" ]'
comprueba "correcto: marca de exito legible, con el tamano" \
    'read -r _ bytes < "$T/estado/ultimo-exito" && [ "$bytes" -gt 0 ] && [ "$(stat -c %a "$T/estado/ultimo-exito")" = 644 ]'
mkdir "$T/restaurado"
age -d -i "$T/clave.key" "$(find "$RESPALDO_DESTINO" -name '*.age')" | tar -C "$T/restaurado" -xz
comprueba "correcto: restaura la base y la configuracion, sin caratulas" \
    '[ "$(sqlite3 "$T/restaurado/config/data/jellyfin.db" "SELECT n FROM Users")" = usuario-de-prueba ] && [ -s "$T/restaurado/config/config/system.xml" ] && [ ! -e "$T/restaurado/config/metadata" ]'

# --- Cifrado -------------------------------------------------------------------------------------
N="$RESPALDO_DESTINO"
nuevo=$(find "$N" -name 'bragi-config-2*.tar.gz.age' | sort | tail -n 1)
comprueba "cifrado: se abre con la clave y lleva lo esperado" \
    'age -d -i "$T/clave.key" "$nuevo" | tar -tz | grep -qx config/data/jellyfin.db'
comprueba "cifrado: sin la clave no se abre y no hay nada en claro" \
    '! tar -tzf "$nuevo" >/dev/null 2>&1 && head -c 21 "$nuevo" | grep -q "^age-encryption.org/v1" && [ -z "$(find "$N" -name "*.tar.gz")" ]'
comprueba "cifrado: otra clave no lo abre" \
    'rm -f "$T/otra.key"; age-keygen -o "$T/otra.key" 2>/dev/null; ! age -d -i "$T/otra.key" "$nuevo" >/dev/null 2>&1'
comprueba "cifrado: suma correcta, carpeta 700 y ficheros 600" \
    '( cd "$N" && sha256sum -c --quiet "$(basename "$nuevo").sha256" ) && [ "$(stat -c %a "$N" "$nuevo" "$nuevo.sha256" | xargs)" = "700 600 600" ]'
RESPALDO_CLAVE="$T/no-existe" ejecuta
comprueba "sin clave publica: falla sin tocar el servicio" '[ "$rc" != 0 ] && [ -z "$(find /var/tmp -maxdepth 1 -name "bragi-respaldo.*")" ] && grep -q "falta la clave" "$T/salida.log"'
RESPALDO_CLAVE="$T/clave.key" ejecuta
comprueba "clave privada en el host: falla sin tocar el servicio" '[ "$rc" != 0 ] && [ -z "$(find /var/tmp -maxdepth 1 -name "bragi-respaldo.*")" ] && grep -q PRIVADA "$T/salida.log"'

# --- Retencion por nombre, con copias en claro y cifradas mezcladas --------------------------------
R="$T/nas/retencion"; mkdir -p "$R"
touch "$R/bragi-config-20260101T0230Z.tar.gz.age" "$R/bragi-config-20260103T0230Z.tar.gz.age"
touch -d 2020-01-01 "$R/bragi-config-20260102T0230Z.tar.gz" "$R/bragi-config-20260104T0230Z.tar.gz"
RESPALDO_DESTINO="$R" RESPALDO_RETENER=3 ejecuta
comprueba "retencion: quedan las 3 mas recientes por nombre, no por mtime" \
    '[ "$rc" = 0 ] && [ "$(find "$R" -name "bragi-config-*" ! -name "*.sha256" | wc -l)" = 3 ] && [ -e "$R/bragi-config-20260103T0230Z.tar.gz.age" ] && [ -e "$R/bragi-config-20260104T0230Z.tar.gz" ]'

# --- Cifrar las copias antiguas --------------------------------------------------------------------
A="$T/antiguas"; mkdir "$A"
for f in 20260103T0230Z 20260104T0230Z; do
    echo "SECRETO $f" > "$A/bragi-config-$f.tar.gz"
    ( cd "$A" && sha256sum "bragi-config-$f.tar.gz" > "bragi-config-$f.tar.gz.sha256" )
done
echo danado >> "$A/bragi-config-20260104T0230Z.tar.gz"
antiguos() { bash "$RESPALDAR" cifrar-antiguos > "$T/salida.log" 2>&1; rc=$?; }
RESPALDO_DESTINO="$A" antiguos
comprueba "antiguas: una copia danada se queda como estaba y avisa" \
    '[ "$rc" != 0 ] && [ -e "$A/bragi-config-20260104T0230Z.tar.gz" ] && [ ! -e "$A/bragi-config-20260104T0230Z.tar.gz.age" ]'
comprueba "antiguas: la buena queda cifrada, con su suma y sin el claro" \
    '[ ! -e "$A/bragi-config-20260103T0230Z.tar.gz" ] && [ ! -e "$A/bragi-config-20260103T0230Z.tar.gz.sha256" ] && ( cd "$A" && sha256sum -c --quiet bragi-config-20260103T0230Z.tar.gz.age.sha256 )'
comprueba "antiguas: se descifra igual que era" \
    '[ "$(age -d -i "$T/clave.key" "$A/bragi-config-20260103T0230Z.tar.gz.age")" = "SECRETO 20260103T0230Z" ]'
( cd "$A" && sha256sum "bragi-config-20260104T0230Z.tar.gz" > "bragi-config-20260104T0230Z.tar.gz.sha256" )
RESPALDO_DESTINO="$A" antiguos
comprueba "antiguas: al repetir termina lo pendiente" \
    '[ "$rc" = 0 ] && [ "$(find "$A" -name "*.age" | wc -l)" = 2 ] && ! grep -rq SECRETO "$A"'
RESPALDO_DESTINO="$T/no-montado/x" antiguos
comprueba "antiguas: sin NAS falla en vez de decir 0 copias" '[ "$rc" != 0 ]'

echo
[ "$fallos" -eq 0 ] && echo "todas las pruebas pasan" || { echo "$fallos prueba(s) fallan"; cat "$T/salida.log"; exit 1; }
