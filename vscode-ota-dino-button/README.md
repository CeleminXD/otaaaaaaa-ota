# OTA Dino Publisher

Muestra un dinosaurio en la barra de estado de VS Code. Al pulsarlo, selecciona el proyecto ESP-IDF abierto y ejecuta el publicador OTA común con ese workspace.

## Instalación

Instala `ota-dino-publisher-1.0.9.vsix` en VS Code y recarga la ventana. El publicador busca `publish-ota.ps1` en el repositorio OTA; si no lo encuentra, permite elegirlo una vez y guarda la ruta en la configuración global.

Cada producto necesita su propio `.ota-publisher.json` y firmware con OTA configurado. El botón no usa la tarea específica de un solo workspace.

## Crear el VSIX

Desde esta carpeta:

```powershell
npx --yes @vscode/vsce package --no-dependencies
```

## Sprite

El glifo T-Rex monocromo conserva la cuadrícula y proporciones del juego offline de Chromium. Consulta `NOTICE.md` para atribución y licencia.
