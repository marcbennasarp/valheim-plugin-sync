# Sincronización de mods de Valheim

Actualizador multiplataforma para clientes y servidor HTTP de solo lectura para plugins de BepInEx. Antes de iniciar el juego, el lanzador consulta el manifiesto del servidor, descarga el paquete de plugins si hace falta, verifica las sumas SHA-256 y actualiza el perfil de BepInEx configurado. Hay clientes para Windows y Linux, incluido un lanzador Linux de shell que no necesita Python.

## Estructura del repositorio

```text
client/windows/       Lanzador PowerShell y ejemplo de configuración
client/linux/         Lanzadores Bash y Python, shell sin Python y ejemplos
server/feed/          Feed de solo lectura, publicador live y monitor automático
server/README.es.md   Guía de infraestructura Docker y del contenedor
server/compose/       Fragmentos de Docker Compose y variables de entorno
server/runtime-feed/  Punto de montaje vacío para datos live generados
docs/                 Protocolo del feed
```

Los paquetes de plugins y manifiestos generados son datos de ejecución del servidor. Git los ignora y este repositorio no incluye una copia de una versión concreta.

## Funcionamiento de la sincronización

1. El jugador inicia Valheim con el lanzador de sincronización.
2. El lanzador descarga `manifest.json` desde la URL configurada.
3. Si todos los archivos indicados ya coinciden con sus sumas SHA-256, continúa sin descargar el paquete.
4. Si hay diferencias, los lanzadores de Windows y Linux descargan el paquete en una transferencia continua, muestran el progreso en tiempo real y reanudan desde el byte guardado si se corta la conexión. Verifican el paquete completo y la suma de cada archivo y actualizan solo los archivos indicados.
5. Tras completar la sincronización, inicia Valheim.

Las carpetas BepInEx/plugins y BepInEx/patchers se reflejan íntegramente, incluidos los archivos eliminados del servidor.

## Configuración del servidor

El feed es un servicio HTTP de solo lectura en un contenedor separado. Un publicador complementario vigila `BepInEx/plugins` y `BepInEx/patchers` en el servidor y publica automáticamente el paquete live cuando los archivos dejan de cambiar. Para ver los detalles de Docker e infraestructura del contenedor, consulta [la guía de infraestructura del servidor](server/README.es.md). El feed expone `/health`, `/manifest.json` y el paquete actual de plugins.

### Referencia de configuración del servidor

No se requieren parámetros para cada publicación. El monitor detecta archivos de plugins nuevos, modificados y eliminados, espera a que termine la instalación y vuelve a publicar el manifiesto live. No se excluye ningún archivo de plugins ni de patchers. Los manifiestos y paquetes generados permanecen en el directorio operativo del servidor, fuera de Git.

## Referencia de configuración del cliente

### Valores del archivo de configuración del cliente

| Parámetro | Windows PowerShell | Linux con Python | Linux con shell | Descripción |
|---|---|---|---|---|
| URL del feed | `BaseUrl` | `base_url` | `BASE_URL` | Dirección base del feed, sin nombre de archivo. Se aceptan HTTP y HTTPS. |
| Directorio de plugins | `PluginsPath` | `plugins_path` | `PLUGINS_PATH` | Directorio `BepInEx/plugins` del perfil activo. |
| Ejecutable del juego | `GameExecutable` | `game_executable` | `GAME_EXECUTABLE` | Ruta completa a `valheim.exe` en Windows o `valheim.x86_64` en Linux. |
| ID de Steam | `SteamAppId` | `steam_app_id` | `STEAM_APP_ID` | ID de aplicación de Steam que se exporta al iniciar el juego. Usa `892970` para Valheim. |

### Argumentos y variables de entorno del lanzador

| Opción | Windows PowerShell | Lanzador Linux con Python | Lanzador Linux con shell | Descripción |
|---|---|---|---|---|
| Ruta del archivo de configuración | argumento `-ConfigPath` | argumento posicional del archivo de configuración | variable de entorno `VALHEIM_SYNC_CONFIG` | Permite seleccionar un archivo de configuración fuera del directorio predeterminado del lanzador. |
| Solo sincronizar | `-SyncOnly` | `--sync-only` | `--sync-only` | Descarga y verifica los plugins, y termina sin iniciar el juego. |
| Envoltorio de Steam | — | `--steam-wrapper %command%` | `--steam-wrapper %command%` | Ejecuta el comando del juego que proporciona Steam después de la sincronización. |

Para r2modman o Gale, configura el directorio de plugins del perfil activo. Guarda la configuración del cliente junto al lanzador y no subas rutas personales ni URL privadas al repositorio.

Antes de cambiar un grupo de jugadores al feed live, reemplaza una vez sus scripts lanzadores por las versiones actuales de este repositorio. Los lanzadores antiguos de Windows solo aceptan archivos DLL/XML/JSON y no eliminan archivos sincronizados que se retiraron; los actuales admiten recursos de mods y limpian archivos obsoletos. Después de esa actualización inicial, los cambios de plugins se descargan automáticamente al iniciar Valheim.

## Configuración en Windows

