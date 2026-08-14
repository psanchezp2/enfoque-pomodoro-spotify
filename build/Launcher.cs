// Anfitrion de Enfoque.
//
// Enfoque.ps1 va incrustado como recurso dentro de este ejecutable y se corre
// en un runspace de PowerShell DENTRO de este mismo proceso. No se escribe
// ningun script a disco ni se lanza powershell.exe oculto: ese patron es el que
// usan los troyanos y hace que Defender marque el archivo.
//
// El runspace usa el hilo principal en STA porque la interfaz es WPF.
// A la carpeta del .exe se le pasa como -AppDir para que config.json y
// historial.csv queden junto al ejecutable y no en una carpeta temporal.

using System;
using System.IO;
using System.Reflection;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using System.Management.Automation;
using System.Management.Automation.Runspaces;

internal static class Enfoque
{
    [STAThread]
    private static int Main(string[] args)
    {
        try
        {
            Assembly asm = Assembly.GetExecutingAssembly();

            string script;
            using (Stream s = asm.GetManifestResourceStream("script"))
            {
                if (s == null)
                {
                    Fail("El ejecutable no trae el script incrustado.");
                    return 2;
                }
                using (StreamReader r = new StreamReader(s, Encoding.UTF8))
                    script = r.ReadToEnd();
            }

            string dir = Path.GetDirectoryName(asm.Location);

            InitialSessionState iss = InitialSessionState.CreateDefault();
            iss.ApartmentState = ApartmentState.STA;
            iss.ThreadOptions = PSThreadOptions.UseCurrentThread;

            using (Runspace rs = RunspaceFactory.CreateRunspace(iss))
            {
                rs.Open();
                using (PowerShell ps = PowerShell.Create())
                {
                    ps.Runspace = rs;
                    ps.AddScript(script).AddParameter("AppDir", dir);

                    // Los argumentos de linea de comandos se reenvian tal cual
                    // (-SelfTest, -Demo) para poder diagnosticar el .exe.
                    for (int i = 0; i < args.Length; i++)
                    {
                        string a = args[i].TrimStart('-', '/');
                        if (a.Equals("SelfTest", StringComparison.OrdinalIgnoreCase))
                            ps.AddParameter("SelfTest");
                        else if (a.Equals("Demo", StringComparison.OrdinalIgnoreCase))
                            ps.AddParameter("Demo");
                    }

                    ps.Invoke();

                    if (ps.Streams.Error.Count > 0)
                    {
                        StringBuilder sb = new StringBuilder();
                        foreach (ErrorRecord e in ps.Streams.Error)
                        {
                            sb.AppendLine(e.ToString());
                            if (e.InvocationInfo != null)
                                sb.AppendLine("  " + e.InvocationInfo.PositionMessage);
                            sb.AppendLine();
                        }
                        Fail(sb.ToString());
                        return 1;
                    }
                }
            }
            return 0;
        }
        catch (Exception ex)
        {
            Fail(ex.ToString());
            return 1;
        }
    }

    private static void Fail(string mensaje)
    {
        if (mensaje.Length > 1500)
            mensaje = mensaje.Substring(0, 1500) + "...";
        MessageBox.Show(mensaje, "Enfoque - error",
            MessageBoxButtons.OK, MessageBoxIcon.Error);
    }
}
