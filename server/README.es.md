# Infraestructura del servidor

Esta guía describe el servicio Docker del feed y el publicador automático live. El README principal no requiere parámetros por versión porque la publicación es automática.

## Desplegar el feed y el monitor

Integra `compose/compose.fragment.yaml` en el proyecto Compose de Valheim. Guarda los archivos del feed en `~/valheim-server/plugin-sync`:

```text
plugin-sync/
  build_manifest.py
  feed_server.py
  watch_publish.py
  manifest/                 # manifiesto y ZIP generados; datos operativos fuera de Git
```

Copia `feed/build_manifest.py`, `feed/feed_server.py`, `feed/watch_publish.py` de este repositorio a ese directorio. Compose monta el directorio fuente de plugins como solo lectura y escribe únicamente en el directorio del manifiesto. El publicador usa UID/GID `0:0` dentro del contenedor por defecto; Docker rootless lo asigna a la cuenta del host. Con Docker rootful, configura `PLUGIN_SYNC_UID` y `PLUGIN_SYNC_GID` con el propietario del directorio del feed.

Inicia el feed y el publicador:

```sh
docker compose up -d plugin-sync plugin-sync-publisher
```

Esto no reinicia Valheim. El publicador revisa cada cinco segundos y publica cuando el directorio de plugins lleva diez segundos sin cambios. Los archivos añadidos, modificados y eliminados se reflejan en el manifiesto live. Si falla una compilación o el directorio queda vacío temporalmente, se conserva el manifiesto actual y se vuelve a intentar.

Comprueba el feed desde el host:

```sh
curl http://127.0.0.1:8088/health
curl http://127.0.0.1:8088/manifest.json
```

El puerto TCP del host se publica en todas sus interfaces. `PLUGIN_SYNC_PORT` es opcional y por defecto vale `8088`. Configúralo en el archivo `.env` del proyecto Compose o expórtalo en la shell antes de ejecutar Compose; los valores de un `env_file` de servicio no controlan la interpolación de puertos de Compose. Si los clientes se conectan desde fuera de la LAN, reenvía el puerto TCP seleccionado en el router.

## Archivos de mods que se sincronizan

El publicador incluye todos los archivos regulares de `config/bepinex/plugins` y `config/bepinex/patchers`, sin exclusiones. Los clientes reflejan ambas carpetas y eliminan los archivos sobrantes.

## Formato del feed live

Hay un único canal `live` y no existe un contador de versiones que deba administrar el operador. El publicador crea un ZIP identificado por su contenido y luego reemplaza `manifest.json` de forma atómica para apuntar a él. El manifiesto contiene el hash de la revisión actual, las sumas de los archivos activos y el conjunto de rutas que este feed ha administrado. Los clientes usan esa lista para quitar plugins eliminados del servidor. Tras publicar, solo se conserva el ZIP live actual.

El manifiesto usa el esquema 2 y el canal `live`, sin campo release. Los lanzadores antiguos rechazan el esquema 2; los clientes deben actualizarse antes de sincronizar la nueva estructura de carpetas. El feed admite solicitudes de rangos de bytes; los clientes actuales de Windows y Linux descargan cada paquete en una transferencia continua, muestran el progreso en tiempo real y reanudan desde el byte guardado si se interrumpe la conexión. Verifican el ZIP completo con el manifiesto. Actualiza los lanzadores de cliente a las versiones actuales para que puedan sincronizar recursos no ejecutables y quitar archivos retirados.

Actualiza los lanzadores de Windows existentes antes de activar el monitor: el script PowerShell anterior rechaza recursos como PNG. Los lanzadores no se actualizan a sí mismos, así que los jugadores deben reemplazarlos una vez; después, la sincronización de plugins es automática.

## Configuración de Docker

| Parámetro Compose | Valor | Función |
|---|---|---|
| Imagen | `python:3.14-alpine@sha256:5862d971d1f0ae26b258cefa4e893556b1d3aba81bd2ff30888704ad378bab67` | Fija la imagen base a un digest inmutable. Actualízalo deliberadamente al elegir un digest nuevo de una imagen de confianza. |
| `PLUGIN_SYNC_PORT` | `8088` por defecto | Puerto del host publicado para clientes; el puerto del contenedor sigue siendo `8088`. |
| `PLUGIN_SYNC_UID` / `PLUGIN_SYNC_GID` | `0` / `0` | Identidad del publicador dentro del contenedor. Docker rootless asigna el UID 0 del contenedor al usuario del host; con Docker rootful, configúralos con el UID/GID propietario de `plugin-sync/manifest`. |
| `container_name` | `valheim-plugin-sync`, `valheim-plugin-sync-publisher` | Nombres estables de los contenedores. |
| Montajes `/feed` | Feed: solo lectura; publicador: lectura y escritura | El controlador solo lee datos; el publicador escribe los ZIP y el manifiesto. |
| Montaje `/plugins` | solo para el publicador, solo lectura | Permite revisar el directorio de plugins del servidor sin modificarlo. |
| Red | Feed: bridge dedicada `feed-isolated`; publicador: `none` | Separa el feed de Valheim. El publicador no tiene acceso a la red; la bridge del feed permite conexiones salientes. |

## Configuración del contenedor

El feed se ejecuta con UID/GID `65534:65534`; el publicador usa UID/GID `0:0` dentro del contenedor por defecto para escribir en el directorio del feed con Docker rootless. En Docker rootless, el UID 0 del contenedor se asigna a la cuenta sin privilegios del host. Con Docker rootful, configura el UID/GID del publicador para que coincida con el propietario del directorio del feed. Ambos contenedores eliminan todas las capacidades Linux, activan `no-new-privileges`, usan sistema de archivos raíz de solo lectura y tienen límites de recursos (`128 MiB` de memoria, `0.25` CPU, `32` PIDs y `64` archivos abiertos). El publicador no publica puertos y solo monta la carpeta de plugins como solo lectura, además de su código, la lista de exclusión y el directorio de salida del feed. El feed sirve únicamente `GET` y `HEAD` para `/health`, `/manifest.json` y los ZIP identificados por contenido actuales o conservados. Limita las respuestas a `512 MiB` y las solicitudes simultáneas a 12.

El feed no requiere inicio de sesión. Cualquiera que pueda conectarse al puerto publicado puede descargar los plugins e intentar agotar recursos; los límites reducen ese riesgo, pero no lo eliminan. El publicador no tiene acceso a la red; el feed puede realizar conexiones salientes desde su bridge. No concedas a los servicios el socket de Docker, modo privilegiado, montajes de partidas/configuración de Valheim ni montajes escribibles del host, salvo el directorio de salida del publicador. El firewall del host queda fuera de esta configuración Compose.
