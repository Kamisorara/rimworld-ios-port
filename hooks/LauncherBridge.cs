using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using System.Text;

namespace PortHooks
{
	/// <summary>
	/// The launcher's way into managed code (0.4.76). While the launcher is on screen in engine mode the runtime is
	/// already up (this startup hook ran before the engine's Main), so the Steam sign-in and the Workshop can run in it
	/// instead of in the game's own window: no second CoreCLR, and what they install is there when the game loads.
	///
	/// Installed by the startup hook: the entry points are handed to the host's shim (glfwIosSetLauncherBridge, where
	/// the phone layer's other P/Invokes of "glfw" go), and the launcher calls them on a thread of its own. A call
	/// carries a UTF-8 JSON request and gets UTF-8 JSON back, allocated here and given back through the release entry.
	/// The work itself is PortWorkshop.Launcher (the Workshop's own Session and Downloads, loaded the way the game loads
	/// them: PortMobile's WorkshopLoader and its load context), reached by name since PortHooks is built before both.
	/// iOS only; anywhere else nothing is installed and the host finds no entry.
	/// </summary>
	internal static class LauncherBridge
	{
		[UnmanagedFunctionPointer(CallingConvention.Cdecl)]
		private delegate int CallEntry(IntPtr request, int requestLength, out IntPtr reply, out int replyLength);

		[UnmanagedFunctionPointer(CallingConvention.Cdecl)]
		private delegate void ReleaseEntry(IntPtr reply);

		// The native side keeps bare pointers: these stay for the life of the process.
		private static readonly CallEntry CallTarget = Call;
		private static readonly ReleaseEntry ReleaseTarget = Release;

		[DllImport("glfw")]
		private static extern void glfwIosSetLauncherBridge(IntPtr call, IntPtr release);

		private static readonly object gate = new object();
		private static MethodInfo call; // PortWorkshop.Launcher.Call(string)
		private static string failure; // why the Workshop could not be reached (once it failed for good)

		/// <summary>Hands the entries to the host. Failure only goes to the log: the launcher then says the Workshop is unreachable.</summary>
		public static void Install()
		{
			if (!OperatingSystem.IsIOS())
			{
				return;
			}
			try
			{
				glfwIosSetLauncherBridge(Marshal.GetFunctionPointerForDelegate(CallTarget), Marshal.GetFunctionPointerForDelegate(ReleaseTarget));
				Console.WriteLine("[launcher] bridge installed: the launcher can reach the Steam Workshop");
			}
			catch (Exception e)
			{
				Console.WriteLine("[launcher] bridge not installed: " + e.Message);
			}
		}

		private static int Call(IntPtr request, int requestLength, out IntPtr reply, out int replyLength)
		{
			reply = IntPtr.Zero;
			replyLength = 0;
			string answer;
			try
			{
				answer = Dispatch(Marshal.PtrToStringUTF8(request, requestLength) ?? "");
			}
			catch (Exception e)
			{
				answer = Fail(e.GetType().Name + ": " + e.Message);
			}
			byte[] bytes = Encoding.UTF8.GetBytes(answer);
			reply = Marshal.AllocHGlobal(bytes.Length + 1);
			Marshal.Copy(bytes, 0, reply, bytes.Length);
			Marshal.WriteByte(reply, bytes.Length, 0);
			replyLength = bytes.Length;
			return 0;
		}

		private static void Release(IntPtr reply)
		{
			if (reply != IntPtr.Zero)
			{
				Marshal.FreeHGlobal(reply);
			}
		}

		private static string Dispatch(string request)
		{
			MethodInfo target;
			lock (gate)
			{
				if (call == null && failure == null)
				{
					try
					{
						call = Find();
					}
					catch (Exception e)
					{
						failure = e.GetType().Name + ": " + e.Message;
						Console.WriteLine("[launcher] the Workshop could not be reached: " + e);
					}
				}
				target = call;
			}
			if (target == null)
			{
				return Fail(failure ?? "the Workshop is not reachable");
			}
			return (string)target.Invoke(null, new object[] { request });
		}

		/// <summary>
		/// PortWorkshop.Launcher.Call: PortMobile into the default context (where the game loads it too, so it is the one
		/// copy), SteamKit2's guard against Process.StartTime put in (it would throw on iOS before PortMobile starts), and
		/// the Workshop loaded through WorkshopLoader's own entry, so the game's window and the launcher share it.
		/// </summary>
		private static MethodInfo Find()
		{
			string path = Path.Combine(AppContext.BaseDirectory, "PortMobile.dll");
			if (!File.Exists(path))
			{
				string hooksDir = Path.GetDirectoryName(typeof(HostFiles).Assembly.Location);
				if (!string.IsNullOrEmpty(hooksDir))
				{
					path = Path.Combine(hooksDir, "PortMobile.dll");
				}
			}
			if (!File.Exists(path))
			{
				throw new FileNotFoundException("no PortMobile.dll next to the game or beside PortHooks");
			}
			Assembly mobile = AssemblyLoadContext.Default.LoadFromAssemblyPath(path);
			Type loader = mobile.GetType("PortMobile.WorkshopLoader", true);
			MethodInfo guard = loader.GetMethod("StartTimeGuard", BindingFlags.NonPublic | BindingFlags.Static);
			if (guard != null)
			{
				guard.Invoke(null, new object[] { new HarmonyLib.Harmony("port17.launcher.workshop") });
			}
			PropertyInfo entry = loader.GetProperty("Entry", BindingFlags.NonPublic | BindingFlags.Static);
			if (entry == null)
			{
				throw new MissingMemberException("PortMobile.WorkshopLoader", "Entry");
			}
			Assembly workshop = ((Type)entry.GetValue(null)).Assembly;
			MethodInfo target = workshop.GetType("PortWorkshop.Launcher", true).GetMethod("Call", BindingFlags.Public | BindingFlags.Static);
			if (target == null)
			{
				throw new MissingMethodException("PortWorkshop.Launcher", "Call");
			}
			Console.WriteLine("[launcher] the Workshop is reachable (" + workshop.GetName().Name + ")");
			return target;
		}

		/// <summary>JSON with one string in it, quotes, backslashes and control characters escaped.</summary>
		internal static string Fail(string message)
		{
			var text = new StringBuilder("{\"ok\":false,\"error\":\"");
			foreach (char c in message ?? "")
			{
				if (c == '"' || c == '\\')
				{
					text.Append('\\').Append(c);
				}
				else if (c < 0x20)
				{
					text.Append("\\u").Append(((int)c).ToString("x4"));
				}
				else
				{
					text.Append(c);
				}
			}
			return text.Append("\"}").ToString();
		}
	}
}
