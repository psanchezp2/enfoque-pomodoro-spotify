' Lanzador silencioso: abre Enfoque.ps1 sin ventana negra de consola.
' Este es el archivo que debes usar para abrir la app (doble clic).
Dim sh, carpeta
Set sh = CreateObject("WScript.Shell")
carpeta = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & carpeta & "Enfoque.ps1""", 0, False
