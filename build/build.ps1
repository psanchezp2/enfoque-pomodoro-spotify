# Compila Enfoque.exe. Solo usa lo que trae Windows: el compilador de C# de
# .NET Framework 4. No hace falta instalar Visual Studio ni ningun modulo.
#
#   powershell -ExecutionPolicy Bypass -File build\build.ps1

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$BuildDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Raiz     = Split-Path -Parent $BuildDir
$Script   = Join-Path $Raiz 'Enfoque.ps1'
$Salida   = Join-Path $Raiz 'Enfoque.exe'
$Icono    = Join-Path $BuildDir 'icono.ico'

if (-not (Test-Path $Script)) { throw "No encuentro Enfoque.ps1 en $Raiz" }

# --- 1. Icono -------------------------------------------------------------
# Se dibuja al vuelo y se empaqueta en un .ico con un PNG de 256x256 dentro
# (formato admitido desde Vista), asi no hay que versionar un binario opaco.
function New-Icono([string]$destino) {
    $lado = 256
    $bmp = New-Object System.Drawing.Bitmap $lado, $lado
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.Clear([System.Drawing.Color]::Transparent)

    $fondo = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 18, 20, 26))
    $g.FillEllipse($fondo, 6, 6, $lado - 12, $lado - 12)

    # anillo de progreso a tres cuartos, del verde de la app
    $verde = [System.Drawing.Color]::FromArgb(255, 94, 230, 168)
    $pluma = New-Object System.Drawing.Pen $verde, 22
    $pluma.StartCap = 'Round'; $pluma.EndCap = 'Round'
    $g.DrawArc($pluma, 34, 34, $lado - 68, $lado - 68, -90, 270)

    # punto central
    $pincel = New-Object System.Drawing.SolidBrush $verde
    $g.FillEllipse($pincel, ($lado / 2 - 26), ($lado / 2 - 26), 52, 52)

    $g.Dispose()

    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $png = $ms.ToArray()
    $ms.Dispose(); $bmp.Dispose(); $fondo.Dispose(); $pluma.Dispose(); $pincel.Dispose()

    # cabecera ICONDIR + una ICONDIRENTRY; 0 en ancho/alto significa 256
    $fs = [System.IO.File]::Create($destino)
    $bw = New-Object System.IO.BinaryWriter $fs
    $bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]1)
    $bw.Write([byte]0); $bw.Write([byte]0); $bw.Write([byte]0); $bw.Write([byte]0)
    $bw.Write([uint16]1); $bw.Write([uint16]32)
    $bw.Write([uint32]$png.Length); $bw.Write([uint32]22)
    $bw.Write($png)
    $bw.Flush(); $bw.Close(); $fs.Close()
}

Write-Host 'Generando icono...'
New-Icono $Icono

# --- 2. Compilacion -------------------------------------------------------
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) {
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
}
if (-not (Test-Path $csc)) { throw 'No encuentro csc.exe (.NET Framework 4).' }

$sma = [psobject].Assembly.Location   # System.Management.Automation en la GAC

$args = @(
    '/nologo'
    '/target:winexe'
    "/out:$Salida"
    "/win32icon:$Icono"
    '/optimize+'
    "/reference:$sma"
    '/reference:System.Windows.Forms.dll'
    "/resource:$Script,script"
    (Join-Path $BuildDir 'Launcher.cs')
)

Write-Host 'Compilando...'
& $csc $args
if ($LASTEXITCODE -ne 0) { throw "csc.exe fallo con codigo $LASTEXITCODE" }

$kb = [math]::Round((Get-Item $Salida).Length / 1KB, 1)
Write-Host "Listo: $Salida ($kb KB)"
