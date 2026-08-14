# ============================================================================
#  ENFOQUE - Temporizador de concentracion con control de Spotify
#
#  Regla central: la musica solo suena mientras trabajas.
#  Si te levantas o te vas a una app distractora, Spotify se pausa,
#  el reloj se congela y (en modo estricto) cae una cortina en pantalla.
#
#  Extras: meta por bloque, racha de dias e icono en la bandeja.
#
#  No instala nada. Windows 11 + PowerShell 5.1.
# ============================================================================

param(
    [string]$AppDir = '',   # carpeta de datos; la pasa Enfoque.exe. Vacio = junto al .ps1
    [string]$Capturas = '', # genera las imagenes del README en esa carpeta y sale
    [switch]$SelfTest,
    [switch]$Pruebas,       # corre la bateria de casos de deteccion y sale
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

# Una sola instancia: dos copias a la vez se pelean por pausar y reanudar la
# musica, y ademas confunden (crees que vigila la que ya cerraste).
if (-not $SelfTest -and -not $Capturas -and -not $Pruebas) {
    $script:Mutex = New-Object System.Threading.Mutex($false, 'Local\EnfoqueApp')
    if (-not $script:Mutex.WaitOne(0)) { exit 0 }
}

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

    // Ventanas visibles con titulo, para localizar la pestana del navegador
    // que esta reproduciendo musica.
    private delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr h);

    public static string[] Ventanas()
    {
        var lista = new System.Collections.Generic.List<string>();
        EnumWindows(delegate(IntPtr h, IntPtr l)
        {
            if (!IsWindowVisible(h)) return true;
            StringBuilder sb = new StringBuilder(512);
            GetWindowTextW(h, sb, sb.Capacity);
            if (sb.Length == 0) return true;
            uint pid = 0;
            GetWindowThreadProcessId(h, out pid);
            lista.Add(h.ToInt64() + "|" + pid + "|" + sb.ToString());
            return true;
        }, IntPtr.Zero);
        return lista.ToArray();
    }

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

