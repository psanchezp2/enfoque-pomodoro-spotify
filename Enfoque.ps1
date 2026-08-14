# ============================================================================
#  ENFOQUE - Temporizador de concentracion con control de Spotify
#
#  Regla central: la musica solo suena mientras trabajas.
#  Si te levantas o te vas a una app distractora, Spotify se pausa,
#  el reloj se congela y (en modo duro) cae una cortina en pantalla.
#
#  Extras: meta por bloque, racha de dias, icono en la bandeja,
#  y dos ayudas opcionales con Gemini (plan de tarea y coach del historial).
#
#  No instala nada. Windows 11 + PowerShell 5.1.
# ============================================================================

param(
    [string]$AppDir = '',   # carpeta de datos; la pasa Enfoque.exe. Vacio = junto al .ps1
    [string]$Capturas = '', # genera las imagenes del README en esa carpeta y sale
    [switch]$SelfTest,
    [switch]$Demo
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

if ([string]::IsNullOrWhiteSpace($AppDir)) {
    # Ejecutado como .ps1 suelto: los datos van junto al script.
    # Dentro de Enfoque.exe no hay ruta de script, por eso el .exe pasa -AppDir.
    $AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
$ConfigPath = Join-Path $AppDir 'config.json'
$LogPath    = Join-Path $AppDir 'historial.csv'

# ---------------------------------------------------------------------------
# 1. Win32: inactividad, ventana en primer plano, comandos multimedia
# ---------------------------------------------------------------------------
if (-not ('Win32Focus' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;

public static class Win32Focus
{
    [StructLayout(LayoutKind.Sequential)]
    private struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }

    [DllImport("user32.dll")] private static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowTextW(IntPtr hWnd, StringBuilder text, int count);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr SendMessageW(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

    // Segundos sin teclado ni mouse (a nivel de todo el sistema)
    public static uint IdleSeconds()
    {
        LASTINPUTINFO lii = new LASTINPUTINFO();
        lii.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
        if (!GetLastInputInfo(ref lii)) return 0;
        unchecked { return (uint)(((uint)Environment.TickCount - lii.dwTime) / 1000); }
    }

    public static IntPtr Foreground() { return GetForegroundWindow(); }
    public static bool Alive(IntPtr h) { return h != IntPtr.Zero && IsWindow(h); }

    public static uint WindowPid(IntPtr h)
    {
        uint pid = 0;
        GetWindowThreadProcessId(h, out pid);
        return pid;
    }

    public static string WindowTitle(IntPtr h)
    {
        if (h == IntPtr.Zero) return "";
        StringBuilder sb = new StringBuilder(512);
        GetWindowTextW(h, sb, sb.Capacity);
        return sb.ToString();
    }

    // WM_APPCOMMAND directo a la ventana de Spotify (no afecta a otros reproductores)
    public static void AppCommand(IntPtr h, int cmd)
    {
        if (h == IntPtr.Zero) return;
        SendMessageW(h, 0x0319, h, (IntPtr)(cmd << 16));
    }
}
'@
}

$APPCOMMAND_PLAY  = 46
$APPCOMMAND_PAUSE = 47

# ---------------------------------------------------------------------------
# 2. Configuracion
# ---------------------------------------------------------------------------
$defaults = [ordered]@{
    minutosEnfoque              = 25
    minutosDescanso             = 5
    minutosDescansoLargo        = 15
    bloquesAntesDeDescansoLargo = 4
    segundosAusente             = 90
    segundosGraciaDistraccion   = 6
    controlarSpotify            = $true
    arrancarMusicaAlIniciar     = $true
    siempreAlFrente             = $true
    modoDuro                    = $true   # cortina a pantalla completa al distraerte
    minimizarABandeja           = $true
    ventanaX                    = -1
    ventanaY                    = -1
    geminiApiKey                = ''      # opcional: pega aqui tu llave de Google AI Studio
    geminiModelo                = 'gemini-2.5-flash'
    bloquesPorPlan              = 4
    appsDistractoras            = @(
        'youtube','tiktok','instagram','facebook','twitter','x.com','reddit',
        'netflix','twitch','disney','prime video','whatsapp','telegram',
        'discord','steam','epic games','roblox','minecraft','valorant',
        'league of legends','9gag','pinterest','onlyfans','crunchyroll'
    )
}

function Import-Config {
    $cfg = @{}
    foreach ($k in $defaults.Keys) { $cfg[$k] = $defaults[$k] }
    if (Test-Path $ConfigPath) {
        try {
            $raw = Get-Content -Raw -Encoding UTF8 $ConfigPath | ConvertFrom-Json
            foreach ($p in $raw.PSObject.Properties) {
                if ($cfg.ContainsKey($p.Name)) { $cfg[$p.Name] = $p.Value }
            }
        } catch {
            [System.Windows.MessageBox]::Show(
                "config.json tiene un error de formato. Se usaran los valores por defecto.",
                "Enfoque") | Out-Null
        }
    }
    return $cfg
}

function Export-Config {
    try {
        $out = [ordered]@{}
        foreach ($k in $defaults.Keys) { $out[$k] = $script:cfg[$k] }
        ($out | ConvertTo-Json -Depth 4) | Set-Content -Path $ConfigPath -Encoding UTF8
    } catch { }
}

$script:cfg = Import-Config
Export-Config     # reescribe el archivo con las llaves nuevas si falta alguna

# ---------------------------------------------------------------------------
# 3. Spotify
# ---------------------------------------------------------------------------
$script:SpotifyHwnd = [IntPtr]::Zero

function Get-SpotifyWindow {
    if ([Win32Focus]::Alive($script:SpotifyHwnd)) { return $script:SpotifyHwnd }
    $script:SpotifyHwnd = [IntPtr]::Zero
    try {
        $p = Get-Process -Name Spotify -ErrorAction SilentlyContinue |
             Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
        if ($p) { $script:SpotifyHwnd = $p.MainWindowHandle }
    } catch { }
    return $script:SpotifyHwnd
}

# Spotify pone "Artista - Cancion" en el titulo cuando suena,
# y solo "Spotify" / "Spotify Premium" cuando esta pausado.
function Test-SpotifyPlaying {
    $h = Get-SpotifyWindow
    if (-not [Win32Focus]::Alive($h)) { return $false }
    $t = [Win32Focus]::WindowTitle($h)
    if ([string]::IsNullOrWhiteSpace($t)) { return $false }
    return -not $t.StartsWith('Spotify')
}

function Get-SpotifyTrack {
    $h = Get-SpotifyWindow
    if (-not [Win32Focus]::Alive($h)) { return $null }
    $t = [Win32Focus]::WindowTitle($h)
    if ([string]::IsNullOrWhiteSpace($t) -or $t.StartsWith('Spotify')) { return $null }
    return $t
}

function Suspend-Music {
    if (-not $script:cfg.controlarSpotify) { return }
    $h = Get-SpotifyWindow
    if ([Win32Focus]::Alive($h) -and (Test-SpotifyPlaying)) {
        [Win32Focus]::AppCommand($h, $APPCOMMAND_PAUSE)
        $script:MusicPausedByApp = $true
    }
}

function Resume-Music {
    if (-not $script:cfg.controlarSpotify) { return }
    if (-not $script:MusicPausedByApp) { return }
    $h = Get-SpotifyWindow
    if ([Win32Focus]::Alive($h) -and -not (Test-SpotifyPlaying)) {
        [Win32Focus]::AppCommand($h, $APPCOMMAND_PLAY)
    }
    $script:MusicPausedByApp = $false
}

function Start-Music {
    if (-not $script:cfg.controlarSpotify) { return }
    if (-not $script:cfg.arrancarMusicaAlIniciar) { return }
    $h = Get-SpotifyWindow
    if ([Win32Focus]::Alive($h) -and -not (Test-SpotifyPlaying)) {
        [Win32Focus]::AppCommand($h, $APPCOMMAND_PLAY)
    }
    $script:MusicPausedByApp = $false
}

# ---------------------------------------------------------------------------
# 4. Deteccion de distracciones
# ---------------------------------------------------------------------------
$script:LastExternalHwnd = [IntPtr]::Zero

function Get-DistractionName {
    $h = [Win32Focus]::Foreground()
    if (-not [Win32Focus]::Alive($h)) { return $null }
    $wpid = [Win32Focus]::WindowPid($h)

    if ($wpid -eq $PID) {
        # Si la ventana al frente es la nuestra (la cortina, o un aviso), eso NO
        # significa que ya volviste a trabajar: se evalua la ultima ventana ajena.
        # Sin esto la deteccion oscila: tapamos la distraccion, deja de verse,
        # el bloque se reanuda, y un instante despues vuelve a detectarse.
        $h = $script:LastExternalHwnd
        if (-not [Win32Focus]::Alive($h)) { return $null }
        $wpid = [Win32Focus]::WindowPid($h)
        if ($wpid -eq $PID) { return $null }
    } else {
        $script:LastExternalHwnd = $h
    }

    $title = [Win32Focus]::WindowTitle($h)
    $proc  = ''
    try { $proc = (Get-Process -Id $wpid -ErrorAction SilentlyContinue).ProcessName } catch { }
    $hay = ("$title $proc").ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($hay)) { return $null }

    foreach ($k in $script:cfg.appsDistractoras) {
        if ([string]::IsNullOrWhiteSpace($k)) { continue }
        if ($hay.Contains(([string]$k).ToLowerInvariant())) { return ([string]$k) }
    }
    return $null
}

# ---------------------------------------------------------------------------
# 5. Historial
# ---------------------------------------------------------------------------
$NewHeader = 'fecha,hora,minutos,distracciones,estado,meta'
$OldHeader = 'fecha,hora,minutos,distracciones,estado'

# Migra el CSV de la version anterior (5 columnas) al formato con meta
function Update-LogSchema {
    if (-not (Test-Path $LogPath)) { return }
    try {
        $lines = @(Get-Content -Path $LogPath -Encoding UTF8)
        if ($lines.Count -eq 0) { return }
        if ($lines[0].Trim() -ne $OldHeader) { return }
        $out = @($NewHeader)
        for ($i = 1; $i -lt $lines.Count; $i++) {
            if ([string]::IsNullOrWhiteSpace($lines[$i])) { continue }
            $out += ($lines[$i] + ',')
        }
        $out | Set-Content -Path $LogPath -Encoding UTF8
    } catch { }
}

function Format-CsvField([string]$v) {
    if ([string]::IsNullOrEmpty($v)) { return '' }
    $v = $v -replace "`r", ' ' -replace "`n", ' '
    if ($v -match '[",]') { return '"' + ($v -replace '"', '""') + '"' }
    return $v
}

function Write-LogRow([string]$estado, [int]$minutos, [int]$distracciones, [string]$meta) {
    try {
        if (-not (Test-Path $LogPath)) { $NewHeader | Set-Content -Path $LogPath -Encoding UTF8 }
        $n = Get-Date
        ('{0},{1},{2},{3},{4},{5}' -f $n.ToString('yyyy-MM-dd'), $n.ToString('HH:mm'),
            $minutos, $distracciones, $estado, (Format-CsvField $meta)) |
            Add-Content -Path $LogPath -Encoding UTF8
    } catch { }
}

function Get-LogRows {
    if (-not (Test-Path $LogPath)) { return @() }
    try { return @(Import-Csv $LogPath) } catch { return @() }
}

function Get-TodayStats {
    $r = [pscustomobject]@{ Bloques = 0; Minutos = 0; Distracciones = 0 }
    $hoy = (Get-Date).ToString('yyyy-MM-dd')
    foreach ($row in (Get-LogRows)) {
        if ($row.fecha -ne $hoy) { continue }
        $m = 0; $d = 0
        [void][int]::TryParse($row.minutos, [ref]$m)
        [void][int]::TryParse($row.distracciones, [ref]$d)
        $r.Minutos += $m
        $r.Distracciones += $d
        if ($row.estado -eq 'completo') { $r.Bloques++ }
    }
    return $r
}

# Dias seguidos con al menos un bloque completo (cuenta hoy o ayer como inicio)
function Get-Streak {
    $dias = @{}
    foreach ($row in (Get-LogRows)) {
        if ($row.estado -eq 'completo') { $dias[$row.fecha] = $true }
    }
    if ($dias.Count -eq 0) { return 0 }
    $hoy = (Get-Date).Date
    $cursor = $hoy
    if (-not $dias.ContainsKey($hoy.ToString('yyyy-MM-dd'))) {
        $cursor = $hoy.AddDays(-1)
        if (-not $dias.ContainsKey($cursor.ToString('yyyy-MM-dd'))) { return 0 }
    }
    $n = 0
    while ($dias.ContainsKey($cursor.ToString('yyyy-MM-dd'))) {
        $n++
        $cursor = $cursor.AddDays(-1)
    }
    return $n
}

Update-LogSchema

# ---------------------------------------------------------------------------
# 6. Gemini (opcional) - corre en un runspace aparte para no congelar la UI
# ---------------------------------------------------------------------------
$script:AiPS     = $null
$script:AiHandle = $null
$script:AiKind   = $null

function Test-AiReady { return -not [string]::IsNullOrWhiteSpace([string]$script:cfg.geminiApiKey) }

$AiWorker = {
    param($key, $prompt, $models)
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
    $body = @{ contents = @(@{ parts = @(@{ text = $prompt }) }) } | ConvertTo-Json -Depth 8
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    $last = 'sin respuesta'
    foreach ($m in $models) {
        if ([string]::IsNullOrWhiteSpace($m)) { continue }
        $uri = 'https://generativelanguage.googleapis.com/v1beta/models/' + $m + ':generateContent'
        try {
            $r = Invoke-RestMethod -Method Post -Uri $uri `
                    -Headers @{ 'x-goog-api-key' = $key } `
                    -ContentType 'application/json; charset=utf-8' `
                    -Body $bytes -TimeoutSec 45
            $t = ($r.candidates[0].content.parts | ForEach-Object { $_.text }) -join ''
            if (-not [string]::IsNullOrWhiteSpace($t)) { return $t.Trim() }
            $last = "el modelo $m respondio vacio"
        } catch {
            $last = $_.Exception.Message
        }
    }
    return "ERROR: $last"
}

function Start-AiRequest([string]$kind, [string]$prompt) {
    if ($script:AiPS) { return }
    $models = @([string]$script:cfg.geminiModelo, 'gemini-2.5-flash', 'gemini-flash-latest') |
              Select-Object -Unique
    $script:AiKind = $kind
    $script:AiPS = [powershell]::Create()
    [void]$script:AiPS.AddScript($AiWorker.ToString()).AddArgument([string]$script:cfg.geminiApiKey).
        AddArgument($prompt).AddArgument($models)
    $script:AiHandle = $script:AiPS.BeginInvoke()
}

function Complete-AiRequest {
    if (-not $script:AiPS -or -not $script:AiHandle.IsCompleted) { return }
    $text = 'ERROR: fallo la llamada'
    try { $text = ($script:AiPS.EndInvoke($script:AiHandle) | Select-Object -Last 1) } catch { }
    try { $script:AiPS.Dispose() } catch { }
    $kind = $script:AiKind
    $script:AiPS = $null; $script:AiHandle = $null; $script:AiKind = $null

    if ("$text".StartsWith('ERROR:')) {
        Show-TextWindow 'Gemini' ("No se pudo consultar.`n`n$text`n`nRevisa geminiApiKey y geminiModelo en config.json.")
        Update-Render
        return
    }
    if ($kind -eq 'plan') {
        $script:PlanQueue = @()
        foreach ($line in ("$text" -split "`n")) {
            $l = ($line -replace '^\s*[\*\-\d]+[\.\)]?\s*', '').Trim()
            if ($l.Length -gt 2) { $script:PlanQueue += $l }
        }
        if ($script:PlanQueue.Count -gt 0 -and $script:State -eq 'Idle') {
            $script:Goal = $script:PlanQueue[0]
            $script:PlanQueue = @($script:PlanQueue | Select-Object -Skip 1)
            $TxtGoal.Text = $script:Goal
        }
        Show-TextWindow 'Plan de la tarea' ("$text`n`n(El primer objetivo ya quedo cargado; los demas entran solos en cada bloque.)")
    } else {
        Show-TextWindow 'Coach' $text
    }
    Update-Render
}

function Build-CoachPrompt {
    $rows = Get-LogRows
    if ($rows.Count -eq 0) { return $null }
    $desde = (Get-Date).AddDays(-21).ToString('yyyy-MM-dd')
    $rows = @($rows | Where-Object { $_.fecha -ge $desde })
    if ($rows.Count -eq 0) { return $null }

    $porHora = @{}
    $comp = 0; $aband = 0; $dist = 0; $mins = 0
    foreach ($r in $rows) {
        $h = 0
        if ($r.hora -match '^(\d{1,2}):') { $h = [int]$Matches[1] }
        if (-not $porHora.ContainsKey($h)) { $porHora[$h] = @{ c = 0; a = 0 } }
        $m = 0; $d = 0
        [void][int]::TryParse($r.minutos, [ref]$m)
        [void][int]::TryParse($r.distracciones, [ref]$d)
        $mins += $m; $dist += $d
        if ($r.estado -eq 'completo') { $comp++; $porHora[$h].c++ }
        else { $aband++; $porHora[$h].a++ }
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("Datos de las ultimas 3 semanas de un estudiante universitario:")
    [void]$sb.AppendLine("- Bloques completados: $comp")
    [void]$sb.AppendLine("- Bloques abandonados o saltados: $aband")
    [void]$sb.AppendLine("- Minutos totales de trabajo: $mins")
    [void]$sb.AppendLine("- Interrupciones por distraccion detectadas: $dist")
    [void]$sb.AppendLine("- Racha actual: $(Get-Streak) dias seguidos")
    [void]$sb.AppendLine("Rendimiento por hora del dia (hora: completados/abandonados):")
    foreach ($h in ($porHora.Keys | Sort-Object)) {
        [void]$sb.AppendLine(("  {0:d2}:00 -> {1}/{2}" -f $h, $porHora[$h].c, $porHora[$h].a))
    }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("Analiza estos datos y responde en espanol, en maximo 140 palabras:")
    [void]$sb.AppendLine("1) A que horas rinde mejor y a cuales peor, con los numeros.")
    [void]$sb.AppendLine("2) Tres ajustes concretos y accionables para la proxima semana.")
    [void]$sb.AppendLine("Se directo y concreto, sin listas largas ni palabreria motivacional.")
    return $sb.ToString()
}

function Build-PlanPrompt([string]$tarea) {
    $n = [int]$script:cfg.bloquesPorPlan
    return @"
Un estudiante va a trabajar en esta tarea usando bloques de $($script:cfg.minutosEnfoque) minutos:
"$tarea"

Divide el trabajo en exactamente $n objetivos, uno por bloque, en orden logico.
Responde SOLO con la lista numerada, sin introduccion ni cierre.
Cada linea: maximo 55 caracteres, en espanol, empezando con un verbo en infinitivo.
"@
}

# ---------------------------------------------------------------------------
# 7. Interfaz principal
# ---------------------------------------------------------------------------
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Enfoque" Height="308" Width="332"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ResizeMode="NoResize" WindowStartupLocation="Manual" ShowInTaskbar="True">
  <Window.Resources>
    <Style x:Key="Chip" TargetType="Button">
      <Setter Property="Foreground" Value="#FFE7EAF0"/>
      <Setter Property="Background" Value="#FF232833"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="FontFamily" Value="Segoe UI"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Height" Value="32"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" CornerRadius="8" Background="{TemplateBinding Background}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Opacity" Value="0.8"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="b" Property="Opacity" Value="0.35"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="IconBtn" TargetType="Button" BasedOn="{StaticResource Chip}">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="#FF8A93A6"/>
      <Setter Property="Width" Value="26"/>
      <Setter Property="Height" Value="24"/>
      <Setter Property="FontSize" Value="14"/>
    </Style>
    <Style x:Key="MiniBtn" TargetType="Button" BasedOn="{StaticResource Chip}">
      <Setter Property="Background" Value="#FF1B2029"/>
      <Setter Property="Foreground" Value="#FF9AA4B8"/>
      <Setter Property="Height" Value="27"/>
      <Setter Property="FontSize" Value="11"/>
    </Style>
  </Window.Resources>

  <Border x:Name="Root" CornerRadius="16" Background="#FF12141A"
          BorderBrush="#FF262C38" BorderThickness="1">
    <Grid Margin="18,12,18,14">
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>

      <Grid Grid.Row="0">
        <TextBlock x:Name="TxtPhase" Text="LISTO" FontFamily="Segoe UI" FontSize="11"
                   FontWeight="SemiBold" Foreground="#FF5EE6A8" VerticalAlignment="Center"/>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
          <Button x:Name="BtnMin" Style="{StaticResource IconBtn}" Content="—"/>
          <Button x:Name="BtnClose" Style="{StaticResource IconBtn}" Content="✕"/>
        </StackPanel>
      </Grid>

      <!-- meta del bloque -->
      <Border Grid.Row="1" CornerRadius="8" Background="#FF1B2029" Margin="0,8,0,0">
        <TextBox x:Name="TxtGoal" Background="Transparent" BorderThickness="0"
                 Foreground="#FFD6DCE8" FontFamily="Segoe UI" FontSize="12"
                 Padding="10,7,10,7" MaxLength="70" CaretBrush="#FF5EE6A8"/>
      </Border>

      <TextBlock x:Name="TxtTime" Grid.Row="2" Text="25:00" FontFamily="Consolas"
                 FontSize="54" Foreground="#FFF2F5FA" HorizontalAlignment="Center"
                 Margin="0,4,0,0"/>

      <Border Grid.Row="3" Height="5" CornerRadius="3" Background="#FF232833" Margin="0,2,0,0">
        <Border x:Name="Bar" HorizontalAlignment="Left" Width="0" CornerRadius="3"
                Background="#FF5EE6A8"/>
      </Border>

      <TextBlock x:Name="TxtMsg" Grid.Row="4" Text="Escribe tu meta y pulsa iniciar."
                 FontFamily="Segoe UI" FontSize="12" Foreground="#FF9AA4B8"
                 TextWrapping="Wrap" TextAlignment="Center" Height="34" Margin="0,9,0,0"/>

      <Grid Grid.Row="5" Margin="0,2,0,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="8"/>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="8"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <Button x:Name="BtnMain" Grid.Column="0" Style="{StaticResource Chip}"
                Content="Iniciar" Background="#FF1F6F4A" FontWeight="SemiBold"/>
        <Button x:Name="BtnSkip" Grid.Column="2" Style="{StaticResource Chip}"
                Content="Saltar" Width="62"/>
        <Button x:Name="BtnStop" Grid.Column="4" Style="{StaticResource Chip}"
                Content="Parar" Width="58"/>
      </Grid>

      <Grid Grid.Row="6" Margin="0,7,0,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="7"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <Button x:Name="BtnPlan" Grid.Column="0" Style="{StaticResource MiniBtn}"
                Content="Planear tarea"/>
        <Button x:Name="BtnCoach" Grid.Column="2" Style="{StaticResource MiniBtn}"
                Content="Coach del historial"/>
      </Grid>

      <TextBlock x:Name="TxtStats" Grid.Row="7" Text="" FontFamily="Segoe UI" FontSize="11"
                 Foreground="#FF6B7488" HorizontalAlignment="Center" Margin="0,9,0,0"/>
    </Grid>
  </Border>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$win    = [Windows.Markup.XamlReader]::Load($reader)

$Root     = $win.FindName('Root')
$TxtPhase = $win.FindName('TxtPhase')
$TxtTime  = $win.FindName('TxtTime')
$TxtMsg   = $win.FindName('TxtMsg')
$TxtStats = $win.FindName('TxtStats')
$TxtGoal  = $win.FindName('TxtGoal')
$Bar      = $win.FindName('Bar')
$BtnMain  = $win.FindName('BtnMain')
$BtnSkip  = $win.FindName('BtnSkip')
$BtnStop  = $win.FindName('BtnStop')
$BtnPlan  = $win.FindName('BtnPlan')
$BtnCoach = $win.FindName('BtnCoach')
$BtnMin   = $win.FindName('BtnMin')
$BtnClose = $win.FindName('BtnClose')

$win.Topmost = [bool]$script:cfg.siempreAlFrente

$wa = [System.Windows.SystemParameters]::WorkArea
if ($script:cfg.ventanaX -lt 0 -or $script:cfg.ventanaY -lt 0) {
    $win.Left = $wa.Right  - $win.Width  - 24
    $win.Top  = $wa.Bottom - $win.Height - 24
} else {
    $win.Left = [math]::Min([double]$script:cfg.ventanaX, $wa.Right  - 60)
    $win.Top  = [math]::Min([double]$script:cfg.ventanaY, $wa.Bottom - 60)
}

# ---------------------------------------------------------------------------
# 8. Cortina de modo duro
# ---------------------------------------------------------------------------
[xml]$overlayXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Enfoque" WindowStyle="None"
        Background="#FF16090D" Topmost="True" WindowStartupLocation="Manual"
        ShowInTaskbar="False" ResizeMode="NoResize" ShowActivated="False">
  <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center">
    <TextBlock x:Name="OvTitle" Text="VUELVE A LA TAREA" FontFamily="Segoe UI" FontSize="52"
               FontWeight="Bold" Foreground="#FFFF6B6B" HorizontalAlignment="Center"/>
    <TextBlock x:Name="OvGoal" Text="" FontFamily="Segoe UI" FontSize="21"
               Foreground="#FFF2F5FA" HorizontalAlignment="Center" Margin="0,22,0,0"
               TextAlignment="Center"/>
    <TextBlock x:Name="OvReason" Text="" FontFamily="Segoe UI" FontSize="15"
               Foreground="#FFB9A2A6" HorizontalAlignment="Center" Margin="0,14,0,0"
               TextAlignment="Center"/>
    <TextBlock x:Name="OvTime" Text="" FontFamily="Consolas" FontSize="34"
               Foreground="#FF6B7488" HorizontalAlignment="Center" Margin="0,26,0,0"/>
    <TextBlock x:Name="OvHint"
               Text="Alt+Tab de vuelta a tu tarea y esto desaparece solo   ·   doble clic para quitarla este bloque"
               FontFamily="Segoe UI" FontSize="12" Foreground="#FF6B7488"
               HorizontalAlignment="Center" Margin="0,34,0,0"/>
  </StackPanel>
</Window>
'@

$ovReader = New-Object System.Xml.XmlNodeReader $overlayXaml
$overlay  = [Windows.Markup.XamlReader]::Load($ovReader)
$OvTitle  = $overlay.FindName('OvTitle')
$OvGoal   = $overlay.FindName('OvGoal')
$OvReason = $overlay.FindName('OvReason')
$OvTime   = $overlay.FindName('OvTime')
$OvHint   = $overlay.FindName('OvHint')

$script:HardOffThisBlock = $false
function Disable-HardMode {
    $script:HardOffThisBlock = $true
    $overlay.Hide()
}
# Salidas: Alt+Tab de vuelta al trabajo (la cortina se va sola porque deja de
# haber distraccion) o doble clic sobre ella para apagarla el resto del bloque.
$overlay.Add_MouseDoubleClick({ Disable-HardMode })
$overlay.Add_KeyDown({
    param($s, $e)
    if ($e.Key -eq 'Escape') { Disable-HardMode }
})
# Alt+F4 sobre la cortina la esconde en vez de matarla, pero al salir del
# programa si debe cerrarse de verdad (si no, el proceso queda colgado).
$script:Shutting = $false
$overlay.Add_Closing({
    param($s, $e)
    if (-not $script:Shutting) { $e.Cancel = $true; $overlay.Hide() }
})

function Show-Overlay {
    if (-not $script:cfg.modoDuro -or $script:HardOffThisBlock) { return }
    $OvGoal.Text   = if ($script:Goal) { $script:Goal } else { 'Bloque de concentracion en curso' }
    $OvReason.Text = "$($script:AwayReason)"
    $ts = [TimeSpan]::FromSeconds([math]::Max(0, [math]::Ceiling($script:Remaining)))
    $OvTime.Text   = '{0:d2}:{1:d2}' -f [int][math]::Floor($ts.TotalMinutes), $ts.Seconds
    # Sin Activate(): si robara el foco, la app distractora dejaria de ser la
    # ventana en primer plano y la cortina se ocultaria sola en el tick siguiente.
    # Y sin Maximized: WPF no permite ShowActivated=False con WindowState=Maximized,
    # asi que se estira a mano sobre el area de trabajo (la barra de tareas queda
    # libre a proposito, para poder volver a la tarea de un clic).
    if (-not $overlay.IsVisible) {
        $z = [System.Windows.SystemParameters]::WorkArea
        $overlay.Left   = $z.Left
        $overlay.Top    = $z.Top
        $overlay.Width  = $z.Width
        $overlay.Height = $z.Height
        $overlay.Show()
    }
}

function Hide-Overlay { if ($overlay.IsVisible) { $overlay.Hide() } }

# ---------------------------------------------------------------------------
# 9. Ventana de texto (plan / coach)
# ---------------------------------------------------------------------------
function Show-TextWindow([string]$titulo, [string]$texto) {
    [xml]$tx = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Height="380" Width="440" WindowStyle="None" AllowsTransparency="True"
        Background="Transparent" WindowStartupLocation="CenterScreen" Topmost="True">
  <Border CornerRadius="14" Background="#FF12141A" BorderBrush="#FF262C38" BorderThickness="1">
    <Grid Margin="20,16,20,16">
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="*"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>
      <TextBlock x:Name="T" Grid.Row="0" FontFamily="Segoe UI" FontSize="13"
                 FontWeight="SemiBold" Foreground="#FF5EE6A8"/>
      <TextBox x:Name="B" Grid.Row="1" Margin="0,12,0,12" Background="Transparent"
               BorderThickness="0" Foreground="#FFD6DCE8" FontFamily="Segoe UI"
               FontSize="13" TextWrapping="Wrap" IsReadOnly="True"
               VerticalScrollBarVisibility="Auto"/>
      <Button x:Name="K" Grid.Row="2" Content="Cerrar" Height="32" Cursor="Hand"
              Background="#FF232833" Foreground="#FFE7EAF0" BorderThickness="0"
              FontFamily="Segoe UI"/>
    </Grid>
  </Border>
</Window>
'@
    $r = New-Object System.Xml.XmlNodeReader $tx
    $w = [Windows.Markup.XamlReader]::Load($r)
    $w.FindName('T').Text = $titulo
    $w.FindName('B').Text = $texto
    $w.FindName('K').Add_Click({ $w.Close() })
    $w.Add_MouseLeftButtonDown({ try { $w.DragMove() } catch { } })
    $w.ShowDialog() | Out-Null
}

# ---------------------------------------------------------------------------
# 10. Bandeja
# ---------------------------------------------------------------------------
$script:Tray = $null
if ($script:cfg.minimizarABandeja) {
    try {
        $script:Tray = New-Object System.Windows.Forms.NotifyIcon
        $script:Tray.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon((Get-Process -Id $PID).Path)
        $script:Tray.Text = 'Enfoque'
        $script:Tray.Visible = $true
        $menu = New-Object System.Windows.Forms.ContextMenuStrip
        [void]$menu.Items.Add('Abrir', $null, { $win.Show(); $win.WindowState = 'Normal'; $win.Activate() })
        [void]$menu.Items.Add('Salir', $null, { $win.Show(); $win.Close() })
        $script:Tray.ContextMenuStrip = $menu
        $script:Tray.Add_MouseClick({
            param($s, $e)
            if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
                $win.Show(); $win.WindowState = 'Normal'; $win.Activate()
            }
        })
    } catch { $script:Tray = $null }
}

function Show-Balloon([string]$titulo, [string]$texto) {
    if (-not $script:Tray) { return }
    try { $script:Tray.ShowBalloonTip(6000, $titulo, $texto, 'Info') } catch { }
}

# ---------------------------------------------------------------------------
# 11. Estado
# ---------------------------------------------------------------------------
$script:State              = 'Idle'
$script:Paused             = $false
$script:AwayReason         = $null
$script:Remaining          = [double]($script:cfg.minutosEnfoque * 60)
$script:PhaseTotal         = $script:Remaining
$script:Block              = 1
$script:Distractions       = 0
$script:MusicPausedByApp   = $false
$script:DistractionSince   = $null
$script:DistractionCounted = $false
$script:LastTick           = Get-Date
$script:AlertPlayed        = $false
$script:Goal               = ''
$script:PlanQueue          = @()
$GoalHint = 'Meta de este bloque...'

function Invoke-Sound([string]$file) {
    try {
        $p = Join-Path $env:WINDIR "Media\$file"
        if (Test-Path $p) { (New-Object System.Media.SoundPlayer $p).Play(); return }
    } catch { }
    try { [System.Media.SystemSounds]::Exclamation.Play() } catch { }
}

function Set-Accent([string]$hex) {
    $b = [System.Windows.Media.BrushConverter]::new().ConvertFromString($hex)
    $TxtPhase.Foreground = $b
    $Bar.Background      = $b
}

function Get-GoalFromBox {
    $t = "$($TxtGoal.Text)".Trim()
    if ($t -eq $GoalHint) { return '' }
    return $t
}

function Update-Render {
    $ts = [TimeSpan]::FromSeconds([math]::Max(0, [math]::Ceiling($script:Remaining)))
    # Floor, no [int]: [int] redondea y 24:51 se veria como 25:51
    $TxtTime.Text = '{0:d2}:{1:d2}' -f [int][math]::Floor($ts.TotalMinutes), $ts.Seconds

    $pct = 0.0
    if ($script:PhaseTotal -gt 0) {
        $pct = 1 - ($script:Remaining / $script:PhaseTotal)
        $pct = [math]::Max(0, [math]::Min(1, $pct))
    }
    $Bar.Width = 296 * $pct

    $TxtGoal.IsReadOnly = ($script:State -ne 'Idle')

    if ($script:AwayReason) {
        $Root.Background  = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#FF2A1418')
        $Root.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#FFFF6B6B')
        Set-Accent '#FFFF6B6B'
        $TxtPhase.Text = 'EN PAUSA FORZADA'
        $TxtMsg.Text   = $script:AwayReason
    } else {
        $Root.Background  = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#FF12141A')
        $Root.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#FF262C38')
        switch ($script:State) {
            'Focus' {
                Set-Accent '#FF5EE6A8'
                $TxtPhase.Text = "CONCENTRACION · BLOQUE $($script:Block)"
                if ($script:Paused) {
                    $TxtMsg.Text = 'Pausado por ti. El reloj no corre.'
                } else {
                    $track = Get-SpotifyTrack
                    if ($track) { $TxtMsg.Text = "♪ $track" }
                    elseif ($script:cfg.controlarSpotify -and -not [Win32Focus]::Alive((Get-SpotifyWindow))) {
                        $TxtMsg.Text = 'Spotify no detectado (abrelo para el control de musica).'
                    } else { $TxtMsg.Text = 'Musica en pausa. Dale play en Spotify.' }
                }
            }
            'Break' {
                Set-Accent '#FF6AA9FF'
                $TxtPhase.Text = 'DESCANSO'
                $TxtMsg.Text   = 'Levantate, estira, toma agua. Vuelve cuando suene.'
            }
            default {
                Set-Accent '#FF5EE6A8'
                $TxtPhase.Text = 'LISTO'
                if ($script:PlanQueue.Count -gt 0) {
                    $TxtMsg.Text = "Plan cargado: quedan $($script:PlanQueue.Count) objetivos despues de este."
                } else {
                    $TxtMsg.Text = 'Escribe tu meta y pulsa iniciar.'
                }
            }
        }
    }

    if ($script:AiPS)                  { $TxtMsg.Text = 'Consultando a Gemini...' }

    if ($script:State -eq 'Idle')      { $BtnMain.Content = 'Iniciar' }
    elseif ($script:Paused)            { $BtnMain.Content = 'Reanudar' }
    else                               { $BtnMain.Content = 'Pausar' }

    $BtnPlan.IsEnabled  = (-not $script:AiPS)
    $BtnCoach.IsEnabled = (-not $script:AiPS)

    $s = Get-TodayStats
    $racha = Get-Streak
    $txt = "Hoy: $($s.Bloques) bloques · $($s.Minutos) min · $($s.Distracciones) distracciones"
    if ($racha -gt 0) { $txt += "   ·   racha $racha d" }
    $TxtStats.Text = $txt
}

function Enter-Away([string]$reason) {
    $script:AwayReason = $reason
    Suspend-Music
    if (-not $script:AlertPlayed) {
        Invoke-Sound 'Windows Background.wav'
        $script:AlertPlayed = $true
    }
    # Topmost basta para que se vea. Nada de Activate(): robar el foco haria
    # que la app distractora dejara de estar al frente y se perderia la deteccion.
    try { $win.Topmost = $true } catch { }
}

function Exit-Away {
    $script:AwayReason  = $null
    $script:AlertPlayed = $false
    Hide-Overlay
    Resume-Music
    if (-not $script:cfg.siempreAlFrente) { $win.Topmost = $false }
}

function Start-Focus {
    # la meta sale del plan si hay, si no de lo que este escrito
    if ($script:State -eq 'Idle') {
        $script:Goal = Get-GoalFromBox
    } elseif ($script:PlanQueue.Count -gt 0) {
        $script:Goal = $script:PlanQueue[0]
        $script:PlanQueue = @($script:PlanQueue | Select-Object -Skip 1)
    }
    $TxtGoal.Text = if ($script:Goal) { $script:Goal } else { $GoalHint }

    $script:State              = 'Focus'
    $script:Paused             = $false
    $script:Remaining          = [double]($script:cfg.minutosEnfoque * 60)
    $script:PhaseTotal         = $script:Remaining
    $script:Distractions       = 0
    $script:DistractionSince   = $null
    $script:DistractionCounted = $false
    $script:AwayReason         = $null
    $script:AlertPlayed        = $false
    $script:HardOffThisBlock   = $false
    $script:LastTick           = Get-Date
    Hide-Overlay
    Start-Music
    Update-Render
}

function Start-Break {
    $long = ($script:Block % [int]$script:cfg.bloquesAntesDeDescansoLargo) -eq 0
    $mins = if ($long) { [int]$script:cfg.minutosDescansoLargo } else { [int]$script:cfg.minutosDescanso }
    $script:State      = 'Break'
    $script:Paused     = $false
    $script:Remaining  = [double]($mins * 60)
    $script:PhaseTotal = $script:Remaining
    $script:AwayReason = $null
    $script:LastTick   = Get-Date
    Hide-Overlay
    Resume-Music
    Update-Render
}

function Complete-Phase {
    if ($script:State -eq 'Focus') {
        Write-LogRow 'completo' ([int]$script:cfg.minutosEnfoque) $script:Distractions $script:Goal
        Invoke-Sound 'Alarm03.wav'
        Show-Balloon 'Bloque completado' "$($script:cfg.minutosEnfoque) min hechos. Descanso."
        $script:Block++
        Start-Break
    } else {
        Invoke-Sound 'Alarm02.wav'
        Show-Balloon 'Se acabo el descanso' 'Arranca el siguiente bloque.'
        Start-Focus
    }
}

function Stop-Session {
    if ($script:State -eq 'Focus') {
        $hechos = [int][math]::Floor(($script:PhaseTotal - $script:Remaining) / 60)
        if ($hechos -gt 0) { Write-LogRow 'abandonado' $hechos $script:Distractions $script:Goal }
    }
    $script:State      = 'Idle'
    $script:Paused     = $false
    $script:AwayReason = $null
    $script:Remaining  = [double]($script:cfg.minutosEnfoque * 60)
    $script:PhaseTotal = $script:Remaining
    $script:Block      = 1
    $script:MusicPausedByApp = $false
    Hide-Overlay
    Update-Render
}

# ---------------------------------------------------------------------------
# 12. Bucle
# ---------------------------------------------------------------------------
function Update-Tick {
    Complete-AiRequest

    $now   = Get-Date
    $delta = ($now - $script:LastTick).TotalSeconds
    $script:LastTick = $now
    if ($delta -gt 10) { $delta = 10 }   # el equipo se suspendio: no descontar de golpe

    if ($script:State -eq 'Idle' -or $script:Paused) { Update-Render; return }

    if ($script:State -eq 'Focus') {
        $motivo = $null
        $esDistraccion = $false

        $idle = [Win32Focus]::IdleSeconds()
        if ($idle -ge [int]$script:cfg.segundosAusente) {
            $motivo = "Llevas $idle s sin tocar nada. El reloj esta detenido y la musica en pausa."
        } else {
            $d = Get-DistractionName
            if ($d) {
                if (-not $script:DistractionSince) { $script:DistractionSince = $now }
                if (($now - $script:DistractionSince).TotalSeconds -ge [int]$script:cfg.segundosGraciaDistraccion) {
                    $motivo = "Distraccion detectada: $d"
                    $esDistraccion = $true
                    if (-not $script:DistractionCounted) {
                        $script:Distractions++
                        $script:DistractionCounted = $true
                    }
                }
            } else {
                $script:DistractionSince   = $null
                $script:DistractionCounted = $false
            }
        }

        if ($motivo) {
            if (-not $script:AwayReason) { Enter-Away $motivo } else { $script:AwayReason = $motivo }
            if ($esDistraccion) { Show-Overlay } else { Hide-Overlay }
            Update-Render
            return                      # el bloque NO avanza
        } elseif ($script:AwayReason) {
            Exit-Away
        }
    }

    $script:Remaining -= $delta
    if ($script:Remaining -le 0) { Complete-Phase } else { Update-Render }
}

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(500)
$timer.Add_Tick({ Update-Tick })

# ---------------------------------------------------------------------------
# 13. Eventos
# ---------------------------------------------------------------------------
$TxtGoal.Text = $GoalHint
$TxtGoal.Add_GotFocus({ if ($TxtGoal.Text -eq $GoalHint) { $TxtGoal.Text = '' } })
$TxtGoal.Add_LostFocus({ if ("$($TxtGoal.Text)".Trim() -eq '') { $TxtGoal.Text = $GoalHint } })
$TxtGoal.Add_KeyDown({
    param($s, $e)
    if ($e.Key -eq 'Return' -and $script:State -eq 'Idle') { Start-Focus }
})

$BtnMain.Add_Click({
    if ($script:State -eq 'Idle') { Start-Focus; return }
    $script:Paused = -not $script:Paused
    $script:LastTick = Get-Date
    Update-Render
})

$BtnSkip.Add_Click({
    if ($script:State -eq 'Idle') { return }
    if ($script:State -eq 'Focus') {
        $hechos = [int][math]::Floor(($script:PhaseTotal - $script:Remaining) / 60)
        if ($hechos -gt 0) { Write-LogRow 'saltado' $hechos $script:Distractions $script:Goal }
        $script:Block++
        Start-Break
    } else {
        Start-Focus
    }
})

$BtnStop.Add_Click({ Stop-Session })

$BtnPlan.Add_Click({
    if (-not (Test-AiReady)) {
        Show-TextWindow 'Falta la llave de Gemini' @"
Para el plan de tarea y el coach necesitas una llave gratis de Google AI Studio:

1. Entra a  https://aistudio.google.com/apikey
2. Inicia sesion con tu cuenta de Google y crea una API key.
3. Abre config.json (esta junto a este programa) y pega la llave
   en el campo  "geminiApiKey": ""
4. Cierra y vuelve a abrir Enfoque.

La llave se queda en tu PC, en ese archivo. Nadie mas la ve.
Sin llave, todo lo demas del programa funciona igual.
"@
        return
    }
    $tarea = Get-GoalFromBox
    if ($tarea.Length -lt 6) {
        Show-TextWindow 'Planear tarea' 'Escribe primero la tarea en el recuadro de arriba. Por ejemplo: "ensayo de electronica sobre transistores, 4 paginas".'
        return
    }
    Start-AiRequest 'plan' (Build-PlanPrompt $tarea)
    Update-Render
})

$BtnCoach.Add_Click({
    if (-not (Test-AiReady)) {
        Show-TextWindow 'Falta la llave de Gemini' @"
El coach necesita una llave gratis de Google AI Studio (https://aistudio.google.com/apikey).
Pegala en config.json, en el campo "geminiApiKey", y reinicia Enfoque.

Solo se mandan tus numeros de estudio (bloques por hora, abandonos,
distracciones y racha). No se manda el texto de tus metas ni nada de tu PC.
"@
        return
    }
    $p = Build-CoachPrompt
    if (-not $p) {
        Show-TextWindow 'Coach' 'Todavia no hay historial suficiente. Completa unos cuantos bloques y vuelve.'
        return
    }
    Start-AiRequest 'coach' $p
    Update-Render
})

$BtnMin.Add_Click({ $win.WindowState = 'Minimized' })
$BtnClose.Add_Click({ $win.Close() })

$win.Add_StateChanged({
    if ($win.WindowState -eq 'Minimized' -and $script:Tray) {
        $win.Hide()
        Show-Balloon 'Enfoque sigue corriendo' 'Clic en el icono para volver a abrirlo.'
    }
})

$win.Add_MouseLeftButtonDown({ try { $win.DragMove() } catch { } })

$win.Add_Closing({
    param($sender, $e)
    if ($script:State -eq 'Focus' -and $script:Remaining -lt ($script:PhaseTotal - 30)) {
        $r = [System.Windows.MessageBox]::Show(
            "Estas a mitad de un bloque. Si cierras ahora se marca como abandonado.`n`n¿Cerrar de todos modos?",
            'Enfoque', 'YesNo', 'Warning')
        if ($r -ne 'Yes') { $e.Cancel = $true; return }
    }
    Stop-Session
    $script:cfg.ventanaX = [int]$win.Left
    $script:cfg.ventanaY = [int]$win.Top
    Export-Config
    $timer.Stop()
    if ($script:Tray) { $script:Tray.Visible = $false; $script:Tray.Dispose() }
    $script:Shutting = $true
    try { $overlay.Close() } catch { }
})

Update-Render

# ---------------------------------------------------------------------------
# Generador de las imagenes del README:  Enfoque.ps1 -Capturas docs
# Usa la propia cortina en blanco como fondo, para que las capturas no incluyan
# el escritorio de quien las genera.
# ---------------------------------------------------------------------------
if ($Capturas) {
    if (-not (Test-Path $Capturas)) { New-Item -ItemType Directory -Path $Capturas | Out-Null }
    $disp = [System.Windows.Threading.Dispatcher]::CurrentDispatcher

    function Sync-Ui {
        $disp.Invoke([action] { }, 'ContextIdle')
        Start-Sleep -Milliseconds 400
        $disp.Invoke([action] { }, 'ContextIdle')
    }
    function Save-Region([int]$x, [int]$y, [int]$w, [int]$h, [string]$nombre) {
        $bmp = New-Object System.Drawing.Bitmap $w, $h
        $gr = [System.Drawing.Graphics]::FromImage($bmp)
        $gr.CopyFromScreen($x, $y, 0, 0, $bmp.Size)
        $bmp.Save((Join-Path $Capturas $nombre), [System.Drawing.Imaging.ImageFormat]::Png)
        $gr.Dispose(); $bmp.Dispose()
        Write-Host "  $nombre"
    }

    $z = [System.Windows.SystemParameters]::WorkArea
    $OvTitle.Text = ''; $OvGoal.Text = ''; $OvReason.Text = ''
    $OvTime.Text = ''; $OvHint.Text = ''
    $overlay.Left = $z.Left; $overlay.Top = $z.Top
    $overlay.Width = $z.Width; $overlay.Height = $z.Height
    $overlay.Show()

    $win.Left = [int](($z.Width - $win.Width) / 2)
    $win.Top  = [int](($z.Height - $win.Height) / 2)
    $win.Show()
    Sync-Ui

    $mx = [int]$win.Left - 18; $my = [int]$win.Top - 18
    $mw = [int]$win.Width + 36; $mh = [int]$win.Height + 36
    $meta = 'Terminar los 3 ejercicios de algebra booleana'

    $TxtGoal.Text = $meta
    Update-Render; Sync-Ui
    Save-Region $mx $my $mw $mh '01-listo.png'

    $script:State = 'Focus'; $script:Goal = $meta
    $script:Remaining = 1094; $script:PhaseTotal = 1500
    Update-Render
    $TxtMsg.Text = '♪ Metallica - Hardwired'
    Sync-Ui
    Save-Region $mx $my $mw $mh '02-concentracion.png'

    $script:AwayReason = 'Distraccion detectada: youtube'
    Update-Render; Sync-Ui
    Save-Region $mx $my $mw $mh '03-pausa-forzada.png'

    $win.Hide()
    $OvTitle.Text = 'VUELVE A LA TAREA'
    $OvHint.Text  = 'Alt+Tab de vuelta a tu tarea y esto desaparece solo   ·   doble clic para quitarla este bloque'
    $script:cfg.modoDuro = $true
    Show-Overlay
    Sync-Ui
    Save-Region ([int](($z.Width - 1180) / 2)) ([int](($z.Height - 560) / 2)) 1180 560 '04-modo-duro.png'

    $script:Shutting = $true
    $overlay.Close()
    if ($script:Tray) { $script:Tray.Visible = $false; $script:Tray.Dispose() }
    exit 0
}

if ($SelfTest) {
    Write-Host "OK - ventana principal, cortina, bandeja y config cargados."
    Write-Host ("Spotify: hwnd={0} sonando={1} pista={2}" -f `
        (Get-SpotifyWindow), (Test-SpotifyPlaying), (Get-SpotifyTrack))
    Write-Host ("Inactividad: {0}s | racha: {1}d | llave Gemini: {2}" -f `
        [Win32Focus]::IdleSeconds(), (Get-Streak), (Test-AiReady))
    $st = Get-TodayStats
    Write-Host ("Hoy: {0} bloques, {1} min, {2} distracciones" -f $st.Bloques, $st.Minutos, $st.Distracciones)
    Write-Host ("Prompt de coach: {0}" -f $(if (Build-CoachPrompt) { 'construido' } else { 'sin datos aun' }))

    # Prueba de la cortina: debe verse y NO robarle el foco a nadie
    $antes = [Win32Focus]::Foreground()
    $script:cfg.modoDuro = $true
    $script:AwayReason   = 'Distraccion detectada: youtube'
    $script:Goal         = 'Terminar los 3 ejercicios de algebra booleana'
    $script:Remaining    = 743
    Show-Overlay
    $disp = [System.Windows.Threading.Dispatcher]::CurrentDispatcher
    $disp.Invoke([action] { }, 'ContextIdle')
    Start-Sleep -Milliseconds 600
    $disp.Invoke([action] { }, 'ContextIdle')
    $despues = [Win32Focus]::Foreground()
    try {
        $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $cw = 1200; $ch = 620
        $bmp = New-Object System.Drawing.Bitmap $cw, $ch
        $gr = [System.Drawing.Graphics]::FromImage($bmp)
        $gr.CopyFromScreen([int](($b.Width - $cw) / 2), [int](($b.Height - $ch) / 2), 0, 0, $bmp.Size)
        $bmp.Save((Join-Path $env:TEMP 'enfoque_cortina.png'), [System.Drawing.Imaging.ImageFormat]::Png)
        $gr.Dispose(); $bmp.Dispose()
    } catch { }
    $vis = $overlay.IsVisible
    Hide-Overlay
    Write-Host ("Cortina: visible={0} | robo el foco={1}" -f $vis, ($antes -ne $despues))

    # Canal con Gemini: con llave invalida debe devolver un ERROR limpio, no reventar
    if (-not (Test-AiReady)) {
        $script:cfg.geminiApiKey = 'llave-invalida-de-prueba'
        Start-AiRequest 'coach' 'responde solo: ok'
        $t0 = Get-Date
        while ($script:AiHandle -and -not $script:AiHandle.IsCompleted -and
               ((Get-Date) - $t0).TotalSeconds -lt 30) { Start-Sleep -Milliseconds 200 }
        $res = 'sin resultado'
        if ($script:AiHandle -and $script:AiHandle.IsCompleted) {
            $res = "$($script:AiPS.EndInvoke($script:AiHandle) | Select-Object -Last 1)"
        }
        try { $script:AiPS.Dispose() } catch { }
        $script:AiPS = $null; $script:AiHandle = $null
        Write-Host ("Canal Gemini: {0}" -f $res.Substring(0, [Math]::Min(100, $res.Length)))
    }

    if ($script:Tray) { $script:Tray.Visible = $false; $script:Tray.Dispose() }
    exit 0
}

if ($Demo) { Start-Focus }   # arranca un bloque de una vez (para pruebas)

$timer.Start()
$win.ShowDialog() | Out-Null
if ($script:Tray) { try { $script:Tray.Visible = $false; $script:Tray.Dispose() } catch { } }
