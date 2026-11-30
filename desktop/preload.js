// Only the local "Connect to Host" page uses this; main.js ignores calls from
// any other page.
const { contextBridge, ipcRenderer } = require("electron");

contextBridge.exposeInMainWorld("alasDesktop", {
  connect: text => ipcRenderer.invoke("connect", text),
});
