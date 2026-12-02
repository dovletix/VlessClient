using System;
using System.Diagnostics;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using VlessClient.Core;

namespace VlessClient.Service
{
    /// <summary>
    /// The machine-wide WinHTTP proxy (netsh winhttp) is a second proxy setting next to the user's one that
    /// <see cref="Ui.ProxyFix"/> handles. v2rayN and similar apps set it to 127.0.0.1:port and leave it behind; games
    /// (Unreal's libcurl, Epic Online Services) and Windows services then fail every request on the dead port and never
    /// reach the tunnel. Seen on a friend's PC with The Outlast Trials: "connect to 127.0.0.1 port 10808 failed".
    /// VlessClient never sets this proxy, so one that points only to closed local ports is reset. A proxy with any
    /// non-local address (a company proxy) or a live local port is left alone. Needs admin rights: runs in the service.
    /// </summary>
    public static class WinHttpProxyFix
    {
        private static int running;

        public static void RunInBackground()
        {
            if (System.Threading.Interlocked.Exchange(ref running, 1) == 1) return;
            Task.Run(() =>
            {
                try
                {
                    var removed = FixDeadLocalProxy();
                    if (removed != null) Log.Write("winhttp proxy: removed the dead local proxy " + removed);
                }
                catch (Exception e) { Log.Write("winhttp proxy: " + e.Message); }
                finally { System.Threading.Interlocked.Exchange(ref running, 0); }
            });
        }

        /// <summary>Returns the removed proxy string, or null when nothing was wrong.</summary>
        public static string FixDeadLocalProxy()
        {
            var proxy = Current();
            if (string.IsNullOrEmpty(proxy) || !IsDeadLocal(proxy, IsListening)) return null;
            using (var p = Process.Start(new ProcessStartInfo("netsh", "winhttp reset proxy") { CreateNoWindow = true, UseShellExecute = false }))
                p?.WaitForExit(15000);
            var after = Current();
            if (!string.IsNullOrEmpty(after)) throw new InvalidOperationException("could not reset " + proxy + " (still " + after + ")");
            return proxy;
        }

        /// <summary>
        /// "127.0.0.1:10808", "http=127.0.0.1:10808;https=localhost:10808" or "socks=..." — true when every entry is a
        /// loopback address whose port is closed.
        /// </summary>
        public static bool IsDeadLocal(string proxy, Func<int, bool> listening)
        {
            var entries = proxy.Split(new[] { ';', ' ' }, StringSplitOptions.RemoveEmptyEntries)
                .Select(e => e.Contains("=") ? e.Substring(e.IndexOf('=') + 1) : e)
                .Select(e => Regex.Replace(e, "^[a-z0-9]+://", "", RegexOptions.IgnoreCase))
                .ToList();
            if (entries.Count == 0) return false;
            foreach (var e in entries)
            {
                var m = Regex.Match(e, @"^(127\.\d+\.\d+\.\d+|localhost|\[::1\]):(\d{1,5})/?$", RegexOptions.IgnoreCase);
                if (!m.Success) return false;                       // a real proxy somewhere: not ours to touch
                if (listening(int.Parse(m.Groups[2].Value))) return false; // the app that set it is alive
            }
            return true;
        }

        private static bool IsListening(int port)
        {
            try
            {
                using (var c = new TcpClient())
                {
                    var t = c.ConnectAsync(IPAddress.Loopback, port);
                    return t.Wait(700) && c.Connected;
                }
            }
            catch { return false; }
        }

        /// <summary>The named proxy of the WinHTTP default configuration, or null for direct access.</summary>
        private static string Current()
        {
            var info = new WINHTTP_PROXY_INFO();
            if (!WinHttpGetDefaultProxyConfiguration(ref info)) return null;
            try
            {
                return info.dwAccessType == WINHTTP_ACCESS_TYPE_NAMED_PROXY && info.lpszProxy != IntPtr.Zero
                    ? Marshal.PtrToStringUni(info.lpszProxy)
                    : null;
            }
            finally
            {
                if (info.lpszProxy != IntPtr.Zero) GlobalFree(info.lpszProxy);
                if (info.lpszProxyBypass != IntPtr.Zero) GlobalFree(info.lpszProxyBypass);
            }
        }

        private const uint WINHTTP_ACCESS_TYPE_NAMED_PROXY = 3;

        [StructLayout(LayoutKind.Sequential)]
        private struct WINHTTP_PROXY_INFO
        {
            public uint dwAccessType;
            public IntPtr lpszProxy;
            public IntPtr lpszProxyBypass;
        }

        [DllImport("winhttp.dll", SetLastError = true)]
        private static extern bool WinHttpGetDefaultProxyConfiguration(ref WINHTTP_PROXY_INFO info);

        [DllImport("kernel32.dll")]
        private static extern IntPtr GlobalFree(IntPtr hMem);
    }
}