# Medidor de sonido del sistema. Hace falta porque los navegadores tratan los
# comandos de PAUSA y PLAY como un unico interruptor: mandan lo mismo cualquiera
# de los dos. Sin saber si de verdad esta sonando algo, "pausar" podria arrancar
# musica sola. Medido en Chrome: 0 -> 0.28 -> 0 -> 0.40 con el mismo comando.
if (-not ('AudioPico' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
internal class MMDevEnum { }

[ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"),
 InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IMMDeviceEnumerator {
    int EnumAudioEndpoints(int flujo, int mascara, out IntPtr col);
    int GetDefaultAudioEndpoint(int flujo, int rol, out IMMDevice dev);
}

[ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"),
 InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IMMDevice {
    int Activate(ref Guid iid, int ctx, IntPtr param,
                 [MarshalAs(UnmanagedType.IUnknown)] out object obj);
}

[ComImport, Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"),
 InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IAudioMeter { int GetPeakValue(out float pico); }

public static class AudioPico
{
    public static float Ahora()
    {
        try {
            var en = (IMMDeviceEnumerator)(new MMDevEnum());
            IMMDevice dev;
            if (en.GetDefaultAudioEndpoint(0, 1, out dev) != 0) return 0f;
            Guid iid = typeof(IAudioMeter).GUID;
            object obj;
            if (dev.Activate(ref iid, 1, IntPtr.Zero, out obj) != 0) return 0f;
            float p;
            ((IAudioMeter)obj).GetPeakValue(out p);
            return p;
        } catch { return 0f; }
    }

    // El pico instantaneo pasa por cero entre notas, asi que se toma el maximo
    // de una ventana corta.
    public static float Maximo(int ms)
    {
        float m = 0f;
        int t = Environment.TickCount;
        while (Environment.TickCount - t < ms) {
            float v = Ahora();
            if (v > m) m = v;
            System.Threading.Thread.Sleep(25);
        }
        return m;
    }
}
'@
}

# ---------------------------------------------------------------------------
# 2. Configuracion
# ---------------------------------------------------------------------------
$defaults = [ordered]@{
    versionConfig               = 4   # sube cuando las listas cambien de fondo
    minutosEnfoque              = 25
    minutosDescanso             = 5
    minutosDescansoLargo        = 15
    bloquesAntesDeDescansoLargo = 4
    segundosAusente             = 90
    # Dos umbrales: parar el reloj es gratis y reversible, asi que va rapido.
    # Tapar la pantalla si interrumpe, asi que espera a que sea de verdad.
    segundosGraciaDistraccion   = 5
    segundosAntesDeCortina      = 20
    controlarSpotify            = $true
    controlarNavegador          = $true   # pausar tambien YouTube y compania
    reproductoresWeb            = @(
        'youtube','soundcloud','deezer','bandcamp','apple music','spotify'
    )
    arrancarMusicaAlIniciar     = $true
    siempreAlFrente             = $true
    modoEstricto                = $true   # cortina a pantalla completa al distraerte
    minimizarABandeja           = $true
    ventanaX                    = -1
    ventanaY                    = -1
    # Ganan sobre la lista negra. Agrega los nombres de tus cursos.
    excepciones                 = @(
        'clase','tutorial','curso','conferencia','lecture','explicado',
        'laboratorio','practica','tarea','examen','proyecto','investigacion',
        'documentacion','universidad','umg','ingenieria','electronica',
        'calculo','algebra','fisica','programacion','algoritmo','compilador',
        'base de datos','estructura de datos',
        'stack overflow','github','moodle','classroom','drive','wikipedia',
        'freecodecamp','midudev','holamundo','3blue1brown','opencourseware',
        # Mucha gente usa YouTube de reproductor. Estas frases son bastante
        # especificas como para no dejar pasar entretenimiento de contrabando.
        'youtube music','lofi','lo-fi','playlist','full album','album completo',
        '- topic','nightcore','white noise','brown noise','ruido blanco',
        'para estudiar','to study','concentracion','concentración'
    )
    # Sintaxis: ver Test-Coincide. Sin prefijo = subcadena (solo para marcas que
    # no colisionan con nada); palabra: = palabra completa; proc= / proc~ = por
    # nombre de proceso.
    appsDistractoras            = @(
        # redes
        'instagram','tiktok','facebook','snapchat','pinterest','tumblr',
        '9gag','twitter','bsky.app','reddit',
        # video
        'youtube','netflix','twitch','crunchyroll','disney+','hulu',
        'dailymotion','prime video','palabra:hbo',
        # juegos (casi todo por proceso: sus titulos son inservibles)
        'proc=steamwebhelper','proc=epicgameslauncher','proc=eadesktop',
        'proc=ubisoftconnect','proc=leagueclient','proc=riotclientservices',
        'proc=r5apex','battle.net','league of legends',
        'overwatch','apex legends','call of duty','halo infinite','roblox',
        'fortnite','minecraft','valorant','pcsx2','balatro',
        # mensajeria
        'whatsapp','telegram','palabra:messenger','palabra:discord',
        # foros y compras
        '4chan','quora','forocoches','taringa','mercadolibre','mercado libre',
        'aliexpress','shein','palabra:temu','palabra:ebay',
        # noticias y deportes
        'prensa libre','soy502','marca.com','palabra:espn',
        # IA de entretenimiento (no de estudio)
        'character.ai','character ai','janitorai','replika','crushon.ai',
        # adultos
        'pornhub','xvideos','xnxx','onlyfans','redtube','youporn',
        'chaturbate','stripchat','brazzers','rule34','nhentai',
        # Al final a proposito: casi todo juego hecho en Unreal termina asi.
        # Cubre decenas de juegos sin nombrarlos, pero las reglas con nombre
        # propio van antes para que la pantalla diga "fortnite" y no esto.
        'proc~-win64-shipping'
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
            # antes se llamaba modoDuro: respetar la eleccion de quien ya lo tenia
            $viejo = $raw.PSObject.Properties['modoDuro']
            if ($viejo -and -not $raw.PSObject.Properties['modoEstricto']) {
                $cfg['modoEstricto'] = $viejo.Value
            }
            # Las listas de la version 1 traian palabras que interrumpen
            # trabajo real ('steam' casa con "upstream", 'x.com' con
            # "linux.com"). Se reemplazan por las nuevas.
            $v = 0
            if ($raw.PSObject.Properties['versionConfig']) { $v = [int]$raw.versionConfig }
            if ($v -lt 4) {
                $cfg['appsDistractoras'] = $defaults['appsDistractoras']
                $cfg['excepciones']      = $defaults['excepciones']
                $cfg['versionConfig']    = 4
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

# --- Musica en el navegador (YouTube y compania) ---------------------------
# Los navegadores no distinguen PAUSA de PLAY: ambos mensajes son el mismo
# interruptor. Por eso aqui hay que mirar el medidor de sonido antes y despues,
# en vez de fiarse del comando. Y por eso se hace DESPUES de pausar Spotify:
# asi lo que siga sonando solo puede venir del navegador.
$script:NavHwnd = [IntPtr]::Zero
$UMBRAL_SONIDO  = 0.004

function Get-VentanaMusicaWeb {
    foreach ($w in [Win32Focus]::Ventanas()) {
        $p = $w -split '\|', 3
        if ($p.Count -lt 3) { continue }
        $t = $p[2].ToLowerInvariant()
        foreach ($r in $script:cfg.reproductoresWeb) {
            if ([string]::IsNullOrWhiteSpace($r)) { continue }
            if ($t.Contains(([string]$r).ToLowerInvariant())) {
                return [IntPtr][int64]$p[0]
            }
        }
    }
    return [IntPtr]::Zero
}

function Suspend-MusicaWeb {
    if (-not $script:cfg.controlarNavegador) { return }
    $h = Get-VentanaMusicaWeb
    if (-not [Win32Focus]::Alive($h)) { return }
    if ([AudioPico]::Maximo(250) -lt $UMBRAL_SONIDO) { return }   # no suena: no tocar

    [Win32Focus]::AppCommand($h, $APPCOMMAND_PAUSE)
    # Medido en Chrome: el sonido no cae a cero de golpe, se desvanece en unos
    # 600 ms (0.66 -> 0.40 -> 0.26 -> 0). Comprobar antes daba falso negativo y
    # el codigo "deshacia" una pausa que si habia funcionado.
    Start-Sleep -Milliseconds 800
    if ([AudioPico]::Maximo(350) -lt $UMBRAL_SONIDO) {
        $script:NavHwnd = $h          # confirmado que lo callamos nosotros
    } else {
        [Win32Focus]::AppCommand($h, $APPCOMMAND_PAUSE)   # no era el: deshacer
    }
}

function Resume-MusicaWeb {
    if (-not [Win32Focus]::Alive($script:NavHwnd)) { $script:NavHwnd = [IntPtr]::Zero; return }
    if ([AudioPico]::Maximo(200) -lt $UMBRAL_SONIDO) {
        [Win32Focus]::AppCommand($script:NavHwnd, $APPCOMMAND_PLAY)
    }
    $script:NavHwnd = [IntPtr]::Zero
}

function Suspend-Music {
    if ($script:cfg.controlarSpotify) {
        $h = Get-SpotifyWindow
        if ([Win32Focus]::Alive($h) -and (Test-SpotifyPlaying)) {
            [Win32Focus]::AppCommand($h, $APPCOMMAND_PAUSE)
            $script:MusicPausedByApp = $true
        }
    }
    Suspend-MusicaWeb
}

function Resume-Music {
    if ($script:cfg.controlarSpotify -and $script:MusicPausedByApp) {
        $h = Get-SpotifyWindow
        if ([Win32Focus]::Alive($h) -and -not (Test-SpotifyPlaying)) {
            [Win32Focus]::AppCommand($h, $APPCOMMAND_PLAY)
        }
        $script:MusicPausedByApp = $false
    }
    Resume-MusicaWeb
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

# Una regla puede escribirse de tres formas. Buscar la palabra suelta dentro de
# "titulo + proceso" pegados era la causa de los peores falsos positivos:
# 'steam' aparece en "upstream-sync", 'epic' en "epica", 'repo' en "repository".
#
#   instagram            -> subcadena en el titulo o en el proceso (marcas raras)
#   palabra:opera        -> palabra completa; NO casa con "operacion" ni "cooperar"
#   proc=steamwebhelper  -> nombre del proceso exacto; el titulo da igual
#   proc~-win64-shipping -> subcadena del nombre del proceso (motores de juegos)
function Test-Coincide([string]$regla, [string]$titulo, [string]$proc) {
    $r = "$regla".Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($r)) { return $false }

    if ($r.StartsWith('proc=')) { return $proc -eq $r.Substring(5) }
    if ($r.StartsWith('proc~')) { return $proc.Contains($r.Substring(5)) }
    if ($r.StartsWith('palabra:')) {
        # \b de .NET ya trata acentos y ñ como letra, asi que "operacion" y
        # "operación" quedan igual de protegidas.
        $p = [regex]::Escape($r.Substring(8))
        return [regex]::IsMatch("$titulo $proc", "\b$p\b")
    }
    return "$titulo $proc".Contains($r)
}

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
    return Test-Distraccion $title $proc
}

# Separada de la ventana a proposito, para poder probarla con casos inventados
# (ver -Pruebas). Devuelve el nombre de lo que distrae, o $null si es trabajo.
function Test-Distraccion([string]$titulo, [string]$proceso) {
    $t = "$titulo".ToLowerInvariant()
    $p = "$proceso".ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($t) -and [string]::IsNullOrWhiteSpace($p)) { return $null }

    # Las excepciones ganan siempre y se miran primero: una clase grabada en
    # YouTube o el grupo de la carrera en WhatsApp siguen siendo trabajo.
    # Interrumpir a alguien que SI esta trabajando cuesta mucho mas caro que
    # dejar pasar una distraccion.
    foreach ($e in $script:cfg.excepciones) {
        if (Test-Coincide $e $t $p) { return $null }
    }

    foreach ($k in $script:cfg.appsDistractoras) {
        if (Test-Coincide $k $t $p) {
            # sin el prefijo, para que se lea bien en pantalla
            $n = "$k" -replace '^(proc[=~]|palabra:)', ''
            if ($n.StartsWith('-')) { return 'un juego' }   # la regla generica
            return $n
        }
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
# Bateria de casos:  Enfoque.ps1 -Pruebas
# Cada caso es titulo, proceso y que se espera ($null = es trabajo, no molesta).
# Los de "trabajo real" salen del informe de falsos positivos: son ventanas de
# verdad que la version anterior interrumpia.
# ---------------------------------------------------------------------------
if ($Pruebas) {
    $casos = @(
        # --- trabajo real: NUNCA debe interrumpir ---
        @('index.ts - upstream-sync - Visual Studio Code', 'code',        $null),
        @('mi-repository - Visual Studio Code',            'code',        $null),
        @('origin/main - Git',                             'git',         $null),
        @('Epic ALIBI-123 - Jira',                         'chrome',      $null),
        @('Sistema operativo - apuntes.docx',              'winword',     $null),
        @('Redes neuronales CNN.pdf',                      'acrobat',     $null),
        @('AWS Management Console - aws.amazon.com',       'chrome',      $null),
        @('Steam turbine efficiency - Wikipedia',          'chrome',      $null),
        @('Math.max() - MDN',                              'chrome',      $null),
        @('Patriot Viper RGB',                             'patriotviper', $null),
        @('colleague review',                              'chrome',      $null),
        @('linux.com - The Linux Foundation',              'chrome',      $null),
        @('Claude',                                        'claude',      $null),
        @('Microsoft Teams',                               'ms-teams',    $null),
        @('Lady Gaga - Judas',                             'spotify',     $null),
        # --- excepciones: la lista blanca gana a la negra ---
        @('Clase 5 - Electronica digital - YouTube',       'chrome',      $null),
        @('Tutorial de SQL desde cero - YouTube',          'chrome',      $null),
        @('(3) Grupo tarea Electronica - WhatsApp Web',    'chrome',      $null),
        # --- YouTube usado de reproductor: tampoco debe cortar ---
        @('Lofi hip hop radio - beats to relax - YouTube', 'chrome',      $null),
        @('Bad Bunny - Topic - YouTube',                   'chrome',      $null),
        @('Mi playlist favorita - YouTube',                'chrome',      $null),
        @('Blinding Lights - YouTube Music',               'chrome',      $null),
        @('Musica para estudiar 3 horas - YouTube',        'chrome',      $null),
        # --- distracciones: SI debe atrapar ---
        @('(2) Instagram - Google Chrome',                 'chrome',      'instagram'),
        @('WhatsApp',                                      'whatsapp.root', 'whatsapp'),
        @('(76) WhatsApp',                                 'msedgewebview2', 'whatsapp'),
        @('Funny cats compilation - YouTube',              'chrome',      'youtube'),
        @('TikTok - Make Your Day',                        'chrome',      'tiktok'),
        @('Netflix',                                       'chrome',      'netflix'),
        @('Steam',                                         'steamwebhelper', 'steamwebhelper'),
        @('Epic Games Launcher',                           'epicgameslauncher', 'epicgameslauncher'),
        @('League of Legends',                             'leagueclient', 'leagueclient'),
        @('Fortnite',                                      'fortniteclient-win64-shipping', 'fortnite')
    )

    $fallos = 0
    foreach ($c in $casos) {
        $obtenido = Test-Distraccion $c[0] $c[1]
        $ok = ($obtenido -eq $c[2])
        if (-not $ok) { $fallos++ }
        $marca = if ($ok) { 'ok  ' } else { 'FALLA' }
        $esp = if ($null -eq $c[2]) { 'trabajo' } else { $c[2] }
        $obt = if ($null -eq $obtenido) { 'trabajo' } else { $obtenido }
        $t = $c[0]; if ($t.Length -gt 44) { $t = $t.Substring(0, 44) }
        if ($ok) { Write-Host ("{0} {1,-44} -> {2}" -f $marca, $t, $obt) }
        else { Write-Host ("{0} {1,-44} -> {2}  (esperaba {3})" -f $marca, $t, $obt, $esp) }
    }
    Write-Host ''
    Write-Host ("{0} casos, {1} fallos" -f $casos.Count, $fallos)
    exit $(if ($fallos -gt 0) { 1 } else { 0 })
}

# ---------------------------------------------------------------------------
# 6. Interfaz principal
# ---------------------------------------------------------------------------
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Enfoque" Height="274" Width="332"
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

      <TextBlock x:Name="TxtStats" Grid.Row="6" Text="" FontFamily="Segoe UI" FontSize="11"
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
# 7. Cortina de modo estricto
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

$script:EstrictoApagado = $false
function Disable-ModoEstricto {
    $script:EstrictoApagado = $true
    $overlay.Hide()
}
# Salidas: Alt+Tab de vuelta al trabajo (la cortina se va sola porque deja de
# haber distraccion) o doble clic sobre ella para apagarla el resto del bloque.
$overlay.Add_MouseDoubleClick({ Disable-ModoEstricto })
$overlay.Add_KeyDown({
    param($s, $e)
    if ($e.Key -eq 'Escape') { Disable-ModoEstricto }
})
# Alt+F4 sobre la cortina la esconde en vez de matarla, pero al salir del
# programa si debe cerrarse de verdad (si no, el proceso queda colgado).
$script:Shutting = $false
$overlay.Add_Closing({
    param($s, $e)
    if (-not $script:Shutting) { $e.Cancel = $true; $overlay.Hide() }
})

function Show-Overlay {
    if (-not $script:cfg.modoEstricto -or $script:EstrictoApagado) { return }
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
# 8. Bandeja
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
# 9. Estado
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
                $TxtMsg.Text   = 'Escribe tu meta y pulsa iniciar.'
            }
        }
    }

    if ($script:State -eq 'Idle')      { $BtnMain.Content = 'Iniciar' }
    elseif ($script:Paused)            { $BtnMain.Content = 'Reanudar' }
    else                               { $BtnMain.Content = 'Pausar' }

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
    # al arrancar desde cero la meta sale del recuadro; entre bloques se conserva
    if ($script:State -eq 'Idle') { $script:Goal = Get-GoalFromBox }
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
    $script:EstrictoApagado   = $false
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
# 10. Bucle
# ---------------------------------------------------------------------------
function Update-Tick {
    $now   = Get-Date
    $delta = ($now - $script:LastTick).TotalSeconds
    $script:LastTick = $now
    if ($delta -gt 10) { $delta = 10 }   # el equipo se suspendio: no descontar de golpe

    if ($script:State -eq 'Idle' -or $script:Paused) { Update-Render; return }

    if ($script:State -eq 'Focus') {
        $motivo = $null
        $cortina = $false

        $idle = [Win32Focus]::IdleSeconds()
        if ($idle -ge [int]$script:cfg.segundosAusente) {
            $motivo = "Llevas $idle s sin tocar nada. El reloj esta detenido y la musica en pausa."
        } else {
            $d = Get-DistractionName
            if ($d) {
                if (-not $script:DistractionSince) { $script:DistractionSince = $now }
                $seg = ($now - $script:DistractionSince).TotalSeconds
                if ($seg -ge [int]$script:cfg.segundosGraciaDistraccion) {
                    $motivo = "Distraccion detectada: $d"
                }
                # La cortina espera mas: pasar de refilon por una app no es
                # una recaida, y castigarlo mata la confianza en la herramienta.
                if ($seg -ge [int]$script:cfg.segundosAntesDeCortina) {
                    $cortina = $true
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
            if ($cortina) { Show-Overlay } else { Hide-Overlay }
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
# 11. Eventos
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

$BtnMin.Add_Click({ $win.WindowState = 'Minimized' })

# La X esconde a la bandeja en vez de cerrar: cerrarla por accidente y creer que
# te sigue vigilando es el peor fallo posible en una app como esta.
# Para cerrarla de verdad: clic derecho en el icono de la bandeja -> Salir.
$BtnClose.Add_Click({
    if ($script:Tray) {
        $win.Hide()
        Show-Balloon 'Enfoque sigue corriendo' 'Para cerrarlo del todo: clic derecho en este icono y Salir.'
    } else {
        $win.Close()
    }
})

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
    $script:cfg.modoEstricto = $true
    Show-Overlay
    Sync-Ui
    Save-Region ([int](($z.Width - 1180) / 2)) ([int](($z.Height - 560) / 2)) 1180 560 '04-modo-estricto.png'

    $script:Shutting = $true
    $overlay.Close()
    if ($script:Tray) { $script:Tray.Visible = $false; $script:Tray.Dispose() }
    exit 0
}

if ($SelfTest) {
    Write-Host "OK - ventana principal, cortina, bandeja y config cargados."
    Write-Host ("Spotify: hwnd={0} sonando={1} pista={2}" -f `
        (Get-SpotifyWindow), (Test-SpotifyPlaying), (Get-SpotifyTrack))
    Write-Host ("Inactividad: {0}s | racha: {1}d" -f [Win32Focus]::IdleSeconds(), (Get-Streak))
    $vw = Get-VentanaMusicaWeb
    Write-Host ("Audio: ventanas={0} pico={1} reproductorWeb={2}" -f `
        ([Win32Focus]::Ventanas().Count), [math]::Round([AudioPico]::Maximo(400), 4), $vw)

    # Si hay musica sonando en el navegador, se comprueba el viaje completo:
    # callarla y devolverla. Si no hay, se salta sin ruido.
    if ([Win32Focus]::Alive($vw) -and [AudioPico]::Maximo(300) -ge $UMBRAL_SONIDO) {
        Suspend-MusicaWeb
        $pPausa = [AudioPico]::Maximo(500)
        Resume-MusicaWeb
        Start-Sleep -Milliseconds 600
        $pVuelta = [AudioPico]::Maximo(500)
        Write-Host ("Navegador: callado={0} (pico {1})  devuelto={2} (pico {3})" -f `
            ($pPausa -lt $UMBRAL_SONIDO), [math]::Round($pPausa, 4),
            ($pVuelta -ge $UMBRAL_SONIDO), [math]::Round($pVuelta, 4))
    }
    $st = Get-TodayStats
    Write-Host ("Hoy: {0} bloques, {1} min, {2} distracciones" -f $st.Bloques, $st.Minutos, $st.Distracciones)

    # Prueba de la cortina: debe verse y NO robarle el foco a nadie
    $antes = [Win32Focus]::Foreground()
    $script:cfg.modoEstricto = $true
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

    if ($script:Tray) { $script:Tray.Visible = $false; $script:Tray.Dispose() }
    exit 0
}

if ($Demo) { Start-Focus }   # arranca un bloque de una vez (para pruebas)

$timer.Start()
$win.ShowDialog() | Out-Null
if ($script:Tray) { try { $script:Tray.Visible = $false; $script:Tray.Dispose() } catch { } }
