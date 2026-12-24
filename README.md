# Publicador OTA para proyectos ESP-IDF

El botón del dinosaurio publica el proyecto ESP-IDF abierto. Detecta el workspace, ejecuta el publicador común y usa el perfil `.ota-publisher.json` de ese producto para elegir repositorio, chip, manifiesto, nombre del binario y serie de versiones.

## Usar el botón de VS Code

1. Abre el proyecto ESP-IDF que quieres publicar.
2. Pulsa el dinosaurio de la barra de estado.
3. La primera vez, si no encuentra el publicador, selecciona `publish-ota.ps1` de este repositorio.

El botón compila el workspace activo, valida su perfil y crea/publica el Release. GitHub Actions verifica los metadatos y SHA-256 antes de actualizar el manifiesto del producto. Si el proyecto no tiene soporte OTA o un perfil válido, el proceso se detiene antes de crear el Release.

Para autorizar GitHub CLI una sola vez:

```powershell
gh auth login --hostname github.com --web --git-protocol https
```

## Perfil por producto

Cada proyecto OTA debe tener un archivo `.ota-publisher.json` en su raíz. El perfil del ESP32-C6 está en el proyecto `otaaaaaaa` y mantiene `manifest.json`, el tag `vMAJOR.MINOR.PATCH` y los binarios `otaaaaaaa-vVERSION.bin`. Los artefactos locales se guardan en `dist/<modelo>-<chip>/` para que dos publicaciones no compartan archivos temporales.

Usa [ota-project.example.json](ota-project.example.json) como base para otro producto. Configura un `manifestFile` y `releaseTagPrefix` propios para que los binarios de distintos chips nunca compartan canal. El campo `githubRepository` permite usar el mismo repositorio o uno distinto por producto.

El firmware de cada producto debe consultar exactamente el manifiesto de su perfil y validar modelo y chip. El publicador exige `version.txt`, `build/project_description.json`, `sdkconfig`, particiones OTA A/B y rollback cuando el perfil lo solicita. Para imágenes firmadas, la clave privada debe permanecer fuera de ambos repositorios.

## Canales C6 y C3

Cada canal mantiene sus propios tags, nombres de binario y manifiesto. El C6 usa `vVERSION` y `manifest.json`; el C3 usa `esp32c3-vVERSION` y `manifest-esp32c3.json`. Pueden compartir este repositorio o apuntar a repositorios distintos desde `.ota-publisher.json`. `testAPc3` usa el repositorio independiente `CeleminXD/testAPc3-ota`.

La versión reconstruida compatible con ESP32-C3 tiene un perfil independiente. La carpeta de ejemplo `c3_switch` sigue siendo un firmware básico de una sola partición y no debe publicarse por OTA.

## Manifiestos y seguridad

El workflow toma `ota-release.json`, descarga el binario y su `.sha256`, vuelve a calcular el hash y solo entonces actualiza el manifiesto indicado. Los manifiestos contienen versión, URL, modelo, chip y SHA-256. No subas credenciales ni claves privadas a GitHub.

La publicación en GitHub no fuerza una instalación inmediata: el dispositivo descarga la versión al iniciar o en su siguiente revisión OTA, según el cliente del firmware.
