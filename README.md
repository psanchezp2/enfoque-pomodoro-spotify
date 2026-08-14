# Enfoque

Temporizador de concentración para Windows 11 que usa tu música como palanca.

**La idea es simple: la música solo suena mientras trabajas.** Si te levantas de
la silla o te vas a YouTube, Spotify se pausa solo y el reloj se congela. El
bloque no avanza si tú no avanzas, así que no sirve de nada "esperar a que
termine".

<p align="center">
  <img src="docs/02-concentracion.png" alt="Enfoque durante un bloque de concentración" width="360">
</p>

## Descargar

**[⬇ Bajar Enfoque.exe](../../releases/latest/download/Enfoque.exe)**

Un solo archivo, doble clic y listo. No instala nada, no pide permisos de
administrador y no toca la configuración de Windows. Pesa 60 KB.

> La primera vez, Windows SmartScreen puede avisar que es un programa
> desconocido: es porque el ejecutable no está firmado con un certificado de
> pago. *Más información → Ejecutar de todas formas.* Si prefieres no confiar
> en un binario ajeno, [compílalo tú mismo](#compilar-desde-el-código) — son
> dos comandos y solo usa lo que ya trae Windows.

Para que arranque sola al encender la PC: `Win + R`, escribe `shell:startup` y
arrastra ahí un acceso directo del ejecutable.

## Cómo funciona

1. Escribe la **meta del bloque** ("terminar los 3 ejercicios de álgebra
   booleana") y dale Enter. Si Spotify está abierto, la música arranca sola.
2. Trabajas 25 minutos con la ventanita flotando en una esquina.
3. **Si te levantas** — 90 segundos sin tocar teclado ni mouse — la música se
   pausa, la ventana se pone roja y el reloj se detiene. Tocas cualquier tecla
   y todo se reanuda solo.
4. **Si abres algo distractor** hay 6 segundos de gracia, y después lo mismo,
   más una distracción al marcador del día.
5. Al terminar suena una alarma y entras a 5 minutos de descanso (15 cada 4
   bloques). Durante el descanso no te vigila nada: levántate.
6. El siguiente bloque arranca solo.

Abajo siempre ves el marcador del día: bloques, minutos, distracciones y la
**racha** de días seguidos con al menos un bloque completo.

| Listo para arrancar | Te fuiste a otra parte |
|---|---|
| ![Pantalla inicial](docs/01-listo.png) | ![Pausa forzada](docs/03-pausa-forzada.png) |

## Modo duro

Cuando te vas a una app distractora no solo se pausa la música: cae una cortina
que tapa la pantalla con tu meta y el tiempo que falta.

![Modo duro](docs/04-modo-duro.png)

Tres formas de salir de ella:

- **Alt+Tab de vuelta a tu tarea** y se quita sola. Es la salida buena.
- **Clic en la barra de tareas**, que se deja libre a propósito para esto.
- **Doble clic sobre la cortina** para apagarla el resto del bloque.

No te roba el foco del teclado ni bloquea nada: si de verdad necesitas esa app,
la sigues pudiendo usar. Es un recordatorio imposible de ignorar, no una cárcel.
Para apagarla del todo, `modoDuro: false` en `config.json`.

## Ayudas con IA (opcionales)

Dos botones usan **Gemini**, la API gratuita de Google. Sin llave el resto del
programa funciona igual; nada más se desactivan esos dos botones.

- **Planear tarea** — escribes "ensayo de electrónica sobre transistores, 4
  páginas" y te lo parte en 4 objetivos concretos, uno por bloque. El primero
  se carga de una vez y los demás entran solos en cada bloque nuevo.
- **Coach del historial** — lee tus últimas 3 semanas y te dice a qué horas
  rindes de verdad, cuáles son tus peores horas y tres ajustes concretos.

Para activarlas, saca una llave gratis en
[Google AI Studio](https://aistudio.google.com/apikey) y pégala en
`config.json`, en el campo `"geminiApiKey"`.

La llave se queda en ese archivo, en tu PC, y viaja en una cabecera HTTP —
nunca en la URL. **Al coach solo se le mandan números** (bloques por hora,
abandonos, distracciones y racha): no el texto de tus metas ni nada más de tu
computadora. Al planear tarea sí se manda la tarea que escribiste, que para
eso es.

## Configuración

Se genera un `config.json` la primera vez que abres el programa, junto al
ejecutable. También puedes partir de [`config.ejemplo.json`](config.ejemplo.json).

| Opción | Qué hace |
|---|---|
| `minutosEnfoque` | Duración del bloque de trabajo (25). |
| `minutosDescanso` / `minutosDescansoLargo` | 5 y 15. |
| `bloquesAntesDeDescansoLargo` | Cada cuántos bloques toca el descanso largo (4). |
| `segundosAusente` | Cuánto aguanta sin teclado ni mouse antes de cortarte (90). Súbelo a 180 si lees PDFs largos sin mover nada. |
| `segundosGraciaDistraccion` | Margen para cruzar por una app distractora sin castigo (6). |
| `modoDuro` | La cortina a pantalla completa. |
| `minimizarABandeja` | Icono en la bandeja del sistema al minimizar. |
| `controlarSpotify` | `false` si no quieres que toque la música. |
| `arrancarMusicaAlIniciar` | `false` si prefieres darle play tú. |
| `siempreAlFrente` | `false` para que no flote encima de todo. |
| `geminiApiKey` / `geminiModelo` | Ver arriba. |
| `bloquesPorPlan` | En cuántos bloques parte la tarea (4). |
| `appsDistractoras` | La lista negra. Compara contra el título de la ventana **y** el nombre del programa, así que `youtube` atrapa la pestaña de Chrome. Viene `whatsapp` incluido: quítalo si lo usas para tareas en grupo. |

## Historial

Cada bloque queda en `historial.csv`: fecha, hora, minutos, distracciones,
estado (`completo`, `saltado` o `abandonado`) y la meta que escribiste. Ábrelo
en Excel para ver a qué horas rindes de verdad.

## Cómo funciona por dentro

- **Detectar que te levantaste** — `GetLastInputInfo` de la API de Windows, que
  da los segundos desde la última tecla o movimiento de mouse en todo el
  sistema.
- **Detectar distracciones** — `GetForegroundWindow` y comparación del título
  de la ventana y del nombre del proceso contra la lista negra. No se lee el
  contenido de nada.
- **Controlar Spotify** — un mensaje `WM_APPCOMMAND` mandado **directo a la
  ventana de Spotify**, no a las teclas multimedia globales, así que no
  interfiere con otros reproductores. Su estado se deduce del título de la
  ventana: `"Artista - Canción"` cuando suena, `"Spotify"` cuando está pausado.
- **El ejecutable** hospeda PowerShell dentro de su propio proceso, con el
  script incrustado como recurso. No escribe scripts a disco ni lanza
  `powershell.exe` oculto.

No modifica el registro, ni el archivo `hosts`, ni ninguna configuración del
sistema. No bloquea páginas web. No manda nada a ningún lado salvo, si tú
activas esa parte, las consultas a Gemini.

## Compilar desde el código

Solo hace falta lo que ya viene con Windows (el compilador de C# de .NET
Framework 4). Ni Visual Studio ni módulos de terceros:

```bash
powershell -ExecutionPolicy Bypass -File build/build.ps1
```

Genera `Enfoque.exe` en la raíz del proyecto.

También puedes correrlo sin compilar nada, con doble clic en `Enfoque.vbs`
(un lanzador que abre el `.ps1` sin ventana de consola).

Para desarrollar:

```bash
powershell -ExecutionPolicy Bypass -File Enfoque.ps1 -SelfTest
```

Comprueba que carguen la interfaz, la cortina, la bandeja, el historial y el
canal con Gemini, sin abrir la app. `-Demo` arranca un bloque de una vez, y
`-Capturas docs` regenera las imágenes de este README.

## Requisitos

Windows 10 u 11 con PowerShell 5.1 y .NET Framework 4, que vienen de fábrica.
Spotify de escritorio es opcional: sin él todo lo demás funciona igual.

## Licencia

MIT — ver [LICENSE](LICENSE).
