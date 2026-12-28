# ADR-0011: El respaldo de Bragi sale cifrado del host

* **Estado:** accepted
* **Fecha:** 2026-12-28
* **Decisores:** Jeremi
* **Fase AI-DLC:** 05-deployment
* **Versión:** 1.0.0
* **ID:** ADR-0011
* **Supersede / Superseded-by:** modifica la ADR-0008 (formato del archivo y permisos en el NAS)
* **Controles OWASP afectados:** A02 (fallos criptográficos), A08 (integridad de datos)

## Contexto
El respaldo de la ADR-0008 lleva los hashes de las contraseñas y los tokens de sesión, y es
**Confidencial** en la clasificación de datos. Su protección dependía solo del export NFS y de los
permisos del fichero: quien pudiera leer el share, leía el respaldo.

## Decisión
- El archivo se cifra en el host con `age` y una **clave pública**, `/etc/respaldos.age.pub`. El
  host no puede abrir lo que sube.
- La clave privada se guarda fuera de los hosts y del NAS, con dos copias.
- Sin `age`, sin clave pública o con la privada en su sitio, el respaldo **falla** y no sube nada
  en claro. `BragiRespaldoAtrasado` avisa a las 30 h.
- La carpeta del NAS pasa a 700 y los ficheros a 600.
- Las copias anteriores se cifran una sola vez con `bragi-respaldar.sh cifrar-antiguos`, que borra
  cada una solo tras releer y comprobar la cifrada.
- La retención ordena por el nombre y no por la fecha del fichero, que cambia al cifrarlo.

## Alternativas consideradas
| Opción | Por qué no |
|---|---|
| Solo restringir el export y los permisos | No protege si el NAS o su configuración fallan |
| Cifrado simétrico con una frase | La frase tendría que vivir en el host, junto a los datos |
| Una clave por servicio | Más claves que custodiar, con el mismo dueño y el mismo riesgo |

## Consecuencias
- **Perder la clave privada deja todos los respaldos inservibles.** Es el riesgo principal; lo
  cubren las dos copias y abrir un respaldo de vez en cuando.
- Restaurar exige descifrar antes, en el equipo que tiene la clave.
- Quien robe la clave privada abre todos los respaldos que la usan.
