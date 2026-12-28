#!/usr/bin/env bash
# respaldar.sh — respaldo nocturno de la configuracion de Bragi al NAS (T10, ADR-0008).
#
# Que copia: la base SQLite (usuarios, progreso, bibliotecas) y los ficheros de configuracion,
# ~70 MB. Que NO copia: metadata/ (2,7 GB de caratulas e informacion que Jellyfin vuelve a
# descargar), log/ y las copias internas de SQLite.
#
# La base se copia EN CALIENTE con el backup de SQLite, sin parar Jellyfin, y la copia pasa
# `PRAGMA integrity_check` ANTES de archivarse: un respaldo corrupto que nadie comprueba es peor
# que ninguno, porque da una falsa seguridad. midgard no tiene UPS.
#
# El archivo sale CIFRADO con age (ADR-0011). El host solo tiene la clave publica,
# /etc/respaldos.age.pub: no puede abrir lo que sube. Sin la privada no hay restauracion.
#
# Lo lanza bragi-respaldo.timer. A mano:  sudo bash respaldar.sh
# Una sola vez, para las copias anteriores al cifrado:  ... cifrar-antiguos
set -euo pipefail

DATOS=${BRAGI_DATA:-/var/lib/bragi}/config
DESTINO=${RESPALDO_DESTINO:-/mnt/nas/respaldos/bragi}
RETENER=${RESPALDO_RETENER:-14}
USUARIO=${BRAGI_USUARIO:-bragi}
CLAVE=${RESPALDO_CLAVE:-/etc/respaldos.age.pub}   # clave PUBLICA de age

[ "$(id -u)" = 0 ] || { echo "ejecutar como root"; exit 1; }

# Sin clave valida no se sube nada: mejor un respaldo que falla y avisa que uno en claro.
clave_valida() {
    command -v age >/dev/null || { echo "respaldo: falta age (apt-get install age)" >&2; return 1; }
    [ -s "$CLAVE" ] || { echo "respaldo: falta la clave publica en $CLAVE" >&2; return 1; }
    if grep -q "AGE-SECRET-KEY" "$CLAVE"; then
        echo "respaldo: $CLAVE contiene la clave PRIVADA: quitarla de este host" >&2; return 1
    fi
}

# Cifra en el NAS las copias en claro. Borra cada una solo cuando su cifrada se ha releido y coincide.
cifrar_antiguos() {
    local f n suma hechos=0
    clave_valida || return 1
    ls "$DESTINO" >/dev/null || return 1   # sin el NAS, "0 copias" pareceria un exito
    for f in "$DESTINO"/bragi-config-*.tar.gz; do
        [ -e "$f" ] || continue
        n=$(basename "$f")
        ( cd "$DESTINO" && sha256sum -c --quiet "$n.sha256" ) \
            || { echo "respaldo: $n no coincide con su suma: no se toca" >&2; return 1; }
        suma=$(age -R "$CLAVE" "$f" | tee "$DESTINO/.$n.age.parcial" | sha256sum | cut -d' ' -f1) || return 1
        sync "$DESTINO/.$n.age.parcial"
        echo "$suma  .$n.age.parcial" | ( cd "$DESTINO" && sha256sum -c --quiet - ) \
            || { echo "respaldo: $n cifrado no coincide al releerlo" >&2; return 1; }
        mv -f "$DESTINO/.$n.age.parcial" "$DESTINO/$n.age" || return 1
        echo "$suma  $n.age" > "$DESTINO/$n.age.sha256" || return 1
        chmod 600 "$DESTINO/$n.age" "$DESTINO/$n.age.sha256"
        rm -f "$f" "$f.sha256"
        hechos=$((hechos + 1)); echo "respaldo: $n cifrado"
    done
    echo "respaldo: $hechos copia(s) antigua(s) cifrada(s)"
}
case "${1:-}" in
    "") ;;
    cifrar-antiguos) cifrar_antiguos; exit ;;
    *) echo "uso: $0 [cifrar-antiguos]" >&2; exit 2 ;;
esac

clave_valida
command -v sqlite3 >/dev/null || { echo "falta sqlite3"; exit 1; }
[ -f "$DATOS/data/jellyfin.db" ] || { echo "no existe $DATOS/data/jellyfin.db"; exit 1; }