1. Copia `client/windows/ValheimSync.ps1` y `client/windows/client-config.example.psd1` a una carpeta para el lanzador.
2. Renombra el ejemplo a `client-config.psd1`. Configura `BaseUrl` con la URL base del feed live (por ejemplo, `http://DIRECCION_DEL_SERVIDOR:PUERTO`; añade un prefijo de ruta solo si lo usa tu feed y omite `/manifest.json`), `PluginsPath` con el directorio `BepInEx\plugins` que usa esta instalación de Valheim y `GameExecutable` con la ruta de su `valheim.exe`. Conserva `SteamAppId = '892970'` para Valheim.
3. Ejecuta el archivo guardado desde PowerShell o crea un acceso directo con `powershell.exe` como destino y estos argumentos:

   ```text
   -NoProfile -ExecutionPolicy Bypass -File "C:\ruta\ValheimSync.ps1"
   ```

   Deja `client-config.psd1` junto a `ValheimSync.ps1`. El lanzador encuentra su propia carpeta, así que no hace falta configurar **Iniciar en** en el acceso directo.
4. Si guardas la configuración en otra ubicación, pasa su ruta completa con `-ConfigPath "C:\ruta\client-config.psd1"` después de la ruta del script.
5. Inicia esta entrada de PowerShell desde Steam cada vez que quieras jugar. Conserva la entrada normal de Valheim para actualizar el juego.

En Windows, las opciones de lanzamiento de Steam son argumentos que se pasan al ejecutable del juego. No pueden sustituir directamente Valheim por un envoltorio de PowerShell, por eso la entrada separada de PowerShell en Steam es la opción para sincronizar automáticamente.

No pegues la declaración `param(...)` del lanzador en una consola interactiva. `$PSScriptRoot` es una variable de script; ejecuta `ValheimSync.ps1` con `-File` (o invoca el archivo guardado con `&`) para que PowerShell conozca la ruta del script.

El lanzador de Windows muestra el progreso en tiempo real, reanuda descargas interrumpidas y comprueba el tamaño y el SHA-256 anunciados antes de instalar.

## Linux con Python

1. Copia `valheim-sync.sh`, `valheim_sync.py` y `client-config.example.json` de `client/linux/` a una carpeta para el lanzador.
2. Renombra el ejemplo a `client-config.json`. Configura `base_url` con la URL base del feed live, `plugins_path` con el directorio `BepInEx/plugins` del perfil activo y `game_executable` con la ruta de `valheim.x86_64`. Conserva `steam_app_id` con el valor `892970`.
3. Ejecuta `chmod +x valheim-sync.sh` y luego `./valheim-sync.sh`.

Este lanzador requiere Python 3. Para ejecutarlo desde Steam en Linux, abre Propiedades de Valheim → Opciones de lanzamiento e introduce:

```text
"/ruta/absoluta/valheim-sync.sh" --steam-wrapper %command%
```

Steam sustituye `%command%` por el comando normal de Valheim. El envoltorio sincroniza el perfil y luego devuelve ese comando a Steam para iniciar el juego.

## Linux sin Python

1. Copia `valheim-sync-no-python.sh` y `client-config.example.sh` de `client/linux/` a una carpeta para el lanzador.
2. Renombra el ejemplo a `client-config.sh` y configura `BASE_URL`, `PLUGINS_PATH`, `GAME_EXECUTABLE` y, de forma opcional, `STEAM_APP_ID`.
3. Ejecuta `chmod +x valheim-sync-no-python.sh` y luego `./valheim-sync-no-python.sh`.

Este lanzador requiere Bash, curl, unzip, pgrep y `sha256sum` o `shasum -a 256`. Estos comandos están disponibles como paquetes estándar en las distribuciones Linux habituales. En Steam → Valheim → Propiedades → Opciones de lanzamiento, introduce:

```text
"/ruta/absoluta/valheim-sync-no-python.sh" --steam-wrapper %command%
```

Steam sustituye `%command%` por el comando normal de Valheim. El envoltorio sincroniza el perfil y luego devuelve ese comando a Steam para iniciar el juego.

## Pruebas de regresión

Ejecuta las comprobaciones guardadas del servidor con:

```sh
python3 -m unittest discover -s tests -v
```

Las pruebas cubren la publicación del paquete live, las altas y bajas automáticas en el manifiesto, la conservación del manifiesto actual si falla una publicación vacía, las rutas de solo lectura y el rechazo de métodos HTTP de escritura.

## Verificación y límites de seguridad

Las comprobaciones anteriores de Linux y del servidor pasaron con el protocolo previo. En esta edición no se ha ejecutado la suite de regresión para los cambios del monitor live y la reconciliación de clientes. El lanzador de Windows no se puede ejecutar en este entorno macOS porque no tiene PowerShell.

Para reducir el riesgo de comprometer el host, el contenedor del feed se ejecuta con UID/GID 65534, sin capacidades Linux, con `no-new-privileges`, sistema de archivos raíz de solo lectura, montajes de solo lectura y límites de CPU, memoria, procesos y descriptores. Usa una red Docker bridge dedicada y separada de Valheim, y la imagen base está fijada por digest. El publicador no tiene acceso a la red y monta el árbol de plugins como solo lectura; solo puede escribir en el directorio de salida del feed. El controlador solo ofrece GET/HEAD, rechaza métodos de escritura, sirve el manifiesto y ZIP identificados por contenido, limita descargas y solicitudes simultáneas y transmite los archivos por bloques. El puerto del feed es público para permitir clientes remotos; cualquiera puede descargar los archivos publicados e intentar agotar recursos, aunque los límites del contenedor reducen el impacto. El feed puede realizar conexiones salientes desde su bridge. No concedas a los contenedores el socket de Docker, modo privilegiado, rutas de Valheim ni otros montajes escribibles del host. Estas medidas reducen el impacto de errores del feed, pero no demuestran que el host sea invulnerable. Mantén Docker y el sistema del host actualizados, renueva deliberadamente el digest fijado de la imagen y limita quién puede cambiar archivos o ejecutar el publicador.
