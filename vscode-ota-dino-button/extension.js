const vscode = require('vscode');
const fs = require('fs');
const os = require('os');
const path = require('path');

const TASK_NAME = 'OTA: Publicar firmware del proyecto abierto';
let publishRunning = false;
let publishButton;

function isEspIdfProject(folderPath) {
  return fs.existsSync(path.join(folderPath, 'CMakeLists.txt')) &&
    fs.existsSync(path.join(folderPath, 'sdkconfig')) &&
    fs.existsSync(path.join(folderPath, 'main'));
}

async function selectProjectFolder() {
  const folders = (vscode.workspace.workspaceFolders || [])
    .filter((folder) => isEspIdfProject(folder.uri.fsPath));
  if (folders.length === 0) {
    vscode.window.showErrorMessage('Abre un proyecto ESP-IDF que tenga CMakeLists.txt, sdkconfig y main/.');
    return undefined;
  }
  if (folders.length === 1) return folders[0];
  const activeFile = vscode.window.activeTextEditor?.document.uri.fsPath;
  const activeFolder = folders.find((folder) => activeFile && activeFile.startsWith(folder.uri.fsPath));
  if (activeFolder) return activeFolder;
  const choice = await vscode.window.showQuickPick(
    folders.map((folder) => ({ label: path.basename(folder.uri.fsPath), description: folder.uri.fsPath, folder })),
    { placeHolder: 'Selecciona el proyecto ESP-IDF que vas a publicar' }
  );
  return choice?.folder;
}

async function resolvePublisherScript(workspacePath) {
  const config = vscode.workspace.getConfiguration('otaDino');
  const configuredPath = config.get('publisherScriptPath', '').trim();
  const candidates = [
    configuredPath,
    path.join(workspacePath, 'publish-ota.ps1'),
    path.join(path.dirname(workspacePath), 'otaaaaaaa-ota', 'publish-ota.ps1'),
    path.join(os.homedir(), 'otaaaaaaa-ota', 'publish-ota.ps1')
  ].filter(Boolean);
  const found = candidates.find((candidate) => fs.existsSync(candidate) && fs.statSync(candidate).isFile());
  if (found) return found;

  const selected = await vscode.window.showOpenDialog({
    title: 'Selecciona publish-ota.ps1 del repositorio OTA',
    canSelectFiles: true,
    canSelectFolders: false,
    canSelectMany: false,
    filters: { PowerShell: ['ps1'] }
  });
  if (!selected?.length) return undefined;
  const scriptPath = selected[0].fsPath;
  if (path.basename(scriptPath).toLowerCase() !== 'publish-ota.ps1') {
    vscode.window.showErrorMessage('Selecciona el archivo publish-ota.ps1.');
    return undefined;
  }
  await config.update('publisherScriptPath', scriptPath, vscode.ConfigurationTarget.Global);
  return scriptPath;
}

async function runPublishTask() {
  if (publishRunning) return;
  const projectFolder = await selectProjectFolder();
  if (!projectFolder) return;
  const projectPath = projectFolder.uri.fsPath;
  const scriptPath = await resolvePublisherScript(projectPath);
  if (!scriptPath) return;

  publishRunning = true;
  publishButton.text = '$(loading~spin)';
  publishButton.tooltip = `Publicando OTA: ${path.basename(projectPath)}`;
  const execution = new vscode.ShellExecution('powershell.exe', [
    '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', scriptPath,
    '-EspProjectPath', projectPath
  ], { cwd: projectPath });
  const task = new vscode.Task(
    { type: 'shell' },
    projectFolder,
    TASK_NAME,
    'OTA Dino',
    execution
  );
  task.presentationOptions = {
    reveal: vscode.TaskRevealKind.Always,
    panel: vscode.TaskPanelKind.Dedicated,
    clear: false
  };
  try {
    await vscode.tasks.executeTask(task);
  } catch (error) {
    publishRunning = false;
    publishButton.text = '$(ota-dino)';
    publishButton.tooltip = 'Publicar firmware OTA del proyecto abierto';
    vscode.window.showErrorMessage(`No se pudo iniciar la publicación: ${error.message || error}`);
  }
}

function activate(context) {
  publishButton = vscode.window.createStatusBarItem('otaDino.publishButton', vscode.StatusBarAlignment.Left, 1000);
  publishButton.text = '$(ota-dino)';
  publishButton.tooltip = 'Publicar firmware OTA del proyecto abierto';
  publishButton.command = 'otaDino.publish';
  publishButton.show();
  context.subscriptions.push(publishButton);
  context.subscriptions.push(vscode.commands.registerCommand('otaDino.publish', runPublishTask));
  context.subscriptions.push(vscode.tasks.onDidEndTask((event) => {
    if (event.execution.task.name !== TASK_NAME) return;
    publishRunning = false;
    publishButton.text = '$(ota-dino)';
    publishButton.tooltip = 'Publicar firmware OTA del proyecto abierto';
  }));
}

function deactivate() {
  publishButton?.dispose();
  publishButton = undefined;
}

module.exports = { activate, deactivate };