fecha=$(date -u +%Y%m%dT%H%MZ)   # UTC explicito: el host va en UTC y la casa no
nombre="bragi-config-$fecha.tar.gz.age"
tmp=$(mktemp -d /var/tmp/bragi-respaldo.XXXXXX)   # disco local, no /tmp en RAM
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/config/data"
chown -R "$USUARIO:" "$tmp"

echo "respaldo: copia en caliente de la base"
# Como el usuario de Jellyfin: root crearia ficheros -shm/-wal ajenos junto a la base viva.
runuser -u "$USUARIO" -- sqlite3 "$DATOS/data/jellyfin.db" ".backup $tmp/config/data/jellyfin.db"
integridad=$(runuser -u "$USUARIO" -- sqlite3 "$tmp/config/data/jellyfin.db" "PRAGMA integrity_check;")
[ "$integridad" = ok ] || { echo "respaldo: la copia NO pasa integrity_check: $integridad"; exit 1; }
usuarios=$(runuser -u "$USUARIO" -- sqlite3 "$tmp/config/data/jellyfin.db" "SELECT count(*) FROM Users;")
echo "respaldo: integrity_check ok, $usuarios usuario(s)"

rsync -a \
    --exclude=/metadata --exclude=/log --exclude=/cache \
    --exclude='/data/jellyfin.db*' --exclude=/data/SQLiteBackups --exclude=/data/backups \
    "$DATOS/" "$tmp/config/"
# El claro solo existe en el disco local, en un directorio 700 que el trap borra.
tar -C "$tmp" -czf "$tmp/claro.tar.gz" config
tar -tzf "$tmp/claro.tar.gz" >/dev/null
age -R "$CLAVE" -o "$tmp/$nombre" "$tmp/claro.tar.gz"
rm -f "$tmp/claro.tar.gz"
( cd "$tmp" && sha256sum "$nombre" > "$nombre.sha256" )

echo "respaldo: subiendo al NAS ($DESTINO)"
ls "$(dirname "$DESTINO")" >/dev/null   # dispara el automount; si el NAS no responde, falla aqui
mkdir -p "$DESTINO"
chmod 700 "$DESTINO"
cp "$tmp/$nombre" "$DESTINO/.$nombre.parcial"
cp "$tmp/$nombre.sha256" "$DESTINO/$nombre.sha256"
mv -f "$DESTINO/.$nombre.parcial" "$DESTINO/$nombre"
chmod 600 "$DESTINO/$nombre" "$DESTINO/$nombre.sha256"
( cd "$DESTINO" && sha256sum -c --quiet "$nombre.sha256" ) \
    || { echo "respaldo: la copia en el NAS no coincide con la suma"; exit 1; }

# Retencion: los RETENER mas recientes. Nunca borra si la subida de hoy no esta verificada
# (set -e ya habria salido antes). Ordena por el NOMBRE, que lleva la fecha UTC, y no por mtime:
# cifrar una copia antigua le pone la fecha de hoy.
# Cuentan tambien las copias en claro anteriores al cifrado: caducan igual.
shopt -s nullglob
archivos=("$DESTINO"/bragi-config-*.tar.gz "$DESTINO"/bragi-config-*.tar.gz.age)
mapfile -t archivos < <(printf '%s\n' "${archivos[@]}" | LC_ALL=C sort)   # del mas antiguo al mas nuevo
viejos=()
if [ "${#archivos[@]}" -gt "$RETENER" ]; then
    viejos=("${archivos[@]:0:${#archivos[@]}-RETENER}")
fi
for f in "${viejos[@]}"; do rm -f "$f" "$f.sha256"; done

echo "respaldo: $nombre ($(du -h "$DESTINO/$nombre" | cut -f1)) verificado; ${#viejos[@]} antiguo(s) borrado(s)"

# Estado para Heimdall (ADR-0009): solo se escribe tras un exito VERIFICADO, asi que un fallo
# deja envejecer la marca y dispara BragiRespaldoAtrasado.
ESTADO_DIR=${BRAGI_ESTADO_DIR:-/var/lib/bragi-respaldo}
install -d -m 0755 "$ESTADO_DIR"
echo "$(date +%s) $(stat -c %s "$DESTINO/$nombre")" > "$ESTADO_DIR/.ultimo-exito.tmp"
mv -f "$ESTADO_DIR/.ultimo-exito.tmp" "$ESTADO_DIR/ultimo-exito"
